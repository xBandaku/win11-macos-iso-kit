#!/usr/bin/env bash
# run-vm-install.sh - Hands-off Windows 11 VM install with QEMU + KVM + OVMF Secure Boot + swtpm.
#
# Collects periodic screendumps and, after shutdown, mounts the qcow2 NTFS partition read-only
# via qemu-nbd + ntfs-3g to extract setupcomplete.log, first-logon.log, trust-report.txt,
# cursor-verification.json, Panther/setupact.log, and Panther/setuperr.log.
# Supports optional --expect-driver <inf_name> to verify $WinPEDriver$ loading in setupact.log.
# Never leaves or copies .iso/.wim/.esd/.swm/.qcow2 files into the artifact output directory.

set -euo pipefail
IFS=$'\n\t'

ISO_PATH=""
OUT_DIR=""
JSON_OUT=""
ENGINE="unknown"
LABEL="kit"
EXPECT_DRIVER=""
TIMEOUT_SEC=2400
DISK_SIZE="40G"
WORK=""
SWTPM_PID=""
QEMU_PID=""
NBD_DEV=""
MNT_DIR=""

usage() {
  cat <<'EOF'
Usage: run-vm-install.sh --iso <path.iso> --out-dir <dir> --json-out <file.json> [options]

Options:
  --iso PATH            Bootable Windows 11 ISO (required)
  --out-dir DIR         Directory for screenshots and extracted logs (required; no images written here)
  --json-out FILE       Structured JSON result path (required)
  --engine NAME         Builder engine label (genisoimage | xorriso | stock)
  --label NAME          Run label (kit | baseline | edition | trim-editions | drivers)
  --expect-driver INF   Check Panther/setupact.log for this INF loaded from $WinPEDriver$
  --timeout SEC         Max install time in seconds (default: 2400)
  -h, --help            Show this help
EOF
}

cleanup() {
  set +e
  if [[ -n "${MNT_DIR}" ]] && mountpoint -q "${MNT_DIR}" 2>/dev/null; then
    sudo umount "${MNT_DIR}" 2>/dev/null || true
  fi
  if [[ -n "${NBD_DEV}" ]]; then
    sudo qemu-nbd --disconnect "${NBD_DEV}" 2>/dev/null || true
  fi
  if [[ -n "${QEMU_PID}" ]]; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
  fi
  if [[ -n "${SWTPM_PID}" ]]; then
    kill "${SWTPM_PID}" 2>/dev/null || true
    wait "${SWTPM_PID}" 2>/dev/null || true
  fi
  if [[ -n "${WORK}" && -d "${WORK}" ]]; then
    rm -rf -- "${WORK}"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --iso) ISO_PATH="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --json-out) JSON_OUT="$2"; shift 2 ;;
    --engine) ENGINE="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --expect-driver) EXPECT_DRIVER="$2"; shift 2 ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[[ -n "${ISO_PATH}" && -f "${ISO_PATH}" ]] || { echo "ERROR: --iso file required" >&2; exit 1; }
[[ -n "${OUT_DIR}" && -n "${JSON_OUT}" ]] || { echo "ERROR: --out-dir and --json-out required" >&2; exit 1; }
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo "ERROR: /dev/kvm not accessible; KVM is required for full Win11 VM install" >&2; exit 1; }

mkdir -p -- "${OUT_DIR}/screenshots" "${OUT_DIR}/logs"
WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/win11-vm-${LABEL}.XXXXXX")"

OVMF_SB_CODE="/usr/share/OVMF/OVMF_CODE_4M.secboot.fd"
OVMF_SB_VARS="/usr/share/OVMF/OVMF_VARS_4M.ms.fd"
[[ -f "${OVMF_SB_CODE}" && -f "${OVMF_SB_VARS}" ]] || { echo "ERROR: OVMF Secure Boot firmware/MS vars missing" >&2; exit 1; }
cp -- "${OVMF_SB_VARS}" "${WORK}/OVMF_VARS.fd"

DISK_QCOW2="${WORK}/win11.qcow2"
qemu-img create -f qcow2 "${DISK_QCOW2}" "${DISK_SIZE}" >/dev/null

mkdir -p -- "${WORK}/tpm"
swtpm socket --tpmstate dir="${WORK}/tpm" \
  --ctrl type=unixio,path="${WORK}/swtpm.sock" \
  --tpm2 --log level=0 &
SWTPM_PID=$!
sleep 1

QMP_SOCK="${WORK}/qmp.sock"
T0="$(date +%s)"

qemu-system-x86_64 \
  -enable-kvm \
  -machine "q35,smm=on" \
  -cpu host \
  -m 8192 \
  -smp 4 \
  -display none \
  -vga std \
  -no-reboot \
  -global "driver=cfi.pflash01,property=secure,value=on" \
  -drive "if=pflash,format=raw,readonly=on,file=${OVMF_SB_CODE}" \
  -drive "if=pflash,format=raw,file=${WORK}/OVMF_VARS.fd" \
  -chardev "socket,id=chrtpm,path=${WORK}/swtpm.sock" \
  -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
  -device "tpm-tis,tpmdev=tpm0" \
  -drive "file=${DISK_QCOW2},format=qcow2,if=ide,index=0,media=disk" \
  -drive "file=${ISO_PATH},format=raw,if=ide,index=2,media=cdrom,readonly=on" \
  -boot order=dc \
  -qmp "unix:${QMP_SOCK},server,nowait" \
  2>"${OUT_DIR}/logs/qemu.stderr.log" &
QEMU_PID=$!

BOOT_OK=0
SHOT=0
DEADLINE=$((T0 + TIMEOUT_SEC))
while kill -0 "${QEMU_PID}" 2>/dev/null; do
  NOW="$(date +%s)"
  if (( NOW >= DEADLINE )); then
    echo "[vm-install:${LABEL}] Timeout reached (${TIMEOUT_SEC}s); stopping VM"
    kill "${QEMU_PID}" 2>/dev/null || true
    break
  fi
  sleep 20
  SHOT=$((SHOT + 1))
  PPM="${OUT_DIR}/screenshots/shot_$(printf '%03d' "${SHOT}").ppm"
  python3 - "${QMP_SOCK}" "${PPM}" <<'PY' || true
import json, socket, sys
sock, ppm = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
s.connect(sock)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)
s.sendall((json.dumps({"execute": "screendump", "arguments": {"filename": ppm}}) + "\n").encode())
s.recv(4096)
s.close()
PY
  if [[ -s "${PPM}" ]]; then
    BOOT_OK=1
  fi
done
wait "${QEMU_PID}" 2>/dev/null || true
QEMU_PID=""

T1="$(date +%s)"
DURATION=$((T1 - T0))

SETUPCOMPLETE_OK=0
FIRSTLOGON_OK=0
SETUPERR_LINES=0
SETUP_OK=0
DRIVER_EVIDENCE=0

sudo modprobe nbd max_part=8 || true
NBD_DEV="/dev/nbd0"
sudo qemu-nbd --read-only --connect="${NBD_DEV}" "${DISK_QCOW2}"
sleep 2
MNT_DIR="${WORK}/mnt"
mkdir -p -- "${MNT_DIR}"

for part in "${NBD_DEV}p"*; do
  [[ -b "${part}" ]] || continue
  if sudo mount -o ro -t ntfs-3g "${part}" "${MNT_DIR}" 2>/dev/null; then
    if [[ -d "${MNT_DIR}/Windows" ]]; then
      SETUP_OK=1
      for rel in \
        "Win11MacOS/logs/setupcomplete.log" \
        "Win11MacOS/logs/first-logon.log" \
        "Win11MacOS/logs/trust-report.txt" \
        "Win11MacOS/logs/cursor-verification.json" \
        "Windows/Panther/setupact.log" \
        "Windows/Panther/setuperr.log"; do
        if [[ -f "${MNT_DIR}/${rel}" ]]; then
          cp -- "${MNT_DIR}/${rel}" "${OUT_DIR}/logs/$(basename -- "${rel}")"
        fi
      done
      [[ -f "${OUT_DIR}/logs/setupcomplete.log" ]] && SETUPCOMPLETE_OK=1
      [[ -f "${OUT_DIR}/logs/first-logon.log" ]] && FIRSTLOGON_OK=1
      if [[ -f "${OUT_DIR}/logs/setuperr.log" ]]; then
        SETUPERR_LINES="$(wc -l < "${OUT_DIR}/logs/setuperr.log" | tr -d ' ')"
      fi
      if [[ -n "${EXPECT_DRIVER}" && -f "${OUT_DIR}/logs/setupact.log" ]]; then
        if grep -qiF "${EXPECT_DRIVER}" "${OUT_DIR}/logs/setupact.log"; then
          DRIVER_EVIDENCE=1
        fi
      fi
      sudo umount "${MNT_DIR}" || true
      break
    fi
    sudo umount "${MNT_DIR}" || true
  fi
done

sudo qemu-nbd --disconnect "${NBD_DEV}" || true
NBD_DEV=""

mkdir -p -- "$(dirname -- "${JSON_OUT}")"
python3 - "${JSON_OUT}" "${LABEL}" "${ENGINE}" "${BOOT_OK}" "${SETUP_OK}" "${DURATION}" "${SHOT}" "${SETUPCOMPLETE_OK}" "${FIRSTLOGON_OK}" "${SETUPERR_LINES}" "${EXPECT_DRIVER}" "${DRIVER_EVIDENCE}" <<'PY'
import json, sys, time
out, label, engine, boot_ok, setup_ok, dur, shots, sc_ok, fl_ok, err_lines, exp_drv, drv_ev = sys.argv[1:13]
ok = bool(int(boot_ok)) and bool(int(setup_ok))
if exp_drv and not int(drv_ev):
    ok = False
data = {
    "suite": f"vm-install-{label}",
    "label": label,
    "engine": engine,
    "status": "pass" if ok else "fail",
    "boot_ok": bool(int(boot_ok)),
    "setup_ok": bool(int(setup_ok)),
    "duration_sec": int(dur),
    "screenshots": int(shots),
    "setupcomplete_log_present": bool(int(sc_ok)),
    "first_logon_log_present": bool(int(fl_ok)),
    "setuperr_lines": int(err_lines),
    "expected_driver": exp_drv or None,
    "driver_loaded_evidence": bool(int(drv_ev)) if exp_drv else None,
    "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
PY

echo "[vm-install:${LABEL}] Done in ${DURATION}s (boot_ok=${BOOT_OK}, setup_ok=${SETUP_OK}, shots=${SHOT}, driver_ev=${DRIVER_EVIDENCE})"
