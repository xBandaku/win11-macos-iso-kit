#!/usr/bin/env bash
# run-vm-install.sh - Hands-off Windows 11 VM install with QEMU + KVM + OVMF Secure Boot + swtpm.
#
# VM: q35, OVMF_CODE_4M.secboot + OVMF_VARS_4M.ms (Secure Boot), swtpm TPM 2.0,
# 8 GB RAM, 4 vCPUs, 80 GB thin qcow2 disk (>= 64 GB Windows 11 minimum).
#
# Verdict (see vm-verdict.py): PASS only with positive evidence, i.e. setupcomplete.log
# or first-logon.log extracted from the installed disk, and no timeout. A timeout,
# missing evidence, or a QEMU error is FAIL and the script exits 1.
#
# Diagnostics: periodic screendumps via QMP converted to PNG, a final screendump,
# and Panther setupact.log/setuperr.log from both \$WINDOWS.~BT\Sources\Panther and
# Windows\Panther, collected by mounting the qcow2 read-only (qemu-nbd -r + ntfs-3g).
# Never leaves or copies .iso/.wim/.esd/.swm/.qcow2 files into the artifact output directory.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

ISO_PATH=""
OUT_DIR=""
JSON_OUT=""
ENGINE="unknown"
LABEL="kit"
EXPECT_DRIVER=""
TIMEOUT_SEC=4200
DISK_SIZE="80G"
BOOT_KEY_WINDOW_SEC=20
ANSWER_ISO=""
CI_COMPLETION=0
GUEST_SHUTDOWN=0
WORK=""
SWTPM_PID=""
QMP_EVENT_PID=""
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
  --timeout SEC         Max install time in seconds (default: 4200)
  --answer-iso PATH     Optional second CD-ROM with autounattend.xml at its root (baseline only)
  --ci-completion-shutdown
                        CI only: create temporary test media that shuts down the guest
                        when first logon writes a terminal marker
  -h, --help            Show this help

NBD operations run only when GITHUB_ACTIONS=true or CI=true (or CI=1).
Set WIN11_VM_ALLOW_LOCAL_NBD=1 to explicitly allow them outside CI.
EOF
}

# NBD and the associated mounts operate on host block devices.
nbd_environment_allowed() {
  [[ "${GITHUB_ACTIONS:-}" == "true" || "${CI:-}" == "true" || "${CI:-}" == "1" || "${WIN11_VM_ALLOW_LOCAL_NBD:-}" == "1" ]]
}

require_nbd_environment() {
  if nbd_environment_allowed; then
    return 0
  fi
  echo "ERROR: refusing NBD operations outside GitHub Actions/CI. Set WIN11_VM_ALLOW_LOCAL_NBD=1 to opt in explicitly." >&2
  exit 1
}

OWNED_WORK=""
# Remove only temporary directories created by this script.
# True when target is a mount point. Uses mountinfo so a root-owned FUSE mount is
# visible to an unprivileged caller; mountpoint -q stats the mount and can fail.

# Read the decrypted volume boot sector. Logs OEM id, boot signature bytes, and the
# dislocker mount source. Does not change the volume.
dislocker_boot_oem() {
  local file="$1"
  sudo dd if="${file}" bs=512 count=1 status=none 2>/dev/null | dd bs=1 skip=3 count=8 status=none 2>/dev/null || true
}

log_dislocker_boot() {
  local part="$1" file="$2" info="" mounts=""
  info="$(sudo python3 - "${file}" <<'PYBOOT'
import os, sys
path = sys.argv[1]
try:
    with open(path, 'rb') as f:
        data = f.read(512)
except OSError as exc:
    print(f"read failed: {exc}")
    raise SystemExit(0)
print(
    f"bytes={len(data)} oem={data[3:11]!r} boot_sig={data[510:512].hex() if len(data) >= 512 else 'short'} "
    f"zero={int(not any(data))}"
)
PYBOOT
)"
  mounts="$(awk -v d="${DISLOCKER_DIR}" '$5 == d { print $0 }' "${MOUNTINFO_FILE:-/proc/self/mountinfo}" | head -n 3)"
  log_action "Dislocker decrypted boot sector for ${part}: ${info:-unavailable}; mountinfo: ${mounts:-not listed}"
}

harness_is_mounted() {
  local target="$1" resolved
  [[ -n "${target}" ]] || return 1
  resolved="$(readlink -f -- "${target}" 2>/dev/null || printf '%s' "${target}")"
  awk -v t="${resolved}" -v raw="${target}" '
    function unesc(s) {
      gsub(/\\040/, " ", s)
      gsub(/\\011/, "\t", s)
      gsub(/\\012/, "\n", s)
      gsub(/\\134/, "\\", s)
      return s
    }
    { mp = unesc($5); if (mp == t || mp == raw) found = 1 }
    END { exit found ? 0 : 1 }
  ' "${MOUNTINFO_FILE:-/proc/self/mountinfo}"
}

# shellcheck disable=SC2317 # Invoked by traps.
cleanup() {
  local rc=$? cleanup_dir cleanup_base cleanup_allowed
  if [[ $# -gt 0 ]]; then
    rc="$1"
  fi
  trap - EXIT
  trap '' INT TERM
  set +e
  if [[ -n "${OUT_DIR:-}" && -d "${OUT_DIR}/logs" ]]; then
    printf '%s [vm-install:%s] Free disk at end of VM job: %s KiB available on /\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${LABEL}" "$(df -Pk / | awk 'NR==2 {print $4}')" >> "${OUT_DIR}/logs/driver-actions.log" 2>/dev/null || true
  fi
  if nbd_environment_allowed; then
    if declare -F umount_ntfs_ro >/dev/null 2>&1 && declare -F disconnect_live_nbd >/dev/null 2>&1; then
      umount_ntfs_ro "${MNT_DIR:-}" || true
      if [[ -n "${WORK:-}" && -f "${WORK}/live-offset-nbds" ]]; then
        while IFS= read -r cleanup_nbd; do
          if [[ -n "${cleanup_nbd}" ]]; then disconnect_owned_nbd "${cleanup_nbd}" || true; fi
        done < "${WORK}/live-offset-nbds"
        rm -f -- "${WORK}/live-offset-nbds"
      fi
    else
      if [[ -n "${MNT_DIR:-}" ]] && harness_is_mounted "${MNT_DIR}" 2>/dev/null; then
        sudo umount "${MNT_DIR}" 2>/dev/null
      fi
      if [[ -n "${DISLOCKER_DIR:-}" ]] && harness_is_mounted "${DISLOCKER_DIR}" 2>/dev/null; then
        sudo umount "${DISLOCKER_DIR}" 2>/dev/null
      fi
    fi
    if declare -F disconnect_owned_nbd >/dev/null 2>&1 && [[ -n "${WORK:-}" && -f "${WORK}/owned-nbds" ]]; then
      while IFS= read -r cleanup_nbd; do
        if [[ "${cleanup_nbd}" =~ ^/dev/nbd[0-9]+$ ]]; then disconnect_owned_nbd "${cleanup_nbd}" || true; fi
      done < "${WORK}/owned-nbds"
    fi
  fi
  if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null
    wait "${QEMU_PID}" 2>/dev/null
  fi
  if [[ -n "${QMP_EVENT_PID}" ]]; then
    kill "${QMP_EVENT_PID}" 2>/dev/null
    wait "${QMP_EVENT_PID}" 2>/dev/null
  fi
  if [[ -n "${SWTPM_PID}" ]]; then
    kill "${SWTPM_PID}" 2>/dev/null
    wait "${SWTPM_PID}" 2>/dev/null
  fi
  for cleanup_dir in "${OWNED_WORK:-}" ''; do
    [[ -n "$cleanup_dir" ]] || continue
    cleanup_allowed=0
    if [[ "$cleanup_dir" == /tmp/?* ]]; then
      cleanup_allowed=1
    else
      # Respect an explicitly configured temporary base, only for this script's own directory.
      cleanup_base="${RUNNER_TEMP:-}"
      if [[ "$cleanup_base" == /* && "$cleanup_base" != / && "$cleanup_dir" == "${cleanup_base%/}"/?* ]]; then
        cleanup_allowed=1
      fi
    fi
    case "$cleanup_dir/" in
      */../*|*/./*) cleanup_allowed=0 ;;
    esac
    if [[ "$cleanup_allowed" -eq 1 && -d "$cleanup_dir" && ! -L "$cleanup_dir" ]]; then
      if [[ -n "${MNT_DIR:-}" ]] && harness_is_mounted "${MNT_DIR}" 2>/dev/null; then
        echo "WARN: not removing ${cleanup_dir} because ${MNT_DIR} is still mounted" >&2
      elif [[ -n "${DISLOCKER_DIR:-}" ]] && harness_is_mounted "${DISLOCKER_DIR}" 2>/dev/null; then
        echo "WARN: not removing ${cleanup_dir} because ${DISLOCKER_DIR} is still mounted" >&2
      else
        rm -rf -- "$cleanup_dir" || true
      fi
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
    --iso) ISO_PATH="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --json-out) JSON_OUT="$2"; shift 2 ;;
    --engine) ENGINE="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --expect-driver) EXPECT_DRIVER="$2"; shift 2 ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    --answer-iso) ANSWER_ISO="$2"; shift 2 ;;
    --ci-completion-shutdown) CI_COMPLETION=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[[ -n "${ISO_PATH}" && -f "${ISO_PATH}" ]] || { echo "ERROR: --iso file required" >&2; exit 1; }
[[ -n "${OUT_DIR}" && -n "${JSON_OUT}" ]] || { echo "ERROR: --out-dir and --json-out required" >&2; exit 1; }
[[ -z "${ANSWER_ISO}" || -f "${ANSWER_ISO}" ]] || { echo "ERROR: --answer-iso file not found: ${ANSWER_ISO}" >&2; exit 1; }
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo "ERROR: /dev/kvm not accessible; KVM is required for full Win11 VM install" >&2; exit 1; }

require_nbd_environment

mkdir -p -- "${OUT_DIR}/screenshots" "${OUT_DIR}/logs"
WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/win11-vm-${LABEL}.XXXXXX")"
OWNED_WORK="$WORK"

OVMF_SB_CODE="/usr/share/OVMF/OVMF_CODE_4M.secboot.fd"
OVMF_SB_VARS="/usr/share/OVMF/OVMF_VARS_4M.ms.fd"
[[ -f "${OVMF_SB_CODE}" && -f "${OVMF_SB_VARS}" ]] || { echo "ERROR: OVMF Secure Boot firmware/MS vars missing" >&2; exit 1; }
cp -- "${OVMF_SB_VARS}" "${WORK}/OVMF_VARS.fd"

GUEST_INSTALL_ISO="${ISO_PATH}"
GUEST_INSTALL_FORMAT=raw
GUEST_SECOND_CD="${ANSWER_ISO}"
if [[ "${CI_COMPLETION}" -eq 1 ]]; then
  if [[ "${LABEL}" == "baseline" || "${ENGINE}" == "stock" || -n "${ANSWER_ISO}" ]]; then
    echo "ERROR: --ci-completion-shutdown is only for kit test images without another answer ISO" >&2
    exit 1
  fi
  python3 "${SCRIPT_DIR}/ci-completion.py" --iso "${ISO_PATH}" --work "${WORK}"
  GUEST_INSTALL_ISO="${WORK}/ci-install-overlay.qcow2"
  GUEST_INSTALL_FORMAT=qcow2
  GUEST_SECOND_CD="${WORK}/ci-completion.iso"
  echo "[vm-install:${LABEL}] CI-only completion shutdown enabled on temporary test media; original ISO unchanged"
fi

DISK_QCOW2="${WORK}/win11.qcow2"
qemu-img create -f qcow2 "${DISK_QCOW2}" "${DISK_SIZE}" >/dev/null
echo "[vm-install:${LABEL}] Disk: thin qcow2 ${DISK_SIZE}"

mkdir -p -- "${WORK}/tpm"
swtpm socket --tpmstate dir="${WORK}/tpm" \
  --ctrl type=unixio,path="${WORK}/swtpm.sock" \
  --tpm2 --log level=0 &
SWTPM_PID=$!
sleep 1

QMP_SOCK="${WORK}/qmp.sock"
QMP_EVENTS_SOCK="${WORK}/qmp-events.sock"
T0="$(date +%s)"

# locking=off lets the harness attach the qcow2 read-only with qemu-nbd while the VM runs,
# so it can look for completion evidence and stop before the timeout.
# Disk bootindex 0, install CD bootindex 1, answer-file CD bootindex 2.
# Do not also pass -boot order=dc: that puts the CD ahead of the disk, so the
# reboot after Setup's first pass returns to the installation media.
fail_storage_args() {
  local reason="$1"
  echo "ERROR: ${reason}; QEMU will not be started" >&2
  mkdir -p -- "$(dirname -- "${JSON_OUT}")"
  python3 - "${JSON_OUT}" "${LABEL}" "${ENGINE}" "${reason}" <<'PY'
import json, sys
path, label, engine, reason = sys.argv[1:]
with open(path, "w", encoding="utf-8") as f:
    json.dump({
        "suite": f"vm-install-{label}", "label": label, "engine": engine,
        "status": "fail", "reasons": [reason], "boot_ok": False,
        "setup_ok": False, "timed_out": False,
    }, f, indent=2)
    f.write("\n")
PY
  exit 1
}

STORAGE_ARGS=()
SECOND_CD_ARGS=()
if [[ -n "${GUEST_SECOND_CD}" ]]; then
  SECOND_CD_ARGS=(--answer-iso "${GUEST_SECOND_CD}")
fi
BOOT_ORDER_RC=0
python3 "${SCRIPT_DIR}/boot-order.py" args --disk "${DISK_QCOW2}" --install-iso "${GUEST_INSTALL_ISO}" --install-format "${GUEST_INSTALL_FORMAT}" "${SECOND_CD_ARGS[@]}" > "${WORK}/storage-args" || BOOT_ORDER_RC=$?
if (( BOOT_ORDER_RC != 0 )); then
  fail_storage_args "boot-order.py failed with exit status ${BOOT_ORDER_RC}"
fi
mapfile -d '' STORAGE_ARGS < "${WORK}/storage-args"
if (( ${#STORAGE_ARGS[@]} == 0 )); then
  fail_storage_args "boot-order.py returned no storage arguments"
fi
if ! python3 - "${WORK}/storage-args" "${DISK_QCOW2}" "${GUEST_INSTALL_ISO}" "${GUEST_INSTALL_FORMAT}" "${GUEST_SECOND_CD}" <<'PY'
import sys
from pathlib import Path
raw = Path(sys.argv[1]).read_bytes()
if not raw.endswith(b"\0"):
    sys.exit(1)
args = raw[:-1].decode("utf-8", "surrogateescape").split("\0")
if len(args) % 2:
    sys.exit(1)
pairs = list(zip(args[::2], args[1::2]))
if any(k not in ("-drive", "-device") or not v for k, v in pairs):
    sys.exit(1)
drives = [v for k, v in pairs if k == "-drive"]
devices = [v for k, v in pairs if k == "-device"]
expected = [
    (sys.argv[2], "qcow2", "disk0", "ide-hd"),
    (sys.argv[3], sys.argv[4], "installcd", "ide-cd"),
]
if sys.argv[5]:
    expected.append((sys.argv[5], "raw", "answercd", "ide-cd"))
for path, fmt, ident, device in expected:
    prefix = f"file={path},format={fmt},if=none,id={ident}"
    if not any(d == prefix or d.startswith(prefix + ",") for d in drives):
        sys.exit(1)
    if not any(d.startswith(device + ",") and f"drive={ident}" in d.split(",") for d in devices):
        sys.exit(1)
PY
then
  fail_storage_args "boot-order.py returned incomplete or malformed storage arguments"
fi
if [[ -n "${ANSWER_ISO}" ]]; then
  echo "[vm-install:${LABEL}] Attaching test-only answer ISO as second CD-ROM (bootindex 2, never ejected): ${ANSWER_ISO}"
fi

# Disable nested virtualization exposure (-vmx/-svm) and enable Hyper-V enlightenments
# in the test VM so Windows 11 24H2 does not crash under GitHub nested KVM.
CPU_MODEL="host,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time,hv_vpindex,hv_runtime,hv_synic,hv_stimer,hv_reset,hv_frequencies"
if grep -qw vmx /proc/cpuinfo 2>/dev/null; then CPU_MODEL="${CPU_MODEL},-vmx"; fi
if grep -qw svm /proc/cpuinfo 2>/dev/null; then CPU_MODEL="${CPU_MODEL},-svm"; fi
echo "[vm-install:${LABEL}] QEMU CPU model: ${CPU_MODEL}"

qemu-system-x86_64 \
  -enable-kvm \
  -machine "q35,smm=on" \
  -cpu "${CPU_MODEL}" \
  -m 8192 \
  -smp 4 \
  -display none \
  -vga std \
  -global "driver=cfi.pflash01,property=secure,value=on" \
  -drive "if=pflash,format=raw,readonly=on,file=${OVMF_SB_CODE}" \
  -drive "if=pflash,format=raw,file=${WORK}/OVMF_VARS.fd" \
  -chardev "socket,id=chrtpm,path=${WORK}/swtpm.sock" \
  -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
  -device "tpm-tis,tpmdev=tpm0" \
  "${STORAGE_ARGS[@]}" \
  -netdev "user,id=net0" \
  -device "e1000e,netdev=net0" \
  -device "qemu-xhci" \
  -device "usb-tablet" \
  -qmp "unix:${QMP_SOCK},server,nowait" \
  -qmp "unix:${QMP_EVENTS_SOCK},server,nowait" \
  2>"${OUT_DIR}/logs/qemu.stderr.log" &
QEMU_PID=$!

# Record QMP RESET events on a dedicated connection so a reboot is not missed
# between the short per-command QMP connections.
QMP_EVENTS="${WORK}/qmp-events.log"
: > "${QMP_EVENTS}"
python3 - "${QMP_EVENTS_SOCK}" "${QMP_EVENTS}" <<'PY' &
import json, socket, sys, time
sock_path, log_path = sys.argv[1], sys.argv[2]
deadline = time.time() + 30
s = None
while time.time() < deadline:
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(5)
        s.connect(sock_path)
        break
    except OSError:
        time.sleep(0.2)
        s = None
if s is None:
    sys.exit(0)
try:
    s.recv(4096)
    s.sendall(b'{"execute":"qmp_capabilities"}\n')
except OSError:
    sys.exit(0)
buf = b""
s.settimeout(1.0)
while True:
    try:
        chunk = s.recv(4096)
    except socket.timeout:
        continue
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        try:
            msg = json.loads(line.decode())
        except Exception:
            continue
        ev = msg.get("event")
        if ev:
            with open(log_path, "a", encoding="utf-8") as f:
                f.write(ev + "\n")
PY
QMP_EVENT_PID=$!

# QMP helper: screendump <ppm> | send-key <qcode> | quit
qmp() {
  python3 - "${QMP_SOCK}" "$@" <<'PY'
import json, socket, sys
sock = sys.argv[1]
cmd = sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5.0)
s.connect(sock)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)
if cmd == "screendump":
    msg = {"execute": "screendump", "arguments": {"filename": sys.argv[3]}}
elif cmd == "send-key":
    # One or more qcodes sent together as a chord, e.g. send-key alt n
    msg = {"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": k} for k in sys.argv[3:]]}}
elif cmd == "send-key-seq":
    # qcodes sent one after another, e.g. send-key-seq tab tab ret
    for k in sys.argv[3:]:
        s.sendall((json.dumps({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": k}]}}) + "\n").encode())
        s.recv(4096)
    s.close()
    sys.exit(0)
elif cmd == "quit":
    msg = {"execute": "quit"}
elif cmd == "system_powerdown":
    msg = {"execute": "system_powerdown"}
elif cmd == "nbd-export-start":
    port = str(sys.argv[3])
    dev = sys.argv[4]
    def _send(obj):
        s.sendall((json.dumps(obj) + "\n").encode())
        while True:
            buf = b""
            while b"\n" not in buf:
                chunk = s.recv(4096)
                if not chunk:
                    break
                buf += chunk
            resp = json.loads(buf.decode().splitlines()[0])
            if "event" not in resp:
                return resp
    blk = _send({"execute": "query-block"})
    nodes = [b["inserted"]["node-name"] for b in blk.get("return", []) if b.get("device") == dev and b.get("inserted")]
    if not nodes:
        print(f"device {dev} not found in query-block", file=sys.stderr)
        sys.exit(1)
    r1 = _send({"execute": "nbd-server-start", "arguments": {"addr": {"type": "inet", "data": {"host": "127.0.0.1", "port": port}}}})
    if "error" in r1 and "already running" not in str(r1["error"]).lower():
        print(json.dumps(r1), file=sys.stderr)
        sys.exit(1)
    r2 = _send({"execute": "block-export-add", "arguments": {"type": "nbd", "id": f"exp-{dev}", "node-name": nodes[0], "name": dev, "writable": False}})
    if "error" in r2 and "already exists" not in str(r2["error"]).lower():
        print(json.dumps(r2), file=sys.stderr)
        sys.exit(1)
    print(json.dumps({"ok": True, "node": nodes[0], "uri": f"nbd://127.0.0.1:{port}/{dev}"}))
    s.close()
    sys.exit(0)
elif cmd == "mouse-move":
    ax, ay = int(sys.argv[3]), int(sys.argv[4])
    msg = {"execute": "input-send-event", "arguments": {"events": [{"type": "abs", "data": {"axis": "x", "value": ax}}, {"type": "abs", "data": {"axis": "y", "value": ay}}]}}
elif cmd == "click":
    ax, ay = int(sys.argv[3]), int(sys.argv[4])
    for evs in (
        [{"type": "abs", "data": {"axis": "x", "value": ax}}, {"type": "abs", "data": {"axis": "y", "value": ay}}],
        [{"type": "btn", "data": {"button": "left", "down": True}}],
        [{"type": "btn", "data": {"button": "left", "down": False}}],
    ):
        s.sendall((json.dumps({"execute": "input-send-event", "arguments": {"events": evs}}) + "\n").encode())
        s.recv(4096)
    s.close()
    sys.exit(0)
elif cmd == "eject":
    # eject <id>: force-eject a CD identified by its -drive id.
    msg = {"execute": "eject", "arguments": {"device": sys.argv[3], "force": True}}
else:
    sys.exit(2)
s.sendall((json.dumps(msg) + "\n").encode())
reply = s.recv(4096).decode(errors="replace")
s.close()
if cmd == "eject" and '"error"' in reply:
    sys.stderr.write(reply)
    sys.exit(1)
PY
}

to_png() {
  local src="$1" dst="$2"
  if command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg -loglevel error -y -i "${src}" "${dst}" </dev/null && rm -f -- "${src}" && return 0
  fi
  python3 - "${src}" "${dst}" <<'PY' && rm -f -- "${src}"
import sys
from PIL import Image
Image.open(sys.argv[1]).save(sys.argv[2])
PY
}

# Return 0 if partition should be skipped before attempting an NTFS mount (EFI/vfat, swap,
# or small unformatted GPT MSR < 100 MiB). Logs the skip reason when log_err=1.
should_skip_partition() {
  local part="$1" log_err="${2:-0}" fstype="" size_bytes=0
  fstype="$(sudo blkid -o value -s TYPE "${part}" 2>/dev/null || true)"
  size_bytes="$(sudo blockdev --getsize64 "${part}" 2>/dev/null || echo 0)"
  case "${fstype}" in
    vfat|msdos|fat|fat16|fat32|swap|ext2|ext3|ext4)
      [[ "${log_err}" -eq 1 ]] && log_action "Skipping non-NTFS partition ${part} (fstype=${fstype}, size=${size_bytes}B)"
      return 0
      ;;
  esac
  if [[ -z "${fstype}" && "${size_bytes}" -lt 104857600 ]]; then
    [[ "${log_err}" -eq 1 ]] && log_action "Skipping small unformatted partition ${part} (likely GPT MSR; size=${size_bytes}B)"
    return 0
  fi
  return 1
}

log_partition_table() {
  local dev="$1" out=""
  out="$(sudo lsblk -o NAME,SIZE,FSTYPE,PARTTYPENAME,PARTLABEL "${dev}" 2>&1 || true)"
  log_action "Partition table for ${dev} (lsblk):"$'\n'"${out}"
  out="$(sudo blkid "${dev}"* 2>&1 || true)"
  log_action "Partition metadata for ${dev} (blkid):"$'\n'"${out}"
}

# Mount an NTFS partition read-only, falling back to ro,norecover / ntfs3 ro,force when
# Windows left the volume dirty or hibernated. Never writes to the disk image (never remove_hiberfile).
mount_ntfs_ro() {
  local part="$1" mnt="$2" log_err="${3:-0}" fstype="" err1="" err2="" err3=""
  require_nbd_environment
  if should_skip_partition "${part}" "${log_err}"; then
    return 1
  fi
  fstype="$(sudo blkid -o value -s TYPE "${part}" 2>/dev/null || true)"
  if [[ "${fstype}" == "BitLocker" ]]; then
    if ! command -v dislocker >/dev/null 2>&1; then
      [[ "${log_err}" -eq 1 ]] && log_action "WARN: ${part} is BitLocker-encrypted (fstype=BitLocker) and dislocker is not installed"
      return 1
    fi
    local dl_meta=""
    if [[ "${log_err}" -eq 1 ]] && command -v dislocker-metadata >/dev/null 2>&1; then
      dl_meta="$(sudo dislocker-metadata -V "${part}" 2>&1 | grep -iE "version|state|status|convert|encrypt|percent|clear key|datum" | head -n 12 || true)"
      [[ -n "${dl_meta}" ]] && log_action "BitLocker metadata for ${part} (dislocker-metadata):"$'\n'"${dl_meta}"
    fi
    mkdir -p -- "${DISLOCKER_DIR}"
    if harness_is_mounted "${DISLOCKER_DIR}" 2>/dev/null; then
      if ! umount_ntfs_ro "${mnt}"; then
        return 1
      fi
    fi
    local dl_err=""
    if ! dl_err="$(sudo dislocker -V "${part}" --clearkey --readonly -- "${DISLOCKER_DIR}" 2>&1)"; then
      [[ "${log_err}" -eq 1 ]] && log_action "WARN: dislocker --clearkey --readonly failed on ${part} (clear key unavailable or unsupported): ${dl_err}"
      return 1
    fi
    if ! sudo test -e "${DISLOCKER_DIR}/dislocker-file"; then
      [[ "${log_err}" -eq 1 ]] && log_action "WARN: dislocker mounted ${part} but dislocker-file is missing"
      sudo umount "${DISLOCKER_DIR}" 2>/dev/null || true
      return 1
    fi
    local dl_file="${DISLOCKER_DIR}/dislocker-file"
    log_dislocker_boot "${part}" "${dl_file}"
    local boot_oem=""
    boot_oem="$(dislocker_boot_oem "${dl_file}")"
    if [[ "${boot_oem}" != "NTFS    " ]]; then
      local retry
      for retry in 1 2; do
        log_action "Decrypted boot sector on ${part} is not NTFS (oem=$(printf '%q' "${boot_oem}")); remounting dislocker, retry ${retry}"
        umount_ntfs_ro "${mnt}" || true
        harness_unmount "${DISLOCKER_DIR}" || true
        sleep 0.5
        if harness_is_mounted "${DISLOCKER_DIR}"; then
          log_action "WARN: dislocker mount ${DISLOCKER_DIR} is still mounted before retry ${retry}"
          break
        fi
        if ! dl_err="$(sudo dislocker -V "${part}" --clearkey --readonly -- "${DISLOCKER_DIR}" 2>&1)"; then
          log_action "WARN: dislocker retry ${retry} failed on ${part}: ${dl_err}"
          break
        fi
        log_dislocker_boot "${part}" "${dl_file}"
        boot_oem="$(dislocker_boot_oem "${dl_file}")"
        if [[ "${boot_oem}" == "NTFS    " ]]; then
          break
        fi
      done
    fi
    if err1="$(sudo mount -o ro,loop -t ntfs-3g "${dl_file}" "${mnt}" 2>&1)"; then
      [[ "${log_err}" -eq 1 ]] && log_action "Mounted BitLocker partition ${part} read-only via dislocker --clearkey + ntfs-3g (ro,loop)"
      return 0
    fi
    if err2="$(sudo mount -o ro,loop,norecover -t ntfs-3g "${dl_file}" "${mnt}" 2>&1)"; then
      [[ "${log_err}" -eq 1 ]] && log_action "Mounted BitLocker partition ${part} read-only via dislocker --clearkey + ntfs-3g (ro,loop,norecover)"
      return 0
    fi
    if err3="$(sudo mount -o ro,loop,force -t ntfs3 "${dl_file}" "${mnt}" 2>&1)"; then
      [[ "${log_err}" -eq 1 ]] && log_action "Mounted BitLocker partition ${part} read-only via dislocker --clearkey + ntfs3 (ro,loop,force)"
      return 0
    fi
    if [[ "${log_err}" -eq 1 ]]; then
      log_action "WARN: dislocker --clearkey succeeded on ${part} but read-only NTFS loop mount failed | ntfs-3g ro,loop: ${err1} | ntfs-3g ro,loop,norecover: ${err2} | ntfs3 ro,loop,force: ${err3}"
      if [[ "${err1}" == *"NTFS signature is missing"* || "${err2}" == *"NTFS signature is missing"* ]]; then
        if [[ "${dl_meta}" == *"Size of conversion region: 0"* || "${dl_meta}" == *"ENCRYPTED (4)"* ]]; then
          log_action "DIAG: ${part} is fully BitLocker-encrypted (conversion complete), but NTFS boot signature was not readable through dislocker-file (possible unclean shutdown or dirty NTFS state)"
        else
          log_action "DIAG: ${part} appears to be mid-BitLocker conversion (clearkey present, NTFS boot signature not yet readable through dislocker-file); read-only mount is unavailable until Windows completes conversion"
        fi
      fi
    fi
    umount_ntfs_ro "${mnt}" || true
    return 1
  fi
  if err1="$(sudo mount -o ro -t ntfs-3g "${part}" "${mnt}" 2>&1)"; then
    [[ "${log_err}" -eq 1 ]] && log_action "Mounted ${part} read-only via ntfs-3g (ro; fstype=${fstype:-unknown})"
    return 0
  fi
  if err2="$(sudo mount -o ro,norecover -t ntfs-3g "${part}" "${mnt}" 2>&1)"; then
    [[ "${log_err}" -eq 1 ]] && log_action "Mounted ${part} read-only via ntfs-3g (ro,norecover; fstype=${fstype:-unknown})"
    return 0
  fi
  if err3="$(sudo mount -o ro,force -t ntfs3 "${part}" "${mnt}" 2>&1)"; then
    [[ "${log_err}" -eq 1 ]] && log_action "Mounted ${part} read-only via ntfs3 (ro,force; fstype=${fstype:-unknown})"
    return 0
  fi
  if [[ "${log_err}" -eq 1 ]]; then
    log_action "WARN: read-only NTFS mount failed for ${part} (fstype=${fstype:-unknown}) | ntfs-3g ro: ${err1} | ntfs-3g ro,norecover: ${err2} | ntfs3 ro,force: ${err3}"
  fi
  return 1
}

wake_display() {
  qmp send-key shift_l >/dev/null 2>&1 || true
  qmp mouse-move 16384 16384 >/dev/null 2>&1 || true
  qmp mouse-move 16448 16384 >/dev/null 2>&1 || true
}

# Print loop devices attached to the current dislocker file or to the given NBD device.
nbd_attached_loops() {
  local dev="${1:-}" scope="${2:-all}" sys="${NBD_SYSFS_ROOT:-/sys/class/block}"
  local entry backing loop deleted suffix matched
  for entry in "${sys}"/loop[0-9]*; do
    loop="${entry##*/}"
    [[ "${loop}" =~ ^loop[0-9]+$ && -d "${entry}/loop" ]] || continue
    backing=""
    if [[ -r "${entry}/loop/backing_file" ]]; then
      IFS= read -r backing < "${entry}/loop/backing_file" || true
    else
      backing="$(sudo cat "${entry}/loop/backing_file" 2>/dev/null || true)"
    fi
    [[ -n "${backing}" ]] || continue
    deleted="${backing% (deleted)}"
    matched=0
    if [[ -n "${DISLOCKER_DIR:-}" ]] && [[ "${backing}" == "${DISLOCKER_DIR}/dislocker-file" || "${deleted}" == "${DISLOCKER_DIR}/dislocker-file" ]]; then
      matched=1
    elif [[ "${scope}" == "all" && -n "${dev}" ]]; then
      if [[ "${deleted}" == "${dev}" ]]; then
        matched=1
      elif [[ "${deleted}" == "${dev}p"* ]]; then
        suffix="${deleted#"${dev}"}"
        suffix="${suffix#p}"
        [[ "${suffix}" =~ ^[0-9]+$ ]] && matched=1
      fi
    fi
    if [[ "${matched}" -eq 1 ]]; then
      printf '/dev/%s\n' "${loop}"
    fi
  done
  return 0
}


harness_unmount() {
  local target="$1" attempt err=""
  [[ -n "${target}" ]] || return 0
  for attempt in 1 2 3; do
    if ! harness_is_mounted "${target}"; then
      return 0
    fi
    if err="$(sudo umount "${target}" 2>&1)"; then
      if ! harness_is_mounted "${target}"; then
        return 0
      fi
    fi
    if command -v fusermount >/dev/null 2>&1; then
      sudo fusermount -u "${target}" >/dev/null 2>&1 || true
    elif command -v fusermount3 >/dev/null 2>&1; then
      sudo fusermount3 -u "${target}" >/dev/null 2>&1 || true
    fi
    if ! harness_is_mounted "${target}"; then
      return 0
    fi
    if [[ "${attempt}" -ne 3 ]]; then sleep 0.2; fi
  done
  if harness_is_mounted "${target}"; then
    echo "WARN: could not unmount ${target}: ${err:-still mounted}" >&2
    return 1
  fi
  return 0
}

nbd_detach_loops() {
  local dev="${1:-}" scope="${2:-all}" loop failed=0
  while IFS= read -r loop; do
    [[ -n "${loop}" ]] || continue
    if ! sudo losetup -d "${loop}"; then
      echo "WARN: could not detach loop device ${loop}" >&2
      failed=1
    fi
  done < <(nbd_attached_loops "${dev}" "${scope}")
  return "${failed}"
}

umount_ntfs_ro() {
  local mnt="${1:-}" failed=0
  # The NTFS filesystem sits on a loop device, which sits on the dislocker file.
  if ! harness_unmount "${mnt}"; then
    return 1
  fi
  nbd_detach_loops "" dislocker || failed=1
  if [[ -n "${DISLOCKER_DIR:-}" ]]; then
    harness_unmount "${DISLOCKER_DIR}" || failed=1
  fi
  return "${failed}"
}

# Look for completion evidence on the disk while the VM runs (read-only via transient snapshot overlay).
LIVE_NBD_PORT=$((10809 + ($$ % 1000)))
LIVE_NBD_STARTED=0

ensure_live_nbd_export() {
  if [[ "${LIVE_NBD_STARTED}" -eq 1 ]]; then
    return 0
  fi
  local exp_out=""
  if exp_out="$(qmp nbd-export-start "${LIVE_NBD_PORT}" disk0 2>&1)"; then
    LIVE_NBD_STARTED=1
    log_action "Started QEMU built-in read-only NBD export: nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0 ${exp_out}"
    return 0
  fi
  log_action "WARN: could not start QEMU built-in NBD export on port ${LIVE_NBD_PORT}: ${exp_out}"
  return 1
}


# Kernel NBD partition nodes can exist while reads of those partitions return EIO.
# Never copy the whole live disk. If partition nodes fail, attach each GPT partition
# read-only with losetup offsets directly on the whole-device export. A later bounded
# read is capped at 512 MiB and is skipped when free space is too small.
LIVE_NBD_BOUNDED_CAP_BYTES=$((512 * 1024 * 1024))
LIVE_NBD_HDR_LOGGED=0

# Copy guest evidence without following symbolic links in the guest path.
# If the file is replaced by a link during the copy, discard the copied link
# before changing permissions, because chmod follows symbolic links.
copy_guest_file() {  # copy_guest_file <src> <dest>
  local src="$1" dest="$2" current
  current="$src"
  while [[ -n "$current" && "$current" != "${MNT_DIR}" && "$current" != "/" && "$current" != "." ]]; do
    if sudo test -L "$current"; then
      return 1
    fi
    current="$(dirname -- "$current")"
  done
  sudo test -f "$src" || return 1
  sudo cp -P --remove-destination -- "$src" "$dest" || return 1
  if sudo test -L "$dest" || ! sudo test -f "$dest"; then
    sudo rm -f -- "$dest"
    return 1
  fi
  sudo chmod a+r -- "$dest"
}

live_nbd_free_kb() {
  df -Pk "${WORK:-/tmp}" | awk 'NR==2 {print $4}'
}

live_nbd_dev_readable() {
  local dev="$1"
  [[ -b "${dev}" ]] || return 1
  if sudo dd if="${dev}" of=/dev/null bs=4096 count=1 status=none 2>/dev/null; then
    return 0
  fi
  sudo dd if="${dev}" of=/dev/null bs=512 count=1 status=none 2>/dev/null
}

live_nbd_readable_parts() {
  local part
  for part in "$@"; do
    if live_nbd_dev_readable "${part}"; then
      printf "%s\n" "${part}"
    fi
  done
}


# NBD devices this run attached. Only these may be disconnected.
record_owned_nbd() {
  local dev="$1"
  [[ "${dev}" =~ ^/dev/nbd[0-9]+$ ]] || return 0
  [[ -n "${WORK:-}" && -d "${WORK}" ]] || return 0
  if [[ -f "${WORK}/owned-nbds" ]] && grep -qxF -- "${dev}" "${WORK}/owned-nbds"; then
    return 0
  fi
  printf '%s\n' "${dev}" >> "${WORK}/owned-nbds"
}

nbd_owned_by_run() {
  local dev="$1"
  [[ -n "${WORK:-}" && -f "${WORK}/owned-nbds" ]] || return 1
  grep -qxF -- "${dev}" "${WORK}/owned-nbds"
}

forget_owned_nbd() {
  local dev="$1" tmp
  [[ -n "${WORK:-}" && -f "${WORK}/owned-nbds" ]] || return 0
  tmp="${WORK}/owned-nbds.tmp"
  grep -vxF -- "${dev}" "${WORK}/owned-nbds" > "${tmp}" || true
  mv -f -- "${tmp}" "${WORK}/owned-nbds"
}

# Disconnect only a device this run attached. Never touch another job's device.
disconnect_owned_nbd() {
  local dev="$1"
  if ! nbd_owned_by_run "${dev}"; then
    return 0
  fi
  if disconnect_live_nbd "${dev}"; then
    forget_owned_nbd "${dev}"
    return 0
  fi
  return 1
}


# Print anything that still refers to this NBD device. Return 1 unless it is fully clear.
nbd_check_clear() {
  local dev="$1" sys="${NBD_SYSFS_ROOT:-/sys/class/block}" base entry loop remaining="" size
  base="${dev##*/}"
  if [[ -e "${sys}/${base}/size" ]]; then
    size="$(cat "${sys}/${base}/size" 2>/dev/null || echo unknown)"
  else
    size=0
  fi
  if [[ "${size}" != "0" ]]; then
    remaining+=" size=${size:-unknown}"
  fi
  if [[ -e "${sys}/${base}/pid" ]]; then
    remaining+=" pid=$(cat "${sys}/${base}/pid" 2>/dev/null || echo present)"
  fi
  for entry in "${dev}"p[0-9]*; do
    if [[ -e "${entry}" || -L "${entry}" ]]; then
      remaining+=" partition=${entry}"
    fi
  done
  for entry in "${sys}/${base}/${base}"p[0-9]*; do
    if [[ -e "${entry}" ]]; then
      remaining+=" kernel-partition=${entry##*/}"
    fi
  done
  for entry in "${sys}/${base}"/holders/* "${sys}/${base}/${base}"p[0-9]*/holders/*; do
    if [[ -e "${entry}" ]]; then
      remaining+=" holder=${entry##*/}"
    fi
  done
  while IFS= read -r loop; do
    if [[ -n "${loop}" ]]; then remaining+=" loop=${loop}"; fi
  done < <(nbd_attached_loops "${dev}")
  local mount_target
  for mount_target in "${MNT_DIR:-}" "${DISLOCKER_DIR:-}"; do
    if [[ -n "${mount_target}" ]] && harness_is_mounted "${mount_target}" 2>/dev/null; then
      remaining+=" mount=${mount_target}"
    fi
  done
  if [[ -n "${remaining}" ]]; then
    printf '%s\n' "${remaining# }"
    return 1
  fi
  return 0
}

disconnect_live_nbd() {
  local dev="$1" remaining="" size _settle
  require_nbd_environment
  # Mounts are sequential in this harness; release them before disconnecting.
  umount_ntfs_ro "${MNT_DIR:-}" || true
  nbd_detach_loops "${dev}" || true
  if command -v nbd-client >/dev/null 2>&1; then
    sudo nbd-client -d "${dev}" >/dev/null 2>&1 || true
  fi
  sudo qemu-nbd --disconnect "${dev}" >/dev/null 2>&1 || true
  if [[ -b "${dev}" ]]; then
    sudo blockdev --flushbufs "${dev}" >/dev/null 2>&1 || true
    sudo partprobe "${dev}" >/dev/null 2>&1 || true
  fi
  sudo udevadm settle >/dev/null 2>&1 || true
  local settled=0
  for _settle in 1 2 3 4 5 6 7 8 9 10; do
    if nbd_check_clear "${dev}" >/dev/null; then
      settled=1
      break
    fi
    if [[ "${_settle}" == "3" && -b "${dev}" ]]; then
      umount_ntfs_ro "${MNT_DIR:-}" || true
      nbd_detach_loops "${dev}" || true
      size="$(cat "${NBD_SYSFS_ROOT:-/sys/class/block}/${dev##*/}/size" 2>/dev/null || echo 0)"
      if [[ "${size}" != "0" ]]; then
        sudo qemu-nbd --disconnect "${dev}" >/dev/null 2>&1 || true
      fi
      sudo blockdev --rereadpt "${dev}" >/dev/null 2>&1 || true
      sudo udevadm settle --timeout=5 >/dev/null 2>&1 || true
    fi
    sleep 0.2
  done
  if [[ "${settled}" -eq 0 ]]; then
    remaining="$(nbd_check_clear "${dev}" || true)"
    echo "WARN: NBD device ${dev} still has a size or partition nodes after disconnect: ${remaining}" >&2
    return 1
  fi
  return 0
}


connect_live_nbd() {
  local dev="$1" log_live="${2:-0}" err=""
  require_nbd_environment
  if nbd_owned_by_run "${dev}"; then
    if ! disconnect_owned_nbd "${dev}"; then
      echo "WARN: not connecting ${dev} because the previous NBD attachment was not cleared" >&2
      return 1
    fi
  elif ! nbd_check_clear "${dev}" >/dev/null; then
    echo "WARN: not connecting ${dev} because it is in use and was not attached by this run" >&2
    return 1
  fi
  if command -v nbd-client >/dev/null 2>&1; then
    if err="$(sudo nbd-client -N disk0 -r -b 512 127.0.0.1 "${LIVE_NBD_PORT}" "${dev}" 2>&1)"; then
      if live_nbd_dev_readable "${dev}"; then
        record_owned_nbd "${dev}"
        return 0
      fi
      [[ "${log_live}" -eq 1 ]] && log_action "WARN: nbd-client connected ${dev} (ss=$(sudo blockdev --getss "${dev}" 2>/dev/null || echo ?), size=$(sudo blockdev --getsize64 "${dev}" 2>/dev/null || echo ?)) but reads failed; falling back to qemu-nbd --cache=none"
      if ! disconnect_live_nbd "${dev}"; then
        return 1
      fi
    else
      if [[ "${NBD_CLIENT_DIAG_LOGGED:-0}" -eq 0 ]]; then
        NBD_CLIENT_DIAG_LOGGED=1
        local nbd_version nbd_kernel nbd_state
        nbd_version="$(nbd-client -V 2>&1 | head -n 3 | tr '\n' ' ' || true)"
        nbd_kernel="$(sudo dmesg 2>/dev/null | grep -i -E 'nbd|block nbd' | tail -n 8 | tr '\n' ' ' || true)"
        nbd_state=""
        if [[ -r "/sys/class/block/${dev##*/}/size" ]]; then
          nbd_state="size_sectors=$(cat "/sys/class/block/${dev##*/}/size" 2>/dev/null || true)"
        fi
        log_action "nbd-client diagnostic: client=${nbd_version:-unknown}; device=${dev} ${nbd_state:-no sysfs size}; kernel=${nbd_kernel:-no NBD messages available}; falling back to qemu-nbd"
      fi
      [[ "${log_live}" -eq 1 ]] && log_action "WARN: nbd-client direct connect to 127.0.0.1:${LIVE_NBD_PORT}/disk0 failed: ${err}; falling back to qemu-nbd --cache=none"
    fi
  fi
  if err="$(sudo qemu-nbd --read-only --format=raw --cache=none --aio=threads --connect="${dev}" "nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0" 2>&1)"; then
    record_owned_nbd "${dev}"
    return 0
  fi
  [[ "${log_live}" -eq 1 ]] && log_action "WARN: live poll qemu-nbd --read-only --format=raw --cache=none --connect=${dev} nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0 failed: ${err}"
  return 1
}

live_nbd_gpt_offsets() {
  local dev="$1"
  local hdr_bin="${WORK:-/tmp}/live-gpt-hdr.bin"
  local dd_err="" src="dev"
  rm -f -- "${hdr_bin}"
  # Read 64 KiB from offset 0 using 4096-byte blocks so both 512B and 4096B sector
  # block devices work, and we capture MBR + LBA 1 (512B or 4096B) + GPT entries.
  if ! dd_err="$(sudo dd if="${dev}" of="${hdr_bin}" bs=4096 count=16 status=none 2>&1)" || [[ ! -s "${hdr_bin}" ]]; then
    rm -f -- "${hdr_bin}"
    src="qemu-img-dd"
    if [[ -n "${LIVE_NBD_PORT:-}" ]]; then
      qemu-img dd -f raw -O raw bs=4096 count=16 if="nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0" of="${hdr_bin}" >/dev/null 2>&1 || true
    fi
  fi
  if [[ "${LIVE_NBD_HDR_LOGGED:-0}" -eq 0 ]]; then
    LIVE_NBD_HDR_LOGGED=1
    local raw_diag=""
    raw_diag="$(python3 - "${hdr_bin}" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
if not p.exists():
    print("missing (0 bytes)")
    sys.exit(0)
b = p.read_bytes()
def hx(off, n):
    s = b[off:off+n]
    return s.hex() if s else "none"
print(f"len={len(b)} mbr510={hx(510,2)} lba1_512={hx(512,16)}({b[512:520]!r}) lba1_4096={hx(4096,16)}({b[4096:4104]!r})")
PY
    )"
    log_action "Live NBD raw GPT header probe (src=${src}, dev=${dev}, dd_err=${dd_err:-none}): ${raw_diag}" >&2
  fi
  if [[ ! -s "${hdr_bin}" ]]; then
    return 0
  fi
  python3 - "${hdr_bin}" <<'PY'
import struct, sys
from pathlib import Path
data = Path(sys.argv[1]).read_bytes()
# Support both 512-byte (LBA 1 @ 512) and 4096-byte (LBA 1 @ 4096) sectors.
sector_size = None
for ss in (512, 4096):
    if len(data) >= ss + 92 and data[ss:ss + 8] == b"EFI PART":
        sector_size = ss
        break
if sector_size is None:
    sys.exit(0)
hdr = data[sector_size:sector_size + 92]
part_lba = struct.unpack_from("<Q", hdr, 72)[0]
num = struct.unpack_from("<I", hdr, 80)[0]
entsz = struct.unpack_from("<I", hdr, 84)[0]
if entsz < 56 or num == 0:
    sys.exit(0)
table_off = part_lba * sector_size
if table_off >= len(data):
    sys.exit(0)
table = data[table_off:]
max_entries = min(num, len(table) // entsz)
for i in range(max_entries):
    e = table[i * entsz:(i + 1) * entsz]
    if len(e) < 48 or e[:16] == bytes([0]) * 16:
        continue
    start_lba = struct.unpack_from("<Q", e, 32)[0]
    end_lba = struct.unpack_from("<Q", e, 40)[0]
    if end_lba >= start_lba:
        print(start_lba * sector_size, (end_lba - start_lba + 1) * sector_size)
PY
  rm -f -- "${hdr_bin}"
}

live_nbd_offset_parts() {
  require_nbd_environment
  local dev="$1"
  local off_bytes size_bytes loopdev part_nbd idx=0 nbd_idx=2
  local dev_ok=0
  LIVE_LOOP_DEVS=()
  LIVE_OFFSET_NBDS=()
  # This function runs in a process substitution, so persist offset devices for the parent.
  if [[ -n "${WORK:-}" && -d "${WORK}" ]]; then
    : > "${WORK}/live-offset-nbds"
  fi
  if live_nbd_dev_readable "${dev}"; then
    dev_ok=1
  fi
  while IFS=" " read -r off_bytes size_bytes; do
    [[ -n "${off_bytes}" && -n "${size_bytes}" ]] || continue
    if [[ "${dev_ok}" -eq 1 ]]; then
      loopdev="$(sudo losetup -r -b 512 -o "${off_bytes}" --sizelimit "${size_bytes}" -f --show "${dev}" 2>/dev/null || sudo losetup -r -o "${off_bytes}" --sizelimit "${size_bytes}" -f --show "${dev}")" || continue
      LIVE_LOOP_DEVS+=("${loopdev}")
      idx=$((idx + 1))
      printf "%s\n" "${loopdev}"
    elif [[ -n "${LIVE_NBD_PORT:-}" && "${nbd_idx}" -le 7 ]]; then
      part_nbd=""
      while (( nbd_idx <= 7 )); do
        part_nbd="/dev/nbd${nbd_idx}"
        nbd_idx=$((nbd_idx + 1))
        if nbd_check_clear "${part_nbd}" >/dev/null; then
          break
        fi
        part_nbd=""
      done
      [[ -n "${part_nbd}" ]] || continue
      printf '%s\n' "${part_nbd}" >> "${WORK}/live-offset-nbds"
      if sudo qemu-nbd --read-only --format=raw --cache=none --aio=threads --offset="${off_bytes}" --connect="${part_nbd}" "nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0" >/dev/null 2>&1; then
        record_owned_nbd "${part_nbd}"
        LIVE_OFFSET_NBDS+=("${part_nbd}")
        idx=$((idx + 1))
        printf "%s\n" "${part_nbd}"
      fi
    fi
  done < <(live_nbd_gpt_offsets "${dev}" || true)
  if [[ "${dev_ok}" -eq 1 ]]; then
    log_action "Live NBD offset fallback attached ${idx} GPT partition(s) read-only via losetup from ${dev}" >&2
  else
    log_action "Live NBD offset fallback attached ${idx} GPT partition(s) read-only via direct qemu-nbd --offset from nbd://127.0.0.1:${LIVE_NBD_PORT:-?}/disk0" >&2
  fi
}

live_nbd_bounded_efi_probe() {
  local dev="$1"
  local off_bytes size_bytes free written fstype
  local out="${WORK}/live-efi-bounded.img"
  while IFS=" " read -r off_bytes size_bytes; do
    if (( size_bytes <= 0 || size_bytes > LIVE_NBD_BOUNDED_CAP_BYTES )); then
      continue
    fi
    free="$(live_nbd_free_kb)"
    if [[ -z "${free}" ]] || (( free * 1024 < size_bytes + 64 * 1024 * 1024 )); then
      log_action "Live-poll failure: bounded read skipped; free space ${free:-unknown} KiB is below the ${size_bytes}-byte partition plus reserve"
      return 1
    fi
    rm -f -- "${out}"
    local skip_sec=$((off_bytes / 512))
    local count_sec=$((size_bytes / 512))
    if ! sudo dd if="${dev}" of="${out}" bs=512 skip="${skip_sec}" count="${count_sec}" status=none 2>/dev/null; then
      rm -f -- "${out}"
      if [[ -n "${LIVE_NBD_PORT:-}" ]]; then
        qemu-img dd -f raw -O raw bs=512 skip="${skip_sec}" count="${count_sec}" if="nbd://127.0.0.1:${LIVE_NBD_PORT}/disk0" of="${out}" >/dev/null 2>&1 || true
      fi
    fi
    if [[ -s "${out}" ]]; then
      written="$(stat -c %s "${out}" 2>/dev/null || echo 0)"
      if (( written > LIVE_NBD_BOUNDED_CAP_BYTES )); then
        rm -f -- "${out}"
        log_action "Live-poll failure: bounded read exceeded the 512 MiB cap (${written} bytes); removed"
        return 1
      fi
      fstype="$(blkid -o value -s TYPE "${out}" 2>/dev/null || true)"
      if [[ "${fstype}" == "vfat" ]]; then
        log_action "Bounded live read copied ${written} bytes (cap ${LIVE_NBD_BOUNDED_CAP_BYTES}) from byte offset ${off_bytes}"
        rm -f -- "${out}"
        return 0
      fi
      rm -f -- "${out}"
    fi
  done < <(live_nbd_gpt_offsets "${dev}" || true)
  rm -f -- "${out}"
  return 1
}

live_nbd_userspace_cleanup() {
  local dev
  require_nbd_environment
  umount_ntfs_ro "${MNT_DIR:-}" || true
  nbd_detach_loops /dev/nbd1 || true
  for dev in "${LIVE_LOOP_DEVS[@]:-}"; do
    if [[ -n "${dev}" ]]; then sudo losetup -d "${dev}" 2>/dev/null || true; fi
  done
  LIVE_LOOP_DEVS=()
  if [[ -f "${WORK}/live-offset-nbds" ]]; then
    while IFS= read -r dev; do
      if [[ -n "${dev}" ]]; then disconnect_owned_nbd "${dev}" || true; fi
    done < "${WORK}/live-offset-nbds"
    rm -f -- "${WORK}/live-offset-nbds"
  else
    for dev in "${LIVE_OFFSET_NBDS[@]:-}"; do
      if [[ -n "${dev}" ]]; then disconnect_owned_nbd "${dev}" || true; fi
    done
  fi
  LIVE_OFFSET_NBDS=()
  rm -f -- "${WORK}/live-nbd.raw" "${WORK}/live-efi-bounded.img" "${WORK}/live-gpt-hdr.bin"
}

live_nbd_gpt_offsets_from_image() {
  local image="$1"
  local hdr_bin="${WORK:-/tmp}/offline-gpt-hdr.bin"
  rm -f -- "${hdr_bin}"
  if ! qemu-io -r -f qcow2 -c "read -v 0 65536" "${image}" > "${hdr_bin}.txt" 2> "${hdr_bin}.err"; then
    echo "WARN: qemu-io could not read GPT header from ${image}: $(cat "${hdr_bin}.err" 2>/dev/null || true)" >&2
  fi
  rm -f -- "${hdr_bin}.err"
  python3 - "${hdr_bin}.txt" "${hdr_bin}" <<'PY' || true
import sys
from pathlib import Path
src, dst = Path(sys.argv[1]), Path(sys.argv[2])
data = bytearray()
if src.exists():
    for line in src.read_text(errors="replace").splitlines():
        if ":" not in line:
            continue
        for tok in line.split(":", 1)[1].split():
            if len(tok) == 2:
                try:
                    data.append(int(tok, 16))
                except ValueError:
                    pass
dst.write_bytes(bytes(data))
PY
  rm -f -- "${hdr_bin}.txt"
  if [[ ! -s "${hdr_bin}" ]]; then
    return 0
  fi
  python3 - "${hdr_bin}" <<'PY'
import struct, sys
from pathlib import Path
data = Path(sys.argv[1]).read_bytes()
sector_size = None
for ss in (512, 4096):
    if len(data) >= ss + 92 and data[ss:ss + 8] == b"EFI PART":
        sector_size = ss
        break
if sector_size is None:
    sys.exit(0)
hdr = data[sector_size:sector_size + 92]
part_lba = struct.unpack_from("<Q", hdr, 72)[0]
num = struct.unpack_from("<I", hdr, 80)[0]
entsz = struct.unpack_from("<I", hdr, 84)[0]
if entsz < 56 or num == 0:
    sys.exit(0)
table_off = part_lba * sector_size
if table_off >= len(data):
    sys.exit(0)
table = data[table_off:]
for i in range(min(num, len(table) // entsz)):
    e = table[i * entsz:(i + 1) * entsz]
    if len(e) < 48 or e[:16] == bytes([0]) * 16:
        continue
    start_lba = struct.unpack_from("<Q", e, 32)[0]
    end_lba = struct.unpack_from("<Q", e, 40)[0]
    if end_lba >= start_lba:
        print(start_lba * sector_size, (end_lba - start_lba + 1) * sector_size)
PY
  rm -f -- "${hdr_bin}"
}

evidence_on_disk() {
  require_nbd_environment
  local found=1 part log_live=0
  [[ "${DESKTOP_SEEN:-0}" -eq 1 ]] && log_live=1
  sudo modprobe nbd max_part=8 2>/dev/null || true
  if ! ensure_live_nbd_export; then
    return 1
  fi
  local kernel_nbd=1
  if ! connect_live_nbd /dev/nbd1 "${log_live}"; then
    kernel_nbd=0
  fi
  if [[ "${kernel_nbd}" -eq 1 ]]; then
    sudo partprobe /dev/nbd1 2>/dev/null || true
    sudo udevadm settle 2>/dev/null || true
    for _ in 1 2 3 4 5 6; do
      compgen -G "/dev/nbd1p*" >/dev/null 2>&1 && break
      sleep 0.5
    done
  fi
  local use_offsets=0
  local -a live_parts=()
  local -a kernel_parts=()
  local -a raw_offsets=()
  for part in /dev/nbd1p*; do
    [[ -b "${part}" ]] && kernel_parts+=("${part}")
  done
  if [[ "${kernel_nbd}" -eq 0 ]]; then
    [[ "${log_live}" -eq 1 ]] && log_action "Live-poll failure: kernel NBD connect failed; not copying the live disk. Post-shutdown reads remain authoritative."
  else
    mapfile -t live_parts < <(live_nbd_readable_parts "${kernel_parts[@]}")
    if [[ "${#live_parts[@]}" -eq 0 ]]; then
      [[ "${log_live}" -eq 1 ]] && log_action "WARN: live NBD kernel partition reads failed; attaching GPT offsets on /dev/nbd1"
      use_offsets=1
      mapfile -t raw_offsets < <(live_nbd_offset_parts /dev/nbd1 || true)
      mapfile -t live_parts < <(live_nbd_readable_parts "${raw_offsets[@]}")
      if [[ "${#live_parts[@]}" -eq 0 ]]; then
        [[ "${log_live}" -eq 1 ]] && log_action "WARN: live NBD offset partitions were not readable; trying a bounded read"
        live_nbd_userspace_cleanup
        live_nbd_bounded_efi_probe /dev/nbd1 || true
        [[ "${log_live}" -eq 1 ]] && log_action "Live-poll failure: live partition reads failed. Continuing; post-shutdown dislocker reads remain authoritative."
      fi
    fi
  fi
  for part in "${live_parts[@]}"; do
    [[ -b "${part}" ]] || continue
    if mount_ntfs_ro "${part}" "${MNT_DIR}" "${log_live}"; then
      if sudo test -d "${MNT_DIR}/Windows/System32"; then
        # Mirror live kit logs read-only when on desktop so we are never blind if post-stop mount fails.
        if [[ "${DESKTOP_SEEN:-0}" -eq 1 ]]; then
          local rel
          for rel in \
            "Win11MacOS/logs/setupcomplete.log" \
            "Win11MacOS/logs/first-logon.log" \
            "Win11MacOS/logs/first-logon-transcript.log" \
            "Win11MacOS/state/first-logon.done" \
            "Win11MacOS/state/first-logon.failed" \
            "Win11MacOS/state/first-logon.in-progress"; do
            if sudo test -f "${MNT_DIR}/${rel}"; then
              copy_guest_file "${MNT_DIR}/${rel}" "${OUT_DIR}/logs/live-$(basename -- "${rel}")" 2>/dev/null || true
            fi
          done
        fi
        # SetupComplete runs before OOBE finishes. Do not stop there.
        # Stop when first-logon reaches a terminal marker (.done, or .failed without .in-progress).
        if [[ "${LABEL}" == "baseline" ]]; then
          if sudo test -f "${MNT_DIR}/Windows/Temp/baseline-first-logon.marker"; then
            found=0
          fi
        elif sudo test -f "${MNT_DIR}/Win11MacOS/state/first-logon.done"; then
          found=0
        elif sudo test -f "${MNT_DIR}/Win11MacOS/state/first-logon.failed" && ! sudo test -f "${MNT_DIR}/Win11MacOS/state/first-logon.in-progress"; then
          log_action "First-logon terminal failure marker (first-logon.failed) found on disk; stopping VM early"
          found=0
        fi
      fi
      umount_ntfs_ro "${MNT_DIR}" || true
    fi
    [[ ${found} -eq 0 ]] && break
  done
  if [[ "${use_offsets}" -eq 1 ]]; then
    live_nbd_userspace_cleanup
  fi
  disconnect_owned_nbd /dev/nbd1 || true
  return ${found}
}

MNT_DIR="${WORK}/mnt"
DISLOCKER_DIR="${WORK}/dislocker"
mkdir -p -- "${MNT_DIR}" "${DISLOCKER_DIR}"

ACTION_LOG="${OUT_DIR}/logs/driver-actions.log"
printf '%s [vm-install:%s] Free disk at start of VM job: %s KiB available on /\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${LABEL}" "$(df -Pk / | awk 'NR==2 {print $4}')" | tee -a "${ACTION_LOG}"
DISK_ATTEMPTS=0
DISK_MAX_ATTEMPTS=8
DISK_PAGE_SEEN=0
DISK_PAGE_ADVANCED=0
DISK_PAGE_STUCK=0

log_action() {
  printf '%s [vm-install:%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${LABEL}" "$*" | tee -a "${ACTION_LOG}"
}

screen_of() {  # screen_of <png> -> prints "screen cant_install"
  python3 "${SCRIPT_DIR}/detect-setup-screen.py" "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("screen","other"), int(bool(d.get("cant_install"))))'
}

snapshot() {  # snapshot <name> -> writes OUT_DIR/screenshots/<name>.png
  local ppm="${WORK}/$1.ppm"
  if qmp screendump "${ppm}" && [[ -s "${ppm}" ]]; then
    to_png "${ppm}" "${OUT_DIR}/screenshots/$1.png" || log_action "WARN: PNG conversion failed for $1"
  fi
}

# Approach (a): when Setup shows "Select location to install Windows 11", select the
# unallocated Disk 0 and press Next through QMP. Retry-safe: re-screendump after each
# action and only re-send while the page is still showing, capped at DISK_MAX_ATTEMPTS.
drive_disk_page() {
  local png="$1" info screen cant after shot_name
  [[ -s "${png}" ]] || return 0
  info="$(screen_of "${png}")"
  screen="${info%% *}"
  cant="${info##* }"
  if [[ "${screen}" == "setup-error" ]]; then
    log_action "Setup error screen detected in $(basename -- "${png}"); no keys sent"
    return 0
  fi
  if [[ "${DISK_PAGE_SEEN}" -eq 1 && "${DISK_PAGE_ADVANCED}" -eq 0 && "${screen}" != "disk-page" ]]; then
    DISK_PAGE_ADVANCED=1
    log_action "Disk page advanced (screen now: ${screen}) after ${DISK_ATTEMPTS} attempt(s)"
    return 0
  fi
  [[ "${screen}" == "disk-page" ]] || return 0
  DISK_PAGE_SEEN=1
  if [[ "${cant}" == "1" ]]; then
    log_action "Disk page shows that Windows can't be installed on this drive ($(basename -- "${png}"))"
  fi
  if [[ "${DISK_ATTEMPTS}" -ge "${DISK_MAX_ATTEMPTS}" ]]; then
    if [[ "${DISK_PAGE_STUCK}" -eq 0 ]]; then
      DISK_PAGE_STUCK=1
      log_action "Disk page still showing after ${DISK_ATTEMPTS} attempts; no more keys (FAIL unless install evidence appears)"
      snapshot "disk-page-stuck"
    fi
    return 0
  fi
  DISK_ATTEMPTS=$((DISK_ATTEMPTS + 1))
  disk_json="$(python3 "${SCRIPT_DIR}/detect-setup-screen.py" "${png}" 2>/dev/null || true)"
  disk_xy="$(python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1]).get("disk_targets") or {}
except Exception:
    d={}
disk=d.get("disk") or []
nxt=d.get("next") or []
if len(disk)==2 and len(nxt)==2:
    print(int(disk[0]), int(disk[1]), int(nxt[0]), int(nxt[1]))
' "${disk_json}" 2>/dev/null || true)"
  if [[ "${DISK_ATTEMPTS}" -le 5 && -n "${disk_xy}" ]]; then
    IFS=' ' read -r disk_ax disk_ay next_ax next_ay <<< "${disk_xy}"
    log_action "Disk page attempt ${DISK_ATTEMPTS}: mouse-click Disk 0 (${disk_ax},${disk_ay}), then Next (${next_ax},${next_ay})"
    qmp click "${disk_ax}" "${disk_ay}" || log_action "WARN: QMP click Disk 0 failed"
    sleep 1
    qmp click "${next_ax}" "${next_ay}" || log_action "WARN: QMP click Next failed"
  else
  case $(( (DISK_ATTEMPTS - 1) % 3 )) in
    0)
      log_action "Disk page attempt ${DISK_ATTEMPTS}: select Disk 0 (up ret), then Next (alt-n)"
      qmp send-key-seq up ret || log_action "WARN: send-key-seq up ret failed"
      sleep 1
      qmp send-key alt n || log_action "WARN: send-key alt-n failed"
      ;;
    1)
      log_action "Disk page attempt ${DISK_ATTEMPTS}: select Disk 0 (up), then Next (alt-n)"
      qmp send-key up || log_action "WARN: send-key up failed"
      sleep 1
      qmp send-key alt n || log_action "WARN: send-key alt-n failed"
      ;;
    *)
      log_action "Disk page attempt ${DISK_ATTEMPTS}: tab navigation, then ret"
      qmp send-key-seq tab tab tab tab ret || log_action "WARN: send-key-seq tab ret failed"
      ;;
  esac
  fi
  sleep 8
  shot_name="disk-attempt-$(printf '%02d' "${DISK_ATTEMPTS}")"
  snapshot "${shot_name}"
  if [[ ! -s "${OUT_DIR}/screenshots/${shot_name}.png" ]]; then
    log_action "After attempt ${DISK_ATTEMPTS}: verification screendump missing; treating disk page as still showing"
    return 0
  fi
  after="$(screen_of "${OUT_DIR}/screenshots/${shot_name}.png")"
  log_action "After attempt ${DISK_ATTEMPTS}: screen=${after%% *}"
  if [[ "${after%% *}" == "other" || "${after%% *}" == "black-screen" || -z "${after%% *}" ]]; then
    sleep 2
    snapshot "${shot_name}"
    if [[ -s "${OUT_DIR}/screenshots/${shot_name}.png" ]]; then
      after="$(screen_of "${OUT_DIR}/screenshots/${shot_name}.png")"
    else
      after="disk-page 0"
    fi
    log_action "Recheck after disk attempt ${DISK_ATTEMPTS}: screen=${after%% *}"
  fi
  if [[ "${after%% *}" == "black-screen" || -z "${after%% *}" ]]; then
    log_action "Disk page transition not confirmed after attempt ${DISK_ATTEMPTS}"
  elif [[ "${after%% *}" != "disk-page" && "${after%% *}" != "setup-error" ]]; then
    DISK_PAGE_ADVANCED=1
    log_action "Disk page no longer showing after attempt ${DISK_ATTEMPTS}"
  elif [[ "${after%% *}" == "setup-error" ]]; then
    log_action "Setup error screen after disk-page attempt ${DISK_ATTEMPTS}; not treating this as an advance"
  fi
}


OOBE_PRIVACY_ATTEMPTS=0
OOBE_MAX_ATTEMPTS=12
LAST_OOBE_PAGE=""
OOBE_STUCK_PAGE=""

# Drive OOBE pages the kit intentionally leaves interactive (especially "Choose privacy
# settings for your device"): turn every visible privacy toggle off (No), then click
# Next/Accept using OCR-located coordinates over usb-tablet. Applied to both kit and baseline.
drive_oobe_page() {
  local png="$1" json screen shot_name
  [[ -s "${png}" ]] || return 0
  json="$(python3 "${SCRIPT_DIR}/detect-setup-screen.py" "${png}")"
  screen="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("screen","other"))' "${json}")"
  case "${screen}" in
    oobe-privacy)
      LAST_OOBE_PAGE="oobe-privacy"
      if (( OOBE_PRIVACY_ATTEMPTS >= OOBE_MAX_ATTEMPTS )); then
        log_action "OOBE privacy page still showing after ${OOBE_PRIVACY_ATTEMPTS} attempts; no more clicks"
        return 0
      fi
      OOBE_PRIVACY_ATTEMPTS=$((OOBE_PRIVACY_ATTEMPTS + 1))
      log_action "OOBE privacy attempt ${OOBE_PRIVACY_ATTEMPTS}: turning visible Yes toggles off and clicking Next/Accept"
      while IFS=$'\t' read -r kind ax ay label; do
        [[ -n "${kind}" ]] || continue
        if [[ "${kind}" == "toggle" ]]; then
          qmp click "${ax}" "${ay}" || log_action "WARN: QMP click toggle (${ax},${ay}) failed"
          sleep 0.5
        elif [[ "${kind}" == "action" ]]; then
          sleep 0.5
          qmp click "${ax}" "${ay}" || log_action "WARN: QMP click ${label} (${ax},${ay}) failed"
        fi
      done < <(python3 -c '
import json, sys
d = json.loads(sys.argv[1]).get("oobe_targets") or {}
for t in d.get("toggles") or []:
    print(f"toggle\t{int(t[0])}\t{int(t[1])}\tyes")
a = d.get("action")
if a:
    print(f"action\t{int(a[0])}\t{int(a[1])}\t{d.get("action_label") or "primary"}")
' "${json}")
      sleep 5
      shot_name="oobe-privacy-attempt-$(printf '%02d' "${OOBE_PRIVACY_ATTEMPTS}")"
      snapshot "${shot_name}"
      ;;
    oobe-region|oobe-keyboard|oobe-eula)
      LAST_OOBE_PAGE="${screen}"
      log_action "OOBE page ${screen} detected; pressing ret"
      qmp send-key ret || log_action "WARN: QMP send-key ret on ${screen} failed"
      sleep 4
      ;;
    oobe-network|oobe-account)
      LAST_OOBE_PAGE="${screen}"
      log_action "OOBE page ${screen} detected"
      ;;
  esac
}

reset_count() {
  if [[ -f "${QMP_EVENTS}" ]]; then
    grep -c '^RESET$' "${QMP_EVENTS}" || true
  else
    echo 0
  fi
}

maybe_eject_install_cd() {
  local resets
  [[ "${INSTALL_CD_EJECTED}" -eq 0 ]] || return 0
  [[ "${SETUP_STARTED}" -eq 1 ]] || return 0
  resets="$(reset_count)"
  resets="${resets:-0}"
  if (( resets < 1 )); then
    return 0
  fi
  # First guest reset after Setup started is the end of the WinPE pass.
  # Eject only the install CD. The baseline answer-file CD stays attached so
  # OOBE can still read autounattend.xml if it has not cached it yet.
  if qmp eject installcd; then
    INSTALL_CD_EJECTED=1
    log_action "Ejected install CD after first reset (RESET count ${resets}); answer-file CD left attached"
  else
    log_action "WARN: QMP eject of install CD failed after first reset"
  fi
}

check_reboot_into_media() {
  local png="$1" info screen ocr first_pass=0 resets
  [[ -s "${png}" ]] || return 0
  info="$(python3 "${SCRIPT_DIR}/detect-setup-screen.py" "${png}")"
  screen="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("screen","other"))' <<<"${info}")"
  ocr="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("ocr",""))' <<<"${info}")"
  if [[ "${screen}" == "no-bootable-device" ]]; then
    NO_BOOTABLE_DEVICE=1
    cp -f -- "${png}" "${OUT_DIR}/screenshots/no-bootable-device.png" || true
    log_action "FAIL: no-bootable-device: firmware reported 'No bootable option or device was found' on $(basename -- "${png}"); stopping VM immediately"
    return 0
  fi
  if [[ "${BOOT_OK:-0}" -eq 0 ]]; then
    if python3 - "${screen}" "${ocr}" "${SCRIPT_DIR}" <<'PY'
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
det = SourceFileLoader("detect_setup_screen", str(Path(sys.argv[3]) / "detect-setup-screen.py")).load_module()
sys.exit(0 if det.windows_stage_detected(sys.argv[1], sys.argv[2]) else 1)
PY
    then
      BOOT_OK=1
      log_action "Windows Setup or a later Windows stage detected on $(basename -- "${png}") (screen=${screen})"
    fi
  fi
  if python3 - "${ocr}" "${SCRIPT_DIR}" <<'PY'
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
boot = SourceFileLoader("boot_order", str(Path(sys.argv[-1]) / "boot-order.py")).load_module()
text = sys.argv[1]
sys.exit(0 if (boot.setup_start_page(text) or boot.installing_phase(text) or boot.upgrade_media_dialog(text)) else 1)
PY
  then
    SETUP_STARTED=1
  fi
  resets="$(reset_count)"
  resets="${resets:-0}"
  if [[ "${SETUP_STARTED}" -eq 1 ]] && (( resets >= 1 )); then
    first_pass=1
  fi
  # If the RESET event was missed, a firmware CD boot after Setup started still
  # means the first pass ended and the VM returned to the installation media.
  if [[ "${SETUP_STARTED}" -eq 1 ]] && python3 - "${ocr}" "${SCRIPT_DIR}" <<'PY'
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
boot = SourceFileLoader("boot_order", str(Path(sys.argv[2]) / "boot-order.py")).load_module()
sys.exit(0 if boot.firmware_cd_boot(sys.argv[1]) else 1)
PY
  then
    first_pass=1
  fi
  # Screen fallback when the reset event was missed: firmware loading the CD
  # again after Setup has started, or the upgrade-media dialog.
  if python3 - "${ocr}" "${first_pass}" "${screen}" "${SCRIPT_DIR}" <<'PY'
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
boot = SourceFileLoader("boot_order", str(Path(sys.argv[-1]) / "boot-order.py")).load_module()
text, first_pass, screen = sys.argv[1], sys.argv[2] == "1", sys.argv[3]
if screen == "reboot-into-media" or boot.reboot_into_media(text, first_pass_done=first_pass):
    sys.exit(0)
sys.exit(1)
PY
  then
    REBOOT_INTO_MEDIA=1
    cp -f -- "${png}" "${OUT_DIR}/screenshots/reboot-into-media.png" || true
    log_action "reboot-into-media: Setup returned to installation media (screen=${screen}, shot=$(basename -- "${png}"))"
  fi
}

BOOT_OK=0
NO_BOOTABLE_DEVICE=0
SHOT=0
SHOTS_SAVED=0
TIMED_OUT=0
EVIDENCE_SEEN=0
REBOOT_INTO_MEDIA=0
GUEST_CRASH=""
SETUP_STARTED=0
INSTALL_CD_EJECTED=0
DESKTOP_SEEN=0
BLACK_SCREEN_COUNT=0
LAST_KEEP_AWAKE=0
DEADLINE=$((T0 + TIMEOUT_SEC))
NEXT_SHOT=$((T0 + 20))
NEXT_EVIDENCE=$((T0 + 300))
LAST_KEY=0


sample_host_resources() {
  local now cpu io alloc
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cpu="$(ps -p "${QEMU_PID}" -o pcpu= 2>/dev/null | tr -d ' ' || true)"
  io="$(awk '/^(read_bytes|write_bytes):/ {sub(/:$/, "", $1); printf "%s=%s ", $1, $2}' "/proc/${QEMU_PID}/io" 2>/dev/null || true)"
  alloc="$(qemu-img info -f qcow2 --output=json "${DISK_QCOW2}" 2>/dev/null | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    print(d.get("actual-size", ""))
except Exception:
    print("")
' || true)"
  printf '%s cpu_pct=%s %sqcow2_actual_size=%s\n' "${now}" "${cpu:-unknown}" "${io}" "${alloc:-unknown}" >> "${OUT_DIR}/host-samples.log"
}

NEXT_HOST_SAMPLE=0
while kill -0 "${QEMU_PID}" 2>/dev/null; do
  NOW="$(date +%s)"
  if (( NOW >= DEADLINE )); then
    echo "[vm-install:${LABEL}] Timeout reached (${TIMEOUT_SEC}s, resets=$(reset_count)); stopping VM"
    log_action "Timeout reached (${TIMEOUT_SEC}s, resets=$(reset_count), desktop_seen=${DESKTOP_SEEN}, black_screens=${BLACK_SCREEN_COUNT})"
    TIMED_OUT=1
    break
  fi

  # Baseline: the stock Microsoft ISO asks "Press any key to boot from CD or DVD".
  # Press keys through QMP during the first BOOT_KEY_WINDOW_SEC seconds. The media is not modified.
  if [[ "${LABEL}" == "baseline" || "${ENGINE}" == "stock" ]] && (( NOW - T0 <= BOOT_KEY_WINDOW_SEC )) && (( NOW - LAST_KEY >= 2 )); then
    if (( (NOW / 2) % 2 == 0 )); then qmp send-key ret; else qmp send-key spc; fi || echo "[vm-install:${LABEL}] WARN: QMP send-key failed"
    LAST_KEY=${NOW}
  fi

  FREE_KB="$(df -Pk / | awk 'NR==2 {print $4}')"
  if [[ -n "${FREE_KB}" ]] && (( FREE_KB < 3 * 1024 * 1024 )); then
    if [[ "${LIVE_POLL_STOPPED:-0}" -eq 0 ]]; then
      LIVE_POLL_STOPPED=1
      log_action "Stopping live polling: free disk space is ${FREE_KB} KiB, below the 3 GiB guard. Post-shutdown reads remain authoritative."
    fi
  fi

  if (( NOW >= NEXT_HOST_SAMPLE )); then
    sample_host_resources
    NEXT_HOST_SAMPLE=$((NOW + 30))
  fi

  if [[ "${LIVE_POLL_STOPPED:-0}" -eq 0 ]] && (( NOW >= NEXT_SHOT )); then
    SHOT=$((SHOT + 1))
    PPM="${WORK}/shot_$(printf '%03d' "${SHOT}").ppm"
    SHOT_PNG="${OUT_DIR}/screenshots/shot_$(printf '%03d' "${SHOT}").png"
    if qmp screendump "${PPM}" && [[ -s "${PPM}" ]]; then
      if to_png "${PPM}" "${SHOT_PNG}" && [[ -s "${SHOT_PNG}" ]]; then
        SHOTS_SAVED=$((SHOTS_SAVED + 1))
      else
        echo "[vm-install:${LABEL}] WARN: PNG conversion failed for shot ${SHOT}"
      fi
    else
      echo "[vm-install:${LABEL}] WARN: QMP screendump failed for shot ${SHOT}"
    fi
    if [[ "${DESKTOP_SEEN}" -eq 1 ]]; then NEXT_SHOT=$((NOW + 60)); else NEXT_SHOT=$((NOW + 20)); fi
    SHOT_FILE="${OUT_DIR}/screenshots/shot_$(printf '%03d' "${SHOT}").png"
    check_reboot_into_media "${SHOT_FILE}"
    if [[ "${NO_BOOTABLE_DEVICE}" -eq 1 ]]; then
      break
    fi
    if [[ "${REBOOT_INTO_MEDIA}" -eq 0 ]]; then
      SHOT_INFO="$(screen_of "${SHOT_FILE}")"
      SHOT_SCREEN="${SHOT_INFO%% *}"
      if [[ "${SHOT_SCREEN}" == "desktop" ]]; then
        if [[ "${DESKTOP_SEEN}" -eq 0 ]]; then
          DESKTOP_SEEN=1
          LAST_OOBE_PAGE=""
          LAST_KEEP_AWAKE=${NOW}
          log_action "Desktop detected on $(basename -- "${SHOT_FILE}"); cleared stale OOBE state"
        else
          LAST_OOBE_PAGE=""
        fi
      elif [[ "${SHOT_SCREEN}" == "guest-crash" ]]; then
        STOP_CODE="$(python3 "${SCRIPT_DIR}/detect-setup-screen.py" "${SHOT_FILE}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("stop_code") or "UNKNOWN")')"
        GUEST_CRASH="${STOP_CODE}"
        cp -f -- "${SHOT_FILE}" "${OUT_DIR}/screenshots/guest-crash.png" || true
        log_action "guest-crash detected on $(basename -- "${SHOT_FILE}"): stop_code=${GUEST_CRASH}; stopping VM immediately"
        break
      elif [[ "${SHOT_SCREEN}" == "black-screen" && "${SETUP_STARTED}" -eq 1 && "${INSTALL_CD_EJECTED}" -eq 1 ]]; then
        BLACK_SCREEN_COUNT=$((BLACK_SCREEN_COUNT + 1))
        log_action "Black screen detected on $(basename -- "${SHOT_FILE}") (count=${BLACK_SCREEN_COUNT}); sending display wake input"
        wake_display
        LAST_KEEP_AWAKE=${NOW}
      fi
      drive_disk_page "${SHOT_FILE}"
      drive_oobe_page "${SHOT_FILE}"
    fi
    if [[ "${REBOOT_INTO_MEDIA}" -eq 1 ]]; then
      break
    fi
  fi

  maybe_eject_install_cd

  if [[ "${DESKTOP_SEEN}" -eq 1 ]] && (( NOW - LAST_KEEP_AWAKE >= 120 )); then
    wake_display
    LAST_KEEP_AWAKE=${NOW}
  fi

  if [[ "${CI_COMPLETION}" -eq 0 && "${LIVE_POLL_STOPPED:-0}" -eq 0 ]] && (( NOW >= NEXT_EVIDENCE )); then
    if evidence_on_disk; then
      echo "[vm-install:${LABEL}] First-logon evidence found on disk; stopping VM"
      BOOT_OK=1
      EVIDENCE_SEEN=1
      break
    fi
    NEXT_EVIDENCE=$((NOW + 60))
  fi
  sleep 1
done

if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
  sample_host_resources
fi

# Final screendump before stopping (wake display first if needed).
if [[ "${NO_BOOTABLE_DEVICE}" -eq 1 ]]; then
  # The firmware never started Windows; stop immediately instead of waiting for ACPI.
  if kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    for (( stop_try=0; stop_try<10; stop_try++ )); do
      kill -0 "${QEMU_PID}" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "${QEMU_PID}" 2>/dev/null; then
      kill -KILL "${QEMU_PID}" 2>/dev/null || true
    fi
  fi
elif kill -0 "${QEMU_PID}" 2>/dev/null; then
  if [[ "${DESKTOP_SEEN}" -eq 1 || "${BLACK_SCREEN_COUNT}" -gt 0 ]]; then
    wake_display
    sleep 2
  fi
  FINAL_PPM="${WORK}/shot_final.ppm"
  if qmp screendump "${FINAL_PPM}" && [[ -s "${FINAL_PPM}" ]]; then
    to_png "${FINAL_PPM}" "${OUT_DIR}/screenshots/shot_final.png" || echo "[vm-install:${LABEL}] WARN: PNG conversion failed for final shot"
  fi
  if [[ "${TIMED_OUT}" -eq 1 && -s "${OUT_DIR}/screenshots/shot_final.png" ]]; then
    FINAL_INFO="$(screen_of "${OUT_DIR}/screenshots/shot_final.png")"
    FINAL_SCREEN="${FINAL_INFO%% *}"
    if [[ "${FINAL_SCREEN}" == "desktop" ]]; then
      DESKTOP_SEEN=1
      LAST_OOBE_PAGE=""
      OOBE_STUCK_PAGE=""
    elif [[ "${FINAL_SCREEN}" == oobe-* ]]; then
      OOBE_STUCK_PAGE="${FINAL_SCREEN}"
    elif [[ "${DESKTOP_SEEN}" -eq 0 && -n "${LAST_OOBE_PAGE}" ]]; then
      OOBE_STUCK_PAGE="${LAST_OOBE_PAGE}"
    fi
  fi
  # Request graceful ACPI shutdown first so Windows flushes NTFS cleanly before disk inspection.
  # Wake the display first and retry once at 10s in case the first power-button pulse only woke the desktop.
  ACPI_T0="$(date +%s)"
  wake_display
  qmp system_powerdown >/dev/null 2>&1 || true
  ACPI_RETRIED=0
  for acpi_sec in $(seq 1 90); do
    kill -0 "${QEMU_PID}" 2>/dev/null || break
    if [[ ${acpi_sec} -eq 10 && ${ACPI_RETRIED} -eq 0 ]]; then
      ACPI_RETRIED=1
      qmp system_powerdown >/dev/null 2>&1 || true
    fi
    sleep 1
  done
  ACPI_ELAPSED=$(( $(date +%s) - ACPI_T0 ))
  SHUTDOWN_EVENTS=0
  if [[ -f "${QMP_EVENTS}" ]]; then
    SHUTDOWN_EVENTS="$(grep -c '^SHUTDOWN$' "${QMP_EVENTS}" || true)"
  fi
  if kill -0 "${QEMU_PID}" 2>/dev/null; then
    log_action "ACPI system_powerdown: guest did not exit within 90s (SHUTDOWN events=${SHUTDOWN_EVENTS}); falling back to QMP quit"
    qmp quit || kill "${QEMU_PID}" 2>/dev/null
  else
    log_action "ACPI system_powerdown: guest shut down cleanly in ${ACPI_ELAPSED}s (SHUTDOWN events=${SHUTDOWN_EVENTS})"
  fi
fi

if [[ "${LABEL}" == "baseline" && "${TIMED_OUT}" -eq 0 && -f "${QMP_EVENTS}" ]] && grep -q '^SHUTDOWN$' "${QMP_EVENTS}"; then
  GUEST_SHUTDOWN=1
  log_action "Baseline guest shut itself down after the test-only answer file scheduled shutdown; reading the baseline first-logon marker offline"
elif [[ "${LABEL}" == "baseline" && "${TIMED_OUT}" -eq 1 ]]; then
  log_action "Baseline did not shut itself down before the timeout; offline marker read follows the harness ACPI shutdown"
fi
if [[ "${CI_COMPLETION}" -eq 1 && "${TIMED_OUT}" -eq 0 && "${NO_BOOTABLE_DEVICE}" -eq 0 && -z "${GUEST_CRASH}" && "${REBOOT_INTO_MEDIA}" -eq 0 ]]; then
  sleep 1
  if [[ -f "${QMP_EVENTS}" ]] && grep -q '^SHUTDOWN$' "${QMP_EVENTS}"; then
    GUEST_SHUTDOWN=1
    log_action "Guest shut itself down; reading first-logon markers offline for the CI verdict"
  else
    log_action "WARN: QEMU exited without a recorded guest shutdown; checking markers offline"
  fi
fi

QEMU_EXIT=0
wait "${QEMU_PID}" || QEMU_EXIT=$?
QEMU_PID=""
# 0 = clean exit/quit. 143 = SIGTERM. Anything else is a QEMU error.
if [[ ${QEMU_EXIT} -eq 143 ]]; then QEMU_EXIT=0; fi

T1="$(date +%s)"
DURATION=$((T1 - T0))

SETUPCOMPLETE_OK=0
FIRSTLOGON_OK=0
SETUPERR_LINES=0
SETUP_OK=0
DRIVER_EVIDENCE=0

require_nbd_environment
sudo modprobe nbd max_part=8
# Live polling can leave this run's kernel NBD clients behind. Disconnect only devices
# this run attached (recorded in owned-nbds and live-offset-nbds). Never disconnect
# a device this run did not attach.
if [[ -n "${WORK:-}" && -f "${WORK}/live-offset-nbds" ]]; then
  while IFS= read -r stale_nbd; do
    if [[ "${stale_nbd}" =~ ^/dev/nbd[0-9]+$ ]]; then disconnect_owned_nbd "${stale_nbd}" || true; fi
  done < "${WORK}/live-offset-nbds"
fi
if [[ -n "${WORK:-}" && -f "${WORK}/owned-nbds" ]]; then
  while IFS= read -r stale_nbd; do
    if [[ "${stale_nbd}" =~ ^/dev/nbd[0-9]+$ ]]; then disconnect_owned_nbd "${stale_nbd}" || true; fi
  done < "${WORK}/owned-nbds"
fi
NBD_DEV="/dev/nbd0"
OFFLINE_NBD_ERR=""
OFFLINE_ATTACHED=0
if nbd_owned_by_run "${NBD_DEV}" && ! disconnect_owned_nbd "${NBD_DEV}"; then
  OFFLINE_NBD_ERR="previous attachment by this run was not cleared"
  log_action "WARN: offline qemu-nbd attach skipped on ${NBD_DEV}; ${OFFLINE_NBD_ERR}"
elif ! OFFLINE_NBD_ERR="$(nbd_check_clear "${NBD_DEV}")"; then
  log_action "WARN: offline qemu-nbd attach skipped on ${NBD_DEV}; device not cleared: ${OFFLINE_NBD_ERR}"
else
  if ! OFFLINE_NBD_ERR="$(sudo qemu-nbd --read-only --connect="${NBD_DEV}" "${DISK_QCOW2}" 2>&1)"; then
    log_action "WARN: offline qemu-nbd connect failed on ${NBD_DEV}: ${OFFLINE_NBD_ERR}"
  else
    record_owned_nbd "${NBD_DEV}"
    OFFLINE_ATTACHED=1
  fi
fi
if [[ "${OFFLINE_ATTACHED}" -eq 0 ]]; then
  # Primary device is busy or failed. Use another free device this run can attach.
  # Never inspect a device this run did not attach.
  alt_idx=2
  while (( alt_idx <= 15 )); do
    alt="/dev/nbd${alt_idx}"
    alt_idx=$((alt_idx + 1))
    if ! nbd_check_clear "${alt}" >/dev/null; then
      continue
    fi
    if ! OFFLINE_NBD_ERR="$(sudo qemu-nbd --read-only --connect="${alt}" "${DISK_QCOW2}" 2>&1)"; then
      log_action "WARN: offline qemu-nbd connect failed on ${alt}: ${OFFLINE_NBD_ERR}"
      continue
    fi
    record_owned_nbd "${alt}"
    NBD_DEV="${alt}"
    OFFLINE_ATTACHED=1
    log_action "Offline qemu-nbd attached this run's image on ${NBD_DEV} because /dev/nbd0 was unavailable"
    break
  done
  if [[ "${OFFLINE_ATTACHED}" -eq 0 ]]; then
    log_action "WARN: no free NBD device for the offline kernel read; using GPT offset fallback only"
    NBD_DEV=""
  fi
fi
if [[ "${OFFLINE_ATTACHED}" -eq 1 && -n "${NBD_DEV}" ]] && nbd_owned_by_run "${NBD_DEV}"; then
  sleep 2
  sudo partprobe "${NBD_DEV}" 2>/dev/null || true
  sudo udevadm settle 2>/dev/null || true
  sleep 1
  log_partition_table "${NBD_DEV}"
fi

copy_if() {  # copy_if <src> <dest-name>
  if sudo test -f "$1"; then
    copy_guest_file "$1" "${OUT_DIR}/logs/$2" || return 1
    return 0
  fi
  return 1
}

# Collect persisted Setup logs even when Windows/System32 is incomplete.
# WinPE X: is a RAM disk; only logs persisted to the guest disk survive shutdown.
collect_offline_setup_logs() {
  local part="$1" rel dest status
  while IFS='|' read -r rel dest; do
    if [[ ! -s "${OUT_DIR}/logs/${dest}" ]]; then
      copy_if "${MNT_DIR}/${rel}" "${dest}" || true
    fi
  done <<'LIST'
$WINDOWS.~BT/Sources/Panther/setupact.log|winpe-setupact.log
$WINDOWS.~BT/Sources/Panther/setuperr.log|winpe-setuperr.log
$WINDOWS.~BT/NewOS/Windows/Panther/setupact.log|newos-panther-setupact.log
$WINDOWS.~BT/NewOS/Windows/Panther/setuperr.log|newos-panther-setuperr.log
$WINDOWS.~BT/Panther/setupact.log|bt-panther-setupact.log
$WINDOWS.~BT/Panther/setuperr.log|bt-panther-setuperr.log
Windows/Panther/setupact.log|windows-panther-setupact.log
Windows/Panther/setuperr.log|windows-panther-setuperr.log
LIST
  status=""
  for dest in winpe-setupact.log winpe-setuperr.log windows-panther-setupact.log windows-panther-setuperr.log; do
    if [[ -s "${OUT_DIR}/logs/${dest}" ]]; then status+=" ${dest}=present"; else status+=" ${dest}=missing"; fi
  done
  log_action "Offline Setup logs after reading ${part}:${status}"
}

image_gpt="$(live_nbd_gpt_offsets_from_image "${DISK_QCOW2}" || true)"
if [[ -z "${image_gpt}" ]]; then
  log_action "Offline image has no GPT partitions; ignoring any stale NBD partition nodes left from a previous disk"
fi
for part in "${NBD_DEV}p"*; do
  # Only read partitions on a device this run attached.
  if [[ -z "${NBD_DEV}" || "${OFFLINE_ATTACHED:-0}" -ne 1 ]] || ! nbd_owned_by_run "${NBD_DEV}"; then
    break
  fi
  [[ -b "${part}" ]] || continue
  part_start="$(cat "/sys/class/block/${part##*/}/start" 2>/dev/null || true)"
  part_size="$(cat "/sys/class/block/${part##*/}/size" 2>/dev/null || true)"
  part_current=0
  if [[ "${part_start}" =~ ^[0-9]+$ && "${part_size}" =~ ^[0-9]+$ ]]; then
    while IFS=' ' read -r expected_start expected_size; do
      if [[ -n "${expected_start}" && $((10#${part_start} * 512)) -eq "${expected_start}" && $((10#${part_size} * 512)) -eq "${expected_size}" ]]; then
        part_current=1
      fi
    done <<< "${image_gpt}"
  fi
  if [[ "${part_current}" -eq 0 ]]; then
    log_action "Ignoring stale partition node ${part}"
    continue
  fi
  if mount_ntfs_ro "${part}" "${MNT_DIR}" 1; then
    # WinPE / Setup staging logs (present while Setup is running or if left behind).
    collect_offline_setup_logs "${part}"
    if sudo test -d "${MNT_DIR}/Windows/System32"; then
      log_action "Identified Windows OS partition on ${part} (Windows/System32 present)"
      SETUP_OK=1
      for rel in \
        "Win11MacOS/logs/setupcomplete.log" \
        "Win11MacOS/logs/first-logon.log" \
        "Win11MacOS/logs/trust-report.txt" \
        "Win11MacOS/logs/cursor-verification.json" \
        "Windows/Panther/setupact.log" \
        "Windows/Panther/setuperr.log"; do
        copy_if "${MNT_DIR}/${rel}" "$(basename -- "${rel}")" || true
      done
      # Extra read-only diagnostics. Prefix names so UnattendGC/setupact.log
      # cannot overwrite Windows/Panther/setupact.log.
      copy_tree() {  # copy_tree <src-dir> <dest-prefix>
        local src="$1" prefix="$2" f base
        sudo test -d "$src" || return 0
        while IFS= read -r -d '' f; do
          base="$(basename -- "$f")"
          copy_guest_file "$f" "${OUT_DIR}/logs/${prefix}${base}" || true
        done < <(sudo find "$src" -type f -print0 2>/dev/null)
      }
      copy_tree "${MNT_DIR}/Windows/Panther/UnattendGC" "unattendgc-"
      copy_tree "${MNT_DIR}/Windows/Setup/Scripts" "setup-scripts-"
      copy_tree "${MNT_DIR}/Win11MacOS/logs" "kit-logs-"
      # The limited Agent Control server writes its startup log to the user's profile.
      if sudo test -d "$MNT_DIR/Users" && ! sudo test -L "$MNT_DIR/Users"; then
        agent_log_index=0
        while IFS= read -r -d '' agent_user_dir; do
          agent_log="$agent_user_dir/AppData/Local/WinMacOS-Agent/audit/agent-server.log"
          if sudo test -f "$agent_log"; then
            agent_log_index=$((agent_log_index + 1))
            copy_if "$agent_log" "agent-server-$agent_log_index.log" || true
          fi
        done < <(sudo find "$MNT_DIR/Users" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
      fi
      copy_tree "${MNT_DIR}/Win11MacOS/state" "kit-state-"
      copy_if "${MNT_DIR}/Windows/Temp/baseline-first-logon.marker" "baseline-first-logon.marker" || true
      copy_if "${MNT_DIR}/Win11MacOS/state/first-logon.done" "first-logon.done" || true
      if [[ "${CI_COMPLETION}" -eq 1 ]]; then
        copy_if "${MNT_DIR}/Win11MacOS/state/first-logon.failed" "first-logon.failed" || true
        copy_if "${MNT_DIR}/WinMacOS-CI-Completion/completion.log" "ci-completion.log" || true
      fi
      copy_if "${MNT_DIR}/Win11MacOS/logs/first-logon-transcript.log" "first-logon-transcript.log" || true

      [[ -f "${OUT_DIR}/logs/setupcomplete.log" ]] && SETUPCOMPLETE_OK=1
      if [[ "${LABEL}" == "baseline" ]]; then
        [[ -f "${OUT_DIR}/logs/baseline-first-logon.marker" ]] && FIRSTLOGON_OK=1
      elif [[ -f "${OUT_DIR}/logs/first-logon.done" || -f "${OUT_DIR}/logs/kit-state-first-logon.done" ]]; then
        FIRSTLOGON_OK=1
      fi
      if [[ -n "${EXPECT_DRIVER}" ]]; then
        for f in "${OUT_DIR}/logs/setupact.log" "${OUT_DIR}/logs/winpe-setupact.log"; do
          if [[ -f "${f}" ]] && grep -qiF "${EXPECT_DRIVER}" "${f}"; then
            DRIVER_EVIDENCE=1
          fi
        done
      fi
    fi
    umount_ntfs_ro "${MNT_DIR}" || true
  fi
done

disconnect_owned_nbd "${NBD_DEV}" || true
NBD_DEV=""

# If kernel partition nodes returned I/O errors, read each GPT partition through a
# separate read-only qemu-nbd offset mapping of the qcow2 file.
if [[ "${SETUP_OK}" -eq 0 && "${FIRSTLOGON_OK}" -eq 0 ]]; then
  log_action "Offline kernel partition reads did not find the Windows partition; trying read-only qemu-nbd offset mappings"
  if command -v dmesg >/dev/null 2>&1; then
    offline_kernel="$(sudo dmesg 2>/dev/null | grep -i nbd | tail -n 20 || true)"
    log_action "Offline kernel NBD diagnostics: ${offline_kernel:-none available}"
  fi
  offline_check="$(qemu-img check -f qcow2 "${DISK_QCOW2}" 2>&1 || true)"
  log_action "Offline qcow2 check: ${offline_check}"
  offline_idx=2
  while IFS=" " read -r off_bytes size_bytes; do
    [[ -n "${off_bytes}" && -n "${size_bytes}" ]] || continue
    (( offline_idx <= 15 )) || break
    part_nbd=""
    while (( offline_idx <= 15 )); do
      part_nbd="/dev/nbd${offline_idx}"
      offline_idx=$((offline_idx + 1))
      if nbd_check_clear "${part_nbd}" >/dev/null; then
        break
      fi
      part_nbd=""
    done
    if [[ -z "${part_nbd}" ]]; then
      log_action "WARN: no cleared NBD device available for offline offset mapping"
      break
    fi
    if ! sudo qemu-nbd --read-only --format=qcow2 --offset="${off_bytes}" --connect="${part_nbd}" "${DISK_QCOW2}" >/dev/null 2>&1; then
      log_action "WARN: offline offset attach failed for ${part_nbd} at byte ${off_bytes}"
      disconnect_owned_nbd "${part_nbd}" || true
      continue
    fi
    record_owned_nbd "${part_nbd}"
    # Identify the partition independently of kernel NBD to distinguish disk data from NBD read errors.
    offline_sig="$(python3 - "${DISK_QCOW2}" "${off_bytes}" "${WORK}" <<'PY'
import subprocess, sys
from pathlib import Path
image, off, work = sys.argv[1], int(sys.argv[2]), Path(sys.argv[3])
out = work / "offline-partition-head.bin"
try:
    r = subprocess.run(["qemu-io", "-r", "-f", "qcow2", "-c", "read -v " + str(off) + " 512", image],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    data = bytearray()
    for line in r.stdout.decode(errors="replace").splitlines():
        if ":" not in line:
            continue
        for tok in line.split(":", 1)[1].split():
            if len(tok) == 2:
                try:
                    data.append(int(tok, 16))
                except ValueError:
                    pass
    data = bytes(data[:512])
    oem = data[3:11]
    kind = {b"-FVE-FS-": "BitLocker", b"NTFS    ": "NTFS", b"MSDOS5.0": "FAT",
            b"MSWIN4.1": "FAT"}.get(oem, "empty" if data and not any(data) else "unknown")
    if r.returncode or len(data) != 512:
        print("userspace read failed: " + r.stderr.decode(errors="replace").strip())
    else:
        print("userspace signature=" + kind + " oem=" + repr(oem))
except subprocess.TimeoutExpired:
    print("userspace read timed out")
finally:
    out.unlink(missing_ok=True)
PY
)"
    if offline_kernel_read="$(sudo dd if="${part_nbd}" of=/dev/null bs=512 count=1 2>&1)"; then
      offline_kernel_read="kernel read ok"
    fi
    log_action "Offline offset partition ${part_nbd}: byte ${off_bytes}, partition size ${size_bytes}; ${offline_sig}; ${offline_kernel_read}"
    if mount_ntfs_ro "${part_nbd}" "${MNT_DIR}" 1; then
      collect_offline_setup_logs "${part_nbd}"
      if sudo test -d "${MNT_DIR}/Windows/System32"; then
        log_action "Identified Windows OS partition on ${part_nbd} via offline offset mapping (Windows/System32 present)"
        SETUP_OK=1
        copy_if "${MNT_DIR}/Win11MacOS/logs/setupcomplete.log" "setupcomplete.log" || true
        copy_if "${MNT_DIR}/Win11MacOS/logs/first-logon.log" "first-logon.log" || true
        copy_if "${MNT_DIR}/Win11MacOS/logs/trust-report.txt" "trust-report.txt" || true
        copy_if "${MNT_DIR}/Windows/Temp/baseline-first-logon.marker" "baseline-first-logon.marker" || true
        copy_if "${MNT_DIR}/Win11MacOS/state/first-logon.done" "first-logon.done" || true
        copy_if "${MNT_DIR}/Win11MacOS/logs/agent-control-pip.log" "agent-control-pip.log" || true
        [[ -f "${OUT_DIR}/logs/setupcomplete.log" ]] && SETUPCOMPLETE_OK=1
        if [[ "${LABEL}" == "baseline" ]]; then
          [[ -f "${OUT_DIR}/logs/baseline-first-logon.marker" ]] && FIRSTLOGON_OK=1
        elif [[ -f "${OUT_DIR}/logs/first-logon.done" ]]; then
          FIRSTLOGON_OK=1
        fi
      fi
      umount_ntfs_ro "${MNT_DIR}" || true
    fi
    disconnect_owned_nbd "${part_nbd}" || true
    [[ "${SETUP_OK}" -eq 1 ]] && break
  done < <(live_nbd_gpt_offsets_from_image "${DISK_QCOW2}" || true)
fi

# Count the Setup error entries collected by either the primary or the fallback path.
# setuperr.log and windows-panther-setuperr.log are two copies of Windows/Panther/setuperr.log.
count_setup_errors() {
  python3 - "$1" <<'PYCOUNT'
import os
import stat
import sys
from pathlib import Path

def regular_size(path):
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    return st.st_size

logs = Path(sys.argv[1])
primary = logs / "windows-panther-setuperr.log"
primary_size = regular_size(primary)
if primary_size is None or primary_size == 0:
    primary = logs / "setuperr.log"
files = [primary, logs / "winpe-setuperr.log", logs / "newos-panther-setuperr.log", logs / "bt-panther-setuperr.log"]
count = 0
for path in files:
    if regular_size(path) is None:
        continue
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, "rb") as fh:
        data = fh.read()
    encoding = "utf-16" if data.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig"
    for line in data.decode(encoding, errors="replace").splitlines():
        if line.lstrip("\ufeff").strip():
            count += 1
print(count)
PYCOUNT
}
SETUPERR_LINES="$(count_setup_errors "${OUT_DIR}/logs")"

# Offline evidence confirms Windows started even when periodic screenshots missed Setup.
if [[ "${NO_BOOTABLE_DEVICE}" -eq 0 ]]; then
  if (( SETUP_OK == 1 || FIRSTLOGON_OK == 1 || SETUPCOMPLETE_OK == 1 )) || \
     [[ -s "${OUT_DIR}/logs/winpe-setupact.log" ]]; then
    BOOT_OK=1
  fi
fi

VERDICT_JSON="${WORK}/verdict.json"
VERDICT_RC=0
CI_VERDICT_ARGS=(--boot-ok "${BOOT_OK}" --no-bootable-device "${NO_BOOTABLE_DEVICE}")
if [[ "${CI_COMPLETION}" -eq 1 ]]; then
  CI_DONE=0
  CI_FAILED=0
  if [[ -f "${OUT_DIR}/logs/first-logon.done" || -f "${OUT_DIR}/logs/kit-state-first-logon.done" ]]; then CI_DONE=1; fi
  if [[ -f "${OUT_DIR}/logs/first-logon.failed" || -f "${OUT_DIR}/logs/kit-state-first-logon.failed" ]]; then CI_FAILED=1; fi
  CI_VERDICT_ARGS+=(--require-completion-markers --completion-done "${CI_DONE}" --completion-failed "${CI_FAILED}")
fi
python3 "${SCRIPT_DIR}/vm-verdict.py" \
  --timed-out "${TIMED_OUT}" \
  --qemu-exit "${QEMU_EXIT}" \
  --setupcomplete "${SETUPCOMPLETE_OK}" \
  --first-logon "${FIRSTLOGON_OK}" \
  --expected-driver "${EXPECT_DRIVER}" \
  --driver-evidence "${DRIVER_EVIDENCE}" \
  --reboot-into-media "${REBOOT_INTO_MEDIA}" \
  --oobe-stuck-page "${OOBE_STUCK_PAGE}" \
  --guest-crash "${GUEST_CRASH}" \
  --json-out "${VERDICT_JSON}" ${CI_VERDICT_ARGS[@]+"${CI_VERDICT_ARGS[@]}"} >/dev/null || VERDICT_RC=$?

mkdir -p -- "$(dirname -- "${JSON_OUT}")"
python3 - "${JSON_OUT}" "${VERDICT_JSON}" "${LABEL}" "${ENGINE}" "${BOOT_OK}" "${SETUP_OK}" "${DURATION}" "${SHOTS_SAVED}" "${SETUPCOMPLETE_OK}" "${FIRSTLOGON_OK}" "${SETUPERR_LINES}" "${EXPECT_DRIVER}" "${DRIVER_EVIDENCE}" "${TIMED_OUT}" "${QEMU_EXIT}" "${EVIDENCE_SEEN}" "${DISK_SIZE}" "${DISK_PAGE_SEEN}" "${DISK_PAGE_ADVANCED}" "${DISK_PAGE_STUCK}" "${DISK_ATTEMPTS}" "${ANSWER_ISO}" "${INSTALL_CD_EJECTED}" "${GUEST_CRASH}" <<'PY'
import json, sys, time
(out, verdict_path, label, engine, boot_ok, setup_ok, dur, shots, sc_ok, fl_ok,
 err_lines, exp_drv, drv_ev, timed_out, qemu_exit, evidence_seen, disk,
 disk_seen, disk_adv, disk_stuck, disk_attempts, answer_iso, install_cd_ejected, guest_crash) = sys.argv[1:25]
verdict = json.loads(open(verdict_path, encoding="utf-8").read())
shots_dir = None
data = {
    "suite": f"vm-install-{label}",
    "label": label,
    "engine": engine,
    "status": verdict["status"],
    "reasons": verdict["reasons"],
    "boot_ok": bool(int(boot_ok)),
    "setup_ok": bool(int(setup_ok)),
    "timed_out": bool(int(timed_out)),
    "qemu_exit": int(qemu_exit),
    "evidence_seen_while_running": bool(int(evidence_seen)),
    "disk_size": disk,
    "disk_page_seen": bool(int(disk_seen)),
    "disk_page_advanced": bool(int(disk_adv)),
    "disk_page_stuck": bool(int(disk_stuck)),
    "disk_page_attempts": int(disk_attempts),
    "reboot_into_media": verdict.get("reasons") is not None and any(str(x).startswith("reboot-into-media") for x in verdict.get("reasons", [])),
    "install_cd_ejected": bool(int(install_cd_ejected)),
    "guest_crash": guest_crash or None,
    "answer_file": ("stock media + test-only answer file" if label == "baseline" and answer_iso else "stock-kit-autounattend"),
    "duration_sec": int(dur),
    "screenshots": int(shots),
    "setupcomplete_log_present": bool(int(sc_ok)),
    "first_logon_log_present": bool(int(fl_ok)),
    "setuperr_lines": int(err_lines),
    "expected_driver": exp_drv or None,
    "driver_loaded_evidence": bool(int(drv_ev)) if exp_drv else None,
    "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
if label == "baseline":
    data["scope"] = (
        "Stock Windows with a separate test-only answer ISO. "
        "PASS means only that the baseline first-logon marker was read offline without a VM failure or timeout. "
        "This run does not test kit customization."
    )
with open(out, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY

if [[ "${CI_COMPLETION}" -eq 1 ]]; then
  python3 - "${JSON_OUT}" "${GUEST_SHUTDOWN}" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
data["ci_completion_shutdown"] = True
data["guest_initiated_shutdown"] = bool(int(sys.argv[2]))
data["answer_file"] = "kit autounattend + temporary CI-only completion hook"
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
fi

STATUS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["status"])' "${JSON_OUT}")"
echo "[vm-install:${LABEL}] Done in ${DURATION}s status=${STATUS} (boot_ok=${BOOT_OK}, setup_ok=${SETUP_OK}, timed_out=${TIMED_OUT}, setupcomplete=${SETUPCOMPLETE_OK}, first_logon=${FIRSTLOGON_OK}, shots=${SHOT}, driver_ev=${DRIVER_EVIDENCE})"

if [[ "${STATUS}" != "pass" || "${VERDICT_RC}" -ne 0 ]]; then
  exit 1
fi
exit 0
