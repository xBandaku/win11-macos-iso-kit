#!/usr/bin/env bash
# Suite 2: ISO repack E2E tests (standard + --large >4 GiB install.wim, genisoimage + xorriso + --verify).

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
CREATE_ISO="${KIT_ROOT}/scripts/create-test-iso.sh"
BUILD_ISO="${KIT_ROOT}/scripts/build-iso.sh"

TMP_ISO_DIR="$(mktemp -d "${TMPDIR:-/tmp}/win11-iso-e2e.XXXXXX")"
OWNED_TMP_ISO_DIR="$TMP_ISO_DIR"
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
  for cleanup_dir in "${OWNED_TMP_ISO_DIR:-}" ''; do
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

check_wim_size_gt_4gib() {
  local iso="$1"
  local min_bytes=4294967296
  local size=""
  size="$(7z l -slt "${iso}" 'sources/install.wim' 2>/dev/null | awk -F' = ' '/^Size = /{print $2; exit}')"
  if [[ -z "${size}" || ! "${size}" =~ ^[0-9]+$ ]]; then
    echo "FAIL: could not read sources/install.wim size from ${iso}" >&2
    return 1
  fi
  if [[ "${size}" -le "${min_bytes}" ]]; then
    echo "FAIL: sources/install.wim size (${size}) is not > 4 GiB (${min_bytes}) in ${iso}" >&2
    return 1
  fi
  echo "[test-iso-e2e] Verified sources/install.wim inside ${iso}: ${size} bytes (> 4 GiB)"
}

echo "[test-iso-e2e] 1/4: Creating standard synthetic Windows 11 ISO fixture..."
STD_SRC="${TMP_ISO_DIR}/win11-std-src.iso"
"${CREATE_ISO}" --output "${STD_SRC}"

echo "[test-iso-e2e] 2/4: Building standard ISO with genisoimage (primary UDF 1.02 + BIOS/UEFI El Torito + --verify)..."
STD_OUT_GEN="${TMP_ISO_DIR}/win11-std-genisoimage.iso"
"${BUILD_ISO}" --input "${STD_SRC}" --output "${STD_OUT_GEN}" --engine genisoimage --verify --username "TestMac" --theme dark --agent-control
if ! (7z l -slt "${STD_OUT_GEN}" 2>/dev/null | grep -Eq '^Type = Udf' || grep -aq 'NSR02' -- "${STD_OUT_GEN}"); then
  echo "FAIL: genisoimage output missing UDF bridge" >&2
  exit 1
fi

echo "[test-iso-e2e] 3/4: Building standard ISO with xorriso fallback + --verify..."
STD_OUT_XOR="${TMP_ISO_DIR}/win11-std-xorriso.iso"
"${BUILD_ISO}" --input "${STD_SRC}" --output "${STD_OUT_XOR}" --engine xorriso --verify --no-prompt

rm -f -- "${STD_SRC}" "${STD_OUT_GEN}" "${STD_OUT_XOR}"

echo "[test-iso-e2e] 4/4: Creating --large (>4 GiB install.wim) synthetic ISO and testing genisoimage + xorriso..."
LRG_SRC="${TMP_ISO_DIR}/win11-large-src.iso"
"${CREATE_ISO}" --output "${LRG_SRC}" --large

LRG_OUT_GEN="${TMP_ISO_DIR}/win11-large-genisoimage.iso"
"${BUILD_ISO}" --input "${LRG_SRC}" --output "${LRG_OUT_GEN}" --engine genisoimage --verify
check_wim_size_gt_4gib "${LRG_OUT_GEN}"
rm -f -- "${LRG_OUT_GEN}"

LRG_OUT_XOR="${TMP_ISO_DIR}/win11-large-xorriso.iso"
"${BUILD_ISO}" --input "${LRG_SRC}" --output "${LRG_OUT_XOR}" --engine xorriso --verify
check_wim_size_gt_4gib "${LRG_OUT_XOR}"
rm -f -- "${LRG_OUT_XOR}" "${LRG_SRC}"

echo "[test-iso-e2e] PASS: standard + >4 GiB large ISO repack verified on both genisoimage (UDF 1.02) and xorriso"
