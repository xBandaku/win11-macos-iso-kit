#!/usr/bin/env bash
# create-test-iso.sh - Generate a Windows 11 x64 ISO fixture for QA E2E and boot tests.
#
# Uses real Microsoft boot files from tests/fixtures/real-boot/ (gitignored) when present,
# so QEMU BIOS (SeaBIOS) and UEFI (OVMF, Secure Boot on/off) boot checks yield a true
# pass/fail. Falls back to minimal zero-filled stubs when the real-boot fixture is absent
# (in which case QEMU boot checks must report SKIP, never PASS).

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

OUT_ISO=""
LARGE=0
NO_PROMPT=0
STUBS_ONLY=0
REQUIRE_REAL_BOOT=0
BIOS_BOOT_PROBE=0
MULTI_IMAGE=0
ESD=0
FIXTURE_DIR="${KIT_ROOT}/tests/fixtures/real-boot"
# 4 GiB + 16 MiB = 4,311,744,512 bytes (> 4 GiB / 4,294,967,296 bytes)
LARGE_WIM_BYTES=4311744512
WORK=""

usage() {
  cat <<'EOF'
Usage: create-test-iso.sh --output <path.iso> [options]

Options:
  -o, --output PATH         Destination path for Windows 11 ISO fixture (required)
      --large               Create a >4 GiB sources/install.wim to test UDF / ISO9660 L3 large-file handling
      --no-prompt           Use efi/microsoft/boot/efisys_noprompt.bin for the UEFI El Torito entry
      --fixture-dir PATH    Path to real-boot fixture directory (default: <kit>/tests/fixtures/real-boot)
      --require-real-boot   Fail if the real-boot fixture is missing or fails SHA256SUMS verification
      --stubs-only          Force zero-filled stub boot images even when the real-boot fixture exists
      --bios-boot-probe     Omit synthetic ASCII bootmgr so real etfsboot.com prints CDBOOT instead of jumping into text
      --multi-image         Use a real multi-image install.wim built with wimlib: 3 images named
                            "Windows 11 Home", "Windows 11 Pro" and "Windows 11 Education" with
                            distinct files and EDITIONID/ARCH/version/language metadata
      --esd                 With --multi-image: write the multi-image file as solid sources/install.esd
                            instead of sources/install.wim
  -h, --help                Show this help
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
    -o|--output)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
      OUT_ISO="$2"; shift 2 ;;
    --output=*)
      OUT_ISO="${1#*=}"; shift ;;
    --large)
      LARGE=1; shift ;;
    --no-prompt)
      NO_PROMPT=1; shift ;;
    --fixture-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 requires a value" >&2; exit 1; }
      FIXTURE_DIR="$2"; shift 2 ;;
    --fixture-dir=*)
      FIXTURE_DIR="${1#*=}"; shift ;;
    --require-real-boot)
      REQUIRE_REAL_BOOT=1; shift ;;
    --stubs-only)
      STUBS_ONLY=1; shift ;;
    --bios-boot-probe)
      BIOS_BOOT_PROBE=1; shift ;;
    --multi-image)
      MULTI_IMAGE=1; shift ;;
    --esd)
      ESD=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

[[ -n "${OUT_ISO}" ]] || { echo "ERROR: --output is required" >&2; usage >&2; exit 1; }
if [[ "${ESD}" -eq 1 && "${MULTI_IMAGE}" -ne 1 ]]; then
  echo "ERROR: --esd needs --multi-image" >&2
  exit 1
fi
if [[ "${LARGE}" -eq 1 && "${MULTI_IMAGE}" -eq 1 ]]; then
  echo "ERROR: --large and --multi-image cannot be combined" >&2
  exit 1
fi
if [[ "${MULTI_IMAGE}" -eq 1 ]] && ! command -v wimlib-imagex >/dev/null 2>&1; then
  echo "ERROR: --multi-image needs wimlib (sudo apt-get install -y wimtools)" >&2
  exit 1
fi
if [[ "${STUBS_ONLY}" -eq 1 && "${REQUIRE_REAL_BOOT}" -eq 1 ]]; then
  echo "ERROR: --stubs-only and --require-real-boot cannot be combined" >&2
  exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/win11-test-iso.XXXXXX")"
OWNED_WORK="$WORK"
mkdir -p -- "${WORK}/boot" "${WORK}/efi/microsoft/boot" "${WORK}/sources"

BOOT_MODE="stubs"
if [[ "${STUBS_ONLY}" -eq 0 \
   && -f "${FIXTURE_DIR}/boot/etfsboot.com" \
   && -f "${FIXTURE_DIR}/efi/microsoft/boot/efisys.bin" \
   && -f "${FIXTURE_DIR}/efi/microsoft/boot/efisys_noprompt.bin" ]]; then
  if [[ -f "${FIXTURE_DIR}/SHA256SUMS" ]]; then
    if ! (cd -- "${FIXTURE_DIR}" && sha256sum -c --status SHA256SUMS); then
      echo "ERROR: real-boot fixture SHA256SUMS verification failed in ${FIXTURE_DIR}" >&2
      exit 1
    fi
  fi
  cp -- "${FIXTURE_DIR}/boot/etfsboot.com" "${WORK}/boot/etfsboot.com"
  cp -- "${FIXTURE_DIR}/efi/microsoft/boot/efisys.bin" "${WORK}/efi/microsoft/boot/efisys.bin"
  cp -- "${FIXTURE_DIR}/efi/microsoft/boot/efisys_noprompt.bin" "${WORK}/efi/microsoft/boot/efisys_noprompt.bin"
  BOOT_MODE="real-boot"
else
  if [[ "${REQUIRE_REAL_BOOT}" -eq 1 ]]; then
    echo "ERROR: real-boot fixture not found in ${FIXTURE_DIR} (need boot/etfsboot.com, efi/microsoft/boot/efisys.bin, efi/microsoft/boot/efisys_noprompt.bin)" >&2
    exit 1
  fi
  if [[ "${STUBS_ONLY}" -eq 0 ]]; then
    printf '[create-test-iso] WARNING: real-boot fixture not found in %s; using synthetic stubs (QEMU boot test must skip)\n' "${FIXTURE_DIR}" >&2
  fi
  # Minimal valid-sized synthetic BIOS and UEFI boot images
  dd if=/dev/zero of="${WORK}/boot/etfsboot.com" bs=2048 count=2 status=none
  dd if=/dev/zero of="${WORK}/efi/microsoft/boot/efisys.bin" bs=2048 count=16 status=none
  dd if=/dev/zero of="${WORK}/efi/microsoft/boot/efisys_noprompt.bin" bs=2048 count=16 status=none
fi

if [[ "${BIOS_BOOT_PROBE}" -eq 0 ]]; then
  printf 'BOOTMGR_SYNTHETIC\n' > "${WORK}/bootmgr"
fi
printf 'BOOTMGR_EFI_SYNTHETIC\n' > "${WORK}/bootmgr.efi"
printf 'SETUP_SYNTHETIC\n' > "${WORK}/setup.exe"
dd if=/dev/zero of="${WORK}/sources/boot.wim" bs=1024 count=64 status=none

make_multi_image() {
  local imgdir="${WORK}/wim-src" idx=0 name edition target n
  local -a solid=()
  target="${WORK}/sources/install.wim"
  if [[ "${ESD}" -eq 1 ]]; then
    target="${WORK}/sources/install.esd"
    solid=(--solid)
  fi
  rm -f -- "${WORK}/sources/install.wim"
  for name in "Windows 11 Home" "Windows 11 Pro" "Windows 11 Education"; do
    idx=$((idx + 1))
    case "${name}" in
      "Windows 11 Home") edition="Core" ;;
      "Windows 11 Pro") edition="Professional" ;;
      *) edition="Education" ;;
    esac
    rm -rf -- "${imgdir}"
    mkdir -p -- "${imgdir}/Windows/System32" "${imgdir}/Program Files/Edition"
    printf '%s
' "${name}" > "${imgdir}/edition.txt"
    printf 'marker for %s
' "${edition}" > "${imgdir}/Program Files/Edition/${edition}.txt"
    # Distinct sizes so each index has its own TOTALBYTES.
    for ((n = 0; n < idx; n++)); do
      printf 'file %d of %s
' "${n}" "${name}" > "${imgdir}/Windows/System32/file${n}.dll"
    done
    if [[ "${idx}" -eq 1 ]]; then
      wimcapture "${solid[@]}" --quiet "${imgdir}" "${target}" "${name}"
    else
      wimappend "${solid[@]}" --quiet "${imgdir}" "${target}" "${name}"
    fi
    wiminfo "${target}" "${idx}"       --image-property "NAME=${name}"       --image-property "WINDOWS/EDITIONID=${edition}"       --image-property "WINDOWS/INSTALLATIONTYPE=Client"       --image-property "WINDOWS/ARCH=9"       --image-property "WINDOWS/VERSION/MAJOR=10"       --image-property "WINDOWS/VERSION/MINOR=0"       --image-property "WINDOWS/VERSION/BUILD=26300"       --image-property "WINDOWS/VERSION/SPBUILD=9457"       --image-property "WINDOWS/LANGUAGES/LANGUAGE=en-US"       --image-property "WINDOWS/LANGUAGES/DEFAULT=en-US" >/dev/null
  done
  rm -rf -- "${imgdir}"
  printf '[create-test-iso] Multi-image %s created with %d images
' "$(basename -- "${target}")" "${idx}"
}

if [[ "${MULTI_IMAGE}" -eq 1 ]]; then
  make_multi_image
elif [[ "${LARGE}" -eq 1 ]]; then
  truncate -s "${LARGE_WIM_BYTES}" "${WORK}/sources/install.wim"
else
  dd if=/dev/zero of="${WORK}/sources/install.wim" bs=1024 count=256 status=none
fi

EFI_ENTRY="efi/microsoft/boot/efisys.bin"
if [[ "${NO_PROMPT}" -eq 1 ]]; then
  EFI_ENTRY="efi/microsoft/boot/efisys_noprompt.bin"
fi

mkdir -p -- "$(dirname -- "${OUT_ISO}")"
rm -f -- "${OUT_ISO}"

if command -v genisoimage >/dev/null 2>&1; then
  extra=()
  if [[ "${LARGE}" -eq 1 ]]; then
    extra=(-allow-limited-size)
  fi
  genisoimage -quiet -o "${OUT_ISO}" \
    -iso-level 3 -udf "${extra[@]}" \
    -J -joliet-long -r \
    -V "CCCOMA_X64FRE_EN-US_DV9" \
    -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
    -eltorito-alt-boot -e "${EFI_ENTRY}" -no-emul-boot \
    "${WORK}"
elif command -v xorriso >/dev/null 2>&1; then
  xorriso -as mkisofs -quiet -o "${OUT_ISO}" \
    -iso-level 3 -J -joliet-long -r \
    -V "CCCOMA_X64FRE_EN-US_DV9" \
    -b boot/etfsboot.com -no-emul-boot -boot-load-size 8 \
    -eltorito-alt-boot -e "${EFI_ENTRY}" -no-emul-boot \
    "${WORK}"
else
  echo "ERROR: neither genisoimage nor xorriso is installed" >&2
  exit 1
fi

[[ -s "${OUT_ISO}" ]] || { echo "ERROR: failed to create ${OUT_ISO}" >&2; exit 1; }
printf '[create-test-iso] Created %s (large=%d, boot_mode=%s, no_prompt=%d)\n' \
  "${OUT_ISO}" "${LARGE}" "${BOOT_MODE}" "${NO_PROMPT}"
