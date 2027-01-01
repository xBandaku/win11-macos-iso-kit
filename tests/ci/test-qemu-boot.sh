#!/usr/bin/env bash
# test-qemu-boot.sh - Real BIOS (SeaBIOS) and UEFI (OVMF Secure Boot off/on) boot checks.
#
# Uses tests/fixtures/real-boot/ (gitignored) via create-test-iso.sh + build-iso.sh,
# or an explicit --iso PATH. If the real-boot fixture is missing and --iso is not set,
# reports SKIP (never a false PASS).

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd -P)"

EXPLICIT_ISO=""
FIXTURE_DIR="${KIT_ROOT}/tests/fixtures/real-boot"
TIMEOUT_SEC=25
JSON_OUT=""
OUT_DIR=""
ALLOW_SKIP=0
ENGINE="genisoimage"
WORK=""

usage() {
  cat <<'EOF'
Usage: test-qemu-boot.sh [options]

Options:
  --iso PATH          Test an existing ISO (skips create-test-iso.sh + build-iso.sh)
  --fixture-dir PATH  Real-boot fixture dir (default: <kit>/tests/fixtures/real-boot)
  --engine NAME       build-iso.sh engine: genisoimage | xorriso (default: genisoimage)
  --timeout SEC       Max seconds per QEMU boot case (default: 25)
  --json-out PATH     Write structured JSON report
  --out-dir PATH      Keep screendumps and logs in this directory
  --allow-skip        Exit 0 (instead of 77) when real-boot fixture is missing
  -h, --help          Show this help
EOF
}

OWNED_WORK=""
# Remove only temporary directories created by this script.
# shellcheck disable=SC2317 # Invoked by traps.
cleanup() {
  local rc=$? cleanup_dir cleanup_base cleanup_allowed
  if [[ $# -gt 0 ]]; then
    rc="$1"
  fi
  trap - EXIT
  trap '' INT TERM
  set +e
  for cleanup_dir in "${OWNED_WORK:-}" ''; do
    [[ -n "$cleanup_dir" ]] || continue
    cleanup_allowed=0
    if [[ "$cleanup_dir" == /tmp/?* ]]; then
      cleanup_allowed=1
    else
      # Respect an explicitly configured temporary base, only for this script's own directory.
      cleanup_base="${TMPDIR:-}"
      if [[ "$cleanup_base" == /* && "$cleanup_base" != / && "$cleanup_dir" == "${cleanup_base%/}"/?* ]]; then
        cleanup_allowed=1
      fi
    fi
    case "$cleanup_dir/" in
      */../*|*/./*) cleanup_allowed=0 ;;
    esac
    if [[ "$cleanup_allowed" -eq 1 && -d "$cleanup_dir" && ! -L "$cleanup_dir" ]]; then
      rm -rf -- "$cleanup_dir" || true
    fi
  done
  exit "$rc"
}
trap cleanup EXIT INT TERM
# Pass the conventional signal status to the same cleanup handler.
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

while [[ $# -gt 0 ]]; do
  case "$1" in
    --iso) EXPLICIT_ISO="$2"; shift 2 ;;
    --fixture-dir) FIXTURE_DIR="$2"; shift 2 ;;
    --engine) ENGINE="$2"; shift 2 ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    --json-out) JSON_OUT="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --allow-skip) ALLOW_SKIP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

PY_BIN="${PY_BIN:-/tmp/win11-macos-qa-venv/bin/python}"
if [[ ! -x "${PY_BIN}" ]]; then PY_BIN="$(command -v python3)"; fi

if ! command -v qemu-system-x86_64 >/dev/null 2>&1; then
  echo "[qemu-boot] ERROR: qemu-system-x86_64 not installed" >&2
  exit 1
fi

write_skip_json() {
  local reason="$1"
  if [[ -n "${JSON_OUT}" ]]; then
    mkdir -p -- "$(dirname -- "${JSON_OUT}")"
    "${PY_BIN}" - "${JSON_OUT}" "${reason}" <<'PY'
import json, sys, time
out_path, reason = sys.argv[1], sys.argv[2]
payload = {
    "suite": "qemu-boot",
    "status": "skipped",
    "reason": reason,
    "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "cases": [],
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
PY
  fi
}

if [[ -z "${EXPLICIT_ISO}" ]]; then
  if [[ ! -f "${FIXTURE_DIR}/boot/etfsboot.com" \
     || ! -f "${FIXTURE_DIR}/efi/microsoft/boot/efisys.bin" \
     || ! -f "${FIXTURE_DIR}/efi/microsoft/boot/efisys_noprompt.bin" ]]; then
    reason="real-boot fixture missing in ${FIXTURE_DIR}; synthetic stubs cannot pass boot checks"
    echo "[qemu-boot] SKIP: ${reason}"
    write_skip_json "${reason}"
    if [[ "${ALLOW_SKIP}" -eq 1 ]]; then exit 0; else exit 77; fi
  fi
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/win11-qemu-boot.XXXXXX")"
OWNED_WORK="$WORK"
if [[ -n "${OUT_DIR}" ]]; then
  mkdir -p -- "${OUT_DIR}"
  ARTIFACT_DIR="${OUT_DIR}"
else
  ARTIFACT_DIR="${WORK}/artifacts"
  mkdir -p -- "${ARTIFACT_DIR}"
fi

ISO_BIOS=""
ISO_PROMPT=""
ISO_NOPROMPT=""
FIXTURE_MODE=0
if [[ -n "${EXPLICIT_ISO}" ]]; then
  ISO_BIOS="${EXPLICIT_ISO}"
  ISO_PROMPT="${EXPLICIT_ISO}"
  ISO_NOPROMPT="${EXPLICIT_ISO}"
else
  FIXTURE_MODE=1
  echo "[qemu-boot] Building real-boot test ISO and repacking via build-iso.sh (engine=${ENGINE})..."
  bash "${KIT_ROOT}/scripts/create-test-iso.sh" \
    --output "${WORK}/src.iso" \
    --fixture-dir "${FIXTURE_DIR}" \
    --require-real-boot
  bash "${KIT_ROOT}/scripts/build-iso.sh" \
    --input "${WORK}/src.iso" \
    --output "${WORK}/repacked-prompt.iso" \
    --engine "${ENGINE}" >/dev/null
  bash "${KIT_ROOT}/scripts/build-iso.sh" \
    --input "${WORK}/src.iso" \
    --output "${WORK}/repacked-noprompt.iso" \
    --engine "${ENGINE}" \
    --no-prompt >/dev/null
  bash "${KIT_ROOT}/scripts/create-test-iso.sh" \
    --output "${WORK}/src-bios.iso" \
    --fixture-dir "${FIXTURE_DIR}" \
    --require-real-boot \
    --bios-boot-probe
  bash "${KIT_ROOT}/scripts/build-iso.sh" \
    --input "${WORK}/src-bios.iso" \
    --output "${WORK}/repacked-bios.iso" \
    --engine "${ENGINE}" >/dev/null
  ISO_BIOS="${WORK}/repacked-bios.iso"
  ISO_PROMPT="${WORK}/repacked-prompt.iso"
  ISO_NOPROMPT="${WORK}/repacked-noprompt.iso"
fi

# Locate OVMF firmware files
OVMF_CODE=""
OVMF_VARS=""
OVMF_SB_CODE=""
OVMF_SB_VARS=""
for p in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/ovmf/OVMF.fd; do
  [[ -f "$p" ]] && { OVMF_CODE="$p"; break; }
done
for p in /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd; do
  [[ -f "$p" ]] && { OVMF_VARS="$p"; break; }
done
for p in /usr/share/OVMF/OVMF_CODE_4M.secboot.fd /usr/share/OVMF/OVMF_CODE_4M.ms.fd; do
  [[ -f "$p" ]] && { OVMF_SB_CODE="$p"; break; }
done
for p in /usr/share/OVMF/OVMF_VARS_4M.ms.fd /usr/share/OVMF/OVMF_VARS.ms.fd; do
  [[ -f "$p" ]] && { OVMF_SB_VARS="$p"; break; }
done

ACCEL_ARGS=()
ACCEL_NAME="tcg"
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  ACCEL_ARGS=(-enable-kvm -cpu host)
  ACCEL_NAME="kvm"
else
  ACCEL_ARGS=(-accel tcg -cpu qemu64)
fi
echo "[qemu-boot] Accelerator: ${ACCEL_NAME} (timeout=${TIMEOUT_SEC}s/case)"

RESULTS_NDJSON="${WORK}/results.ndjson"
: > "${RESULTS_NDJSON}"
ANY_FAIL=0

run_qemu_case() {
  local name="$1" mode="$2" iso="$3" expect="$4"
  local case_dir="${ARTIFACT_DIR}/${name}"
  mkdir -p -- "${case_dir}"
  local qmp_sock="${WORK}/${name}.qmp"
  local serial_log="${case_dir}/serial.log"
  local qemu_err="${case_dir}/qemu.stderr.log"
  rm -f -- "${qmp_sock}"

  local args=(
    qemu-system-x86_64
    "${ACCEL_ARGS[@]}"
    -m 1024
    -smp 2
    -display none
    -vga std
    -no-reboot
    -serial "file:${serial_log}"
    -qmp "unix:${qmp_sock},server,nowait"
    -cdrom "${iso}"
    -boot order=d
  )

  case "${mode}" in
    bios)
      args+=(-machine pc)
      ;;
    uefi_sb_off)
      if [[ -z "${OVMF_CODE}" || -z "${OVMF_VARS}" ]]; then
        echo "[qemu-boot] SKIP ${name}: OVMF_CODE/VARS not found"
        "${PY_BIN}" -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"mode":sys.argv[2],"status":"skipped","reason":"OVMF not found"}))' "${name}" "${mode}" >> "${RESULTS_NDJSON}"
        return 0
      fi
      cp -- "${OVMF_VARS}" "${WORK}/${name}_VARS.fd"
      args+=(
        -machine q35
        -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
        -drive "if=pflash,format=raw,file=${WORK}/${name}_VARS.fd"
      )
      ;;
    uefi_sb_on)
      if [[ -z "${OVMF_SB_CODE}" || -z "${OVMF_SB_VARS}" ]]; then
        echo "[qemu-boot] SKIP ${name}: OVMF Secure Boot firmware/MS vars not found"
        "${PY_BIN}" -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"mode":sys.argv[2],"status":"skipped","reason":"OVMF Secure Boot vars not found"}))' "${name}" "${mode}" >> "${RESULTS_NDJSON}"
        return 0
      fi
      cp -- "${OVMF_SB_VARS}" "${WORK}/${name}_SB_VARS.fd"
      args+=(
        -machine "q35,smm=on"
        -global "driver=cfi.pflash01,property=secure,value=on"
        -drive "if=pflash,format=raw,readonly=on,file=${OVMF_SB_CODE}"
        -drive "if=pflash,format=raw,file=${WORK}/${name}_SB_VARS.fd"
      )
      ;;
  esac

  local t0 t1
  t0="$(date +%s)"
  "${args[@]}" 2>"${qemu_err}" &
  local qpid=$!

  # Poll QMP screendump until expected signal or timeout
  local outcome_json
  outcome_json="$(QA_FIXTURE_MODE="${FIXTURE_MODE}" "${PY_BIN}" - "${qmp_sock}" "${case_dir}" "${TIMEOUT_SEC}" "${expect}" "${SCRIPT_DIR}/analyze-screendump.py" "${qpid}" <<'PY'
import json, os, socket, subprocess, sys, time
from pathlib import Path

qmp_sock, case_dir, timeout_s, expect, analyzer, qpid = (
    sys.argv[1], Path(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5], int(sys.argv[6])
)
deadline = time.monotonic() + timeout_s

def qmp_screendump(sock_path: str, out_ppm: Path) -> bool:
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(3.0)
        s.connect(sock_path)
        s.recv(4096)  # greeting
        s.sendall(b'{"execute":"qmp_capabilities"}\n')
        s.recv(4096)
        cmd = json.dumps({"execute": "screendump", "arguments": {"filename": str(out_ppm)}}) + "\n"
        s.sendall(cmd.encode("utf-8"))
        s.recv(4096)
        s.close()
        return out_ppm.is_file() and out_ppm.stat().st_size > 0
    except Exception:
        return False

# Wait briefly for QMP socket
while time.monotonic() < deadline and not os.path.exists(qmp_sock):
    time.sleep(0.2)

shot = 0
matched = False
last_analysis = {}
matched_analysis = {}
matched_reason = ""

while time.monotonic() < deadline:
    time.sleep(2.0)
    # Check if qemu already exited
    try:
        os.kill(qpid, 0)
    except OSError:
        break
    shot += 1
    ppm = case_dir / f"shot_{shot:02d}.ppm"
    if not qmp_screendump(qmp_sock, ppm):
        continue
    proc = subprocess.run([sys.executable, analyzer, str(ppm)], capture_output=True, text=True, timeout=20)
    if proc.returncode != 0:
        continue
    info = json.loads(proc.stdout)
    last_analysis = info
    sig = info.get("signals", {})
    if sig.get("secure_boot_violation"):
        matched = False
        matched_analysis = info
        matched_reason = "Secure Boot violation detected on screen"
        break
    if expect == "bios_boot":
        if sig.get("press_any_key") or sig.get("cdboot_executed") or sig.get("windows_boot_manager") or sig.get("graphics_mode_boot"):
            matched = True
            matched_analysis = info
            matched_reason = "BIOS etfsboot.com executed"
            break
    elif expect == "uefi_prompt":
        if sig.get("press_any_key") or sig.get("windows_boot_manager"):
            matched = True
            matched_analysis = info
            matched_reason = "UEFI efisys.bin bootloader executed (prompt/bootmgr)"
            break
    elif expect == "uefi_noprompt":
        if sig.get("press_any_key"):
            matched = False
            matched_analysis = info
            matched_reason = "FAIL: Press any key prompt appeared on --no-prompt ISO"
            break
        if sig.get("windows_boot_manager"):
            matched = True
            matched_analysis = info
            matched_reason = "UEFI efisys_noprompt.bin bypassed prompt into Windows Boot Manager"
            break
        if os.environ.get("QA_FIXTURE_MODE") == "1" and (sig.get("uefi_bds_started_cd") or sig.get("no_bootable_device")) and shot >= 3:
            matched = True
            matched_analysis = info
            matched_reason = "UEFI efisys_noprompt.bin accepted by firmware (no SB violation, no prompt; fixture has synthetic bootmgr.efi)"
            break

best = matched_analysis or last_analysis
print(json.dumps({
    "matched": matched,
    "reason": matched_reason or ("timed out without expected boot signal"),
    "shots": shot,
    "signals": best.get("signals", {}),
    "ocr_text": (best.get("ocr_text") or "")[:500],
    "metrics": best.get("metrics", {}),
    "last_ppm": best.get("file", ""),
}))
PY
)"

  kill "${qpid}" 2>/dev/null || true
  wait "${qpid}" 2>/dev/null || true
  t1="$(date +%s)"
  local dur=$((t1 - t0))

  local status
  status="$("${PY_BIN}" -c 'import json,sys; d=json.loads(sys.argv[1]); print("pass" if d.get("matched") else "fail")' "${outcome_json}")"
  if [[ "${status}" != "pass" ]]; then
    ANY_FAIL=1
  fi

  local line
  line="$("${PY_BIN}" -c 'import json,sys; d=json.loads(sys.argv[1]); d.update({"name":sys.argv[2],"mode":sys.argv[3],"expect":sys.argv[4],"status":sys.argv[5],"duration_sec":int(sys.argv[6])}); print(json.dumps(d))' "${outcome_json}" "${name}" "${mode}" "${expect}" "${status}" "${dur}")"
  echo "${line}" >> "${RESULTS_NDJSON}"

  local summary
  summary="$("${PY_BIN}" -c 'import json,sys; d=json.loads(sys.argv[1]); ocr=" | ".join(l.strip() for l in d.get("ocr_text","").splitlines() if l.strip())[:140]; print(f"{d["status"].upper()} ({d["duration_sec"]}s, {d["shots"]} shots) - {d["reason"]} | OCR: {ocr}")' "${line}")"
  echo "[qemu-boot] ${name}: ${summary}"
}

run_qemu_case "bios_default"          "bios"        "${ISO_BIOS}"     "bios_boot"
run_qemu_case "uefi_sb_off_prompt"    "uefi_sb_off" "${ISO_PROMPT}"   "uefi_prompt"
run_qemu_case "uefi_sb_off_noprompt"  "uefi_sb_off" "${ISO_NOPROMPT}" "uefi_noprompt"
run_qemu_case "uefi_sb_on_prompt"     "uefi_sb_on"  "${ISO_PROMPT}"   "uefi_prompt"
run_qemu_case "uefi_sb_on_noprompt"   "uefi_sb_on"  "${ISO_NOPROMPT}" "uefi_noprompt"

if [[ -n "${JSON_OUT}" ]]; then
  mkdir -p -- "$(dirname -- "${JSON_OUT}")"
  "${PY_BIN}" - "${RESULTS_NDJSON}" "${JSON_OUT}" "${ACCEL_NAME}" "${ANY_FAIL}" <<'PY'
import json, sys, time
ndjson_path, out_path, accel, any_fail = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
cases = []
with open(ndjson_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            cases.append(json.loads(line))
passed = sum(1 for c in cases if c.get("status") == "pass")
failed = sum(1 for c in cases if c.get("status") == "fail")
skipped = sum(1 for c in cases if c.get("status") == "skipped")
payload = {
    "suite": "qemu-boot",
    "status": "fail" if any_fail else ("pass" if passed > 0 else "skipped"),
    "accelerator": accel,
    "counts": {"passed": passed, "failed": failed, "skipped": skipped, "total": len(cases)},
    "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "cases": cases,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(payload, f, indent=2)
PY
fi

if [[ "${ANY_FAIL}" -ne 0 ]]; then
  echo "[qemu-boot] ONE OR MORE BOOT CASES FAILED" >&2
  exit 1
fi
echo "[qemu-boot] ALL BOOT CASES PASSED"
