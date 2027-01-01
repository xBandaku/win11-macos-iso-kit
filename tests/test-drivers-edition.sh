#!/usr/bin/env bash
# shellcheck disable=SC2016
# v1.2 tests: driver drop-in folder (--drivers / -DriversPath) and edition selection
# with optional single-edition trim (--edition / -Edition, --trim-editions / -TrimEditions).
#
# Uses the synthetic fixture from scripts/create-test-iso.sh --multi-image (a real
# 3-image install.wim built with wimlib), plus --esd for the install.esd case.
# The PowerShell builder is exercised too when pwsh is available (PATH or /tmp/pwsh/pwsh).
#
# Test-only hook: WIN11MACOS_TEST_CORRUPT_TRIM=1 makes both builders damage the trimmed
# image on purpose, to prove that the trim verification fails the build.

set -uo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
CREATE_ISO="${KIT_ROOT}/scripts/create-test-iso.sh"
BUILD_SH="${KIT_ROOT}/scripts/build-iso.sh"
BUILD_PS1="${KIT_ROOT}/scripts/Build-Win11MacOSIso.ps1"
OVERLAY_XML="${KIT_ROOT}/iso-overlay/autounattend.xml"

PWSH_BIN="$(command -v pwsh 2>/dev/null || true)"
if [[ -z "${PWSH_BIN}" && -x /tmp/pwsh/pwsh ]]; then PWSH_BIN="/tmp/pwsh/pwsh"; fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/win11-v12-tests.XXXXXX")"
OWNED_TMP="$TMP"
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
  for cleanup_dir in "${OWNED_TMP:-}" ''; do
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

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "[v12] PASS: $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "[v12] FAIL: $*"; }
check() { local desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "${desc}"; else bad "${desc}"; fi; }

sha() { sha256sum -- "$1" | awk '{print $1}'; }

extract() { # extract <iso> <dir>
  rm -rf -- "$2"; mkdir -p -- "$2"
  7z x -y -bso0 -bsp0 "-o$2" "$1" >/dev/null
}

iso_has() { 7z l -slt "$1" 2>/dev/null | awk -v want="$2" 'tolower($0) == tolower("Path = " want) {found=1} END {exit !found}'; }

image_count() { wiminfo "$1" | awk -F: '/^Image Count:/ {gsub(/ /, "", $2); print $2; exit}'; }

xml_edition() {
  python3 - "$1" <<'PY'
import sys, xml.etree.ElementTree as ET
ns = {"u": "urn:schemas-microsoft-com:unattend", "wcm": "http://schemas.microsoft.com/WMIConfig/2002/State"}
root = ET.parse(sys.argv[1]).getroot()
metas = root.findall("u:settings[@pass='windowsPE']/u:component[@name='Microsoft-Windows-Setup']/u:ImageInstall/u:OSImage/u:InstallFrom/u:MetaData", ns)
if len(metas) != 1:
    print("META_COUNT=%d" % len(metas)); sys.exit(0)
m = metas[0]
print("KEY=%s" % (m.findtext("u:Key", "", ns)))
print("VALUE=%s" % (m.findtext("u:Value", "", ns)))
print("ACTION=%s" % m.get("{%s}action" % ns["wcm"], ""))
os_image = root.find("u:settings[@pass='windowsPE']/u:component[@name='Microsoft-Windows-Setup']/u:ImageInstall/u:OSImage", ns)
print("WILLSHOWUI=%s" % (os_image.findtext("u:WillShowUI", "", ns)))
print("INSTALLTO=%s" % ("yes" if os_image.find("u:InstallTo", ns) is not None or os_image.find("u:InstallToAvailablePartition", ns) is not None else "no"))
print("DISKCONFIG=%s" % ("yes" if root.find(".//u:DiskConfiguration", ns) is not None else "no"))
print("PRODUCTKEY=%s" % ("yes" if any(e.tag.endswith("ProductKey") for e in root.iter()) else "no"))
print("WCMNS=%s" % ("yes" if any(k.startswith("{%s}" % ns["wcm"]) for e in root.iter() for k in e.attrib) else "no"))
PY
}

for tool in wimlib-imagex 7z python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "[v12] FAIL: $tool is required"; exit 1; }
done

SRC_SHA_BEFORE="$(sha "${OVERLAY_XML}")"

echo "[v12] Creating fixtures..."
"${CREATE_ISO}" --output "${TMP}/multi.iso" --multi-image >/dev/null || { echo "[v12] FAIL: fixture"; exit 1; }
"${CREATE_ISO}" --output "${TMP}/esd.iso" --multi-image --esd >/dev/null || { echo "[v12] FAIL: esd fixture"; exit 1; }
"${CREATE_ISO}" --output "${TMP}/dummy.iso" --stubs-only >/dev/null || { echo "[v12] FAIL: dummy fixture"; exit 1; }
MULTI_SHA="$(sha "${TMP}/multi.iso")"
extract "${TMP}/multi.iso" "${TMP}/multi-src"
SRC_INSTALL_SHA="$(sha "${TMP}/multi-src/sources/install.wim")"
SRC_BOOT_SHA="$(sha "${TMP}/multi-src/sources/boot.wim")"

# Driver folder
DRV="${TMP}/drivers"
mkdir -p -- "${DRV}/storage/sub" "${DRV}/net"
printf '[Version]\r\nSignature="$Windows NT$"\r\n' > "${DRV}/storage/vmd.inf"
printf 'sys' > "${DRV}/storage/vmd.sys"
printf 'cat' > "${DRV}/storage/vmd.cat"
printf 'dll' > "${DRV}/storage/sub/helper.dll"
printf '[Version]\r\n' > "${DRV}/net/net.INF"

run_builder() { # run_builder <bash|ps> <args...>
  local which="$1"; shift
  if [[ "${which}" == "bash" ]]; then
    "${BUILD_SH}" "$@"
  else
    "${PWSH_BIN}" -NoLogo -NoProfile -NonInteractive -File "${BUILD_PS1}" "$@"
  fi
}

# Map generic option names to each builder.
build() { # build <bash|ps> <input> <output> [drivers DIR] [edition X] [trim]
  local which="$1" input="$2" output="$3"; shift 3
  local -a a=()
  if [[ "${which}" == "bash" ]]; then a=(--input "${input}" --output "${output}" --engine genisoimage)
  else a=(-InputIso "${input}" -OutputIso "${output}" -Engine genisoimage); fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      drivers) if [[ "${which}" == "bash" ]]; then a+=(--drivers "$2"); else a+=(-DriversPath "$2"); fi; shift 2 ;;
      edition) if [[ "${which}" == "bash" ]]; then a+=(--edition "$2"); else a+=(-Edition "$2"); fi; shift 2 ;;
      trim)    if [[ "${which}" == "bash" ]]; then a+=(--trim-editions); else a+=(-TrimEditions); fi; shift ;;
      *) echo "bad test arg $1"; return 99 ;;
    esac
  done
  run_builder "${which}" "${a[@]}"
}

BUILDERS=(bash)
if [[ -n "${PWSH_BIN}" ]]; then BUILDERS+=(ps); else echo "[v12] NOTE: pwsh not found; PowerShell builder runtime tests skipped (static parity still runs)"; fi

for B in "${BUILDERS[@]}"; do
  echo "[v12] ===== Builder: ${B} ====="
  O="${TMP}/${B}"; mkdir -p -- "${O}"

  # ---- baseline (no new flags)
  if build "${B}" "${TMP}/multi.iso" "${O}/base.iso" > "${O}/base.log" 2>&1; then ok "${B}: baseline build"; else bad "${B}: baseline build"; cat "${O}/base.log"; fi
  extract "${O}/base.iso" "${O}/base"
  if iso_has "${O}/base.iso" '\$WinPEDriver\$'; then bad "${B}: baseline has \$WinPEDriver\$"; else ok "${B}: baseline has no \$WinPEDriver\$"; fi
  if cmp -s "${O}/base/autounattend.xml" "${OVERLAY_XML}"; then ok "${B}: baseline autounattend identical to overlay (v1.1)"; else bad "${B}: baseline autounattend differs from overlay"; fi

  # ---- drivers
  if build "${B}" "${TMP}/multi.iso" "${O}/drv.iso" drivers "${DRV}" > "${O}/drv.log" 2>&1; then ok "${B}: drivers build"; else bad "${B}: drivers build"; cat "${O}/drv.log"; fi
  extract "${O}/drv.iso" "${O}/drv"
  for f in storage/vmd.inf storage/vmd.sys storage/vmd.cat storage/sub/helper.dll net/net.INF; do
    if [[ -f "${O}/drv/\$WinPEDriver\$/${f}" ]] && cmp -s "${O}/drv/\$WinPEDriver\$/${f}" "${DRV}/${f}"; then ok "${B}: \$WinPEDriver\$/${f} copied"; else bad "${B}: \$WinPEDriver\$/${f} missing or different"; fi
  done
  check "${B}: drivers log reports .inf count" grep -Eq '2 \.inf file\(s\), 5 file\(s\)' "${O}/drv.log"
  if [[ "$(sha "${O}/drv/sources/install.wim")" == "${SRC_INSTALL_SHA}" && "$(sha "${O}/drv/sources/boot.wim")" == "${SRC_BOOT_SHA}" ]]; then
    ok "${B}: install.wim and boot.wim unchanged by --drivers"
  else bad "${B}: install.wim or boot.wim changed by --drivers"; fi
  if cmp -s "${O}/drv/autounattend.xml" "${OVERLAY_XML}"; then ok "${B}: drivers build leaves autounattend unchanged"; else bad "${B}: drivers build changed autounattend"; fi
  # layout: everything else identical to baseline
  if diff <(cd "${O}/base" && find . -print | sort) <(cd "${O}/drv" && find . -print | grep -v '^\./\$WinPEDriver\$' | sort) >/dev/null; then
    ok "${B}: drivers add only \$WinPEDriver\$ to the layout"
  else bad "${B}: drivers changed other paths"; fi

  NOINF="${TMP}/noinf"; mkdir -p -- "${NOINF}"; printf 'x' > "${NOINF}/readme.txt"
  if build "${B}" "${TMP}/multi.iso" "${O}/noinf.iso" drivers "${NOINF}" > "${O}/noinf.log" 2>&1; then bad "${B}: folder without .inf accepted"; else
    if grep -q 'contains no .inf file' "${O}/noinf.log" && [[ ! -e "${O}/noinf.iso" ]]; then ok "${B}: folder without .inf fails with clear message"; else bad "${B}: folder without .inf failed unclearly"; cat "${O}/noinf.log"; fi
  fi
  if build "${B}" "${TMP}/multi.iso" "${O}/nodir.iso" drivers "${TMP}/does-not-exist" > "${O}/nodir.log" 2>&1; then bad "${B}: missing drivers folder accepted"; else
    check "${B}: missing drivers folder fails with clear message" grep -q 'folder not found' "${O}/nodir.log"
  fi

  ESC="${TMP}/escape-${B}"; rm -rf -- "${ESC}"; mkdir -p -- "${ESC}"; cp -- "${DRV}/storage/vmd.inf" "${ESC}/"
  ln -s /etc/hostname "${ESC}/outside-link"
  if build "${B}" "${TMP}/multi.iso" "${O}/esc.iso" drivers "${ESC}" > "${O}/esc.log" 2>&1; then bad "${B}: escaping symlink accepted"; else
    check "${B}: symlink escaping the folder is rejected" grep -q 'symlink that escapes the folder' "${O}/esc.log"
  fi
  ESCD="${TMP}/escape-dir-${B}"; rm -rf -- "${ESCD}"; mkdir -p -- "${ESCD}"; cp -- "${DRV}/storage/vmd.inf" "${ESCD}/"
  ln -s /etc "${ESCD}/etc-link"
  if build "${B}" "${TMP}/multi.iso" "${O}/escd.iso" drivers "${ESCD}" > "${O}/escd.log" 2>&1; then bad "${B}: escaping directory symlink accepted"; else
    check "${B}: directory symlink escaping the folder is rejected" grep -q 'symlink that escapes the folder' "${O}/escd.log"
  fi
  INS="${TMP}/inside-${B}"; rm -rf -- "${INS}"; mkdir -p -- "${INS}/sub"; cp -- "${DRV}/storage/vmd.inf" "${INS}/sub/"
  ln -s sub/vmd.inf "${INS}/copy.inf"
  if build "${B}" "${TMP}/multi.iso" "${O}/inside.iso" drivers "${INS}" > "${O}/inside.log" 2>&1; then
    extract "${O}/inside.iso" "${O}/inside"
    if [[ -f "${O}/inside/\$WinPEDriver\$/copy.inf" && ! -L "${O}/inside/\$WinPEDriver\$/copy.inf" ]] && cmp -s "${O}/inside/\$WinPEDriver\$/copy.inf" "${INS}/sub/vmd.inf"; then
      ok "${B}: internal symlink copied as a regular file"
    else bad "${B}: internal symlink not copied correctly"; fi
  else bad "${B}: internal symlink rejected"; cat "${O}/inside.log"; fi
  ODD="${TMP}/odd-${B}"; rm -rf -- "${ODD}"; mkdir -p -- "${ODD}"; cp -- "${DRV}/storage/vmd.inf" "${ODD}/"; printf 'x' > "${ODD}/notes.xyz"
  if build "${B}" "${TMP}/multi.iso" "${O}/odd.iso" drivers "${ODD}" > "${O}/odd.log" 2>&1 && grep -q 'not typical driver payloads' "${O}/odd.log"; then
    ok "${B}: unusual file warns but does not fail"
  else bad "${B}: unusual file warning missing or build failed"; fi

  # ---- edition
  if build "${B}" "${TMP}/multi.iso" "${O}/unknown.iso" edition 'Windows 11 Ultra' > "${O}/unknown.log" 2>&1; then bad "${B}: unknown edition accepted"; else
    if grep -q 'was not found' "${O}/unknown.log" && grep -q 'Available images: 1: Windows 11 Home; 2: Windows 11 Pro; 3: Windows 11 Education' "${O}/unknown.log"; then
      ok "${B}: unknown edition fails and lists available names"
    else bad "${B}: unknown edition error lacks the available names"; cat "${O}/unknown.log"; fi
  fi
  if build "${B}" "${TMP}/multi.iso" "${O}/idx9.iso" edition 9 > "${O}/idx9.log" 2>&1; then bad "${B}: bad index accepted"; else
    check "${B}: unknown index fails and lists names" grep -q 'Available images: 1: Windows 11 Home' "${O}/idx9.log"
  fi
  if build "${B}" "${TMP}/dummy.iso" "${O}/dummy.iso" edition 'Windows 11 Pro' > "${O}/dummy.log" 2>&1; then bad "${B}: edition accepted on a dummy (non-WIM) install.wim"; else
    ok "${B}: edition on an unreadable install.wim fails"
  fi

  if build "${B}" "${TMP}/multi.iso" "${O}/pro.iso" edition 'windows 11 PRO' > "${O}/pro.log" 2>&1; then ok "${B}: edition by name (case-insensitive)"; else bad "${B}: edition by name"; cat "${O}/pro.log"; fi
  extract "${O}/pro.iso" "${O}/pro"
  info="$(xml_edition "${O}/pro/autounattend.xml")"
  if grep -qx 'KEY=/IMAGE/NAME' <<< "${info}" && grep -qx 'VALUE=Windows 11 Pro' <<< "${info}" && grep -qx 'ACTION=add' <<< "${info}" \
     && grep -qx 'WILLSHOWUI=OnError' <<< "${info}" && grep -qx 'INSTALLTO=no' <<< "${info}" && grep -qx 'DISKCONFIG=no' <<< "${info}" \
     && grep -qx 'PRODUCTKEY=no' <<< "${info}" && grep -qx 'WCMNS=yes' <<< "${info}"; then
    ok "${B}: staged autounattend selects /IMAGE/NAME=Windows 11 Pro, interactive disk, no ProductKey"
  else bad "${B}: staged autounattend edition content wrong: ${info//$'\n'/ }"; fi
  if [[ "$(image_count "${O}/pro/sources/install.wim")" == "3" && "$(sha "${O}/pro/sources/install.wim")" == "${SRC_INSTALL_SHA}" ]]; then
    ok "${B}: edition without trim keeps all 3 images unchanged"
  else bad "${B}: edition without trim changed install.wim"; fi

  if build "${B}" "${TMP}/multi.iso" "${O}/idx.iso" edition 3 > "${O}/idx.log" 2>&1; then
    extract "${O}/idx.iso" "${O}/idx"
    check "${B}: numeric index 3 selects Windows 11 Education" grep -qx 'VALUE=Windows 11 Education' <<< "$(xml_edition "${O}/idx/autounattend.xml")"
  else bad "${B}: numeric index build"; cat "${O}/idx.log"; fi

  # validators on the staged autounattend (copied over a scratch kit so the real overlay is untouched)
  SK="${O}/scratch-kit"; rm -rf -- "${SK}"; mkdir -p -- "${SK}"
  cp -a -- "${KIT_ROOT}/iso-overlay" "${KIT_ROOT}/scripts" "${SK}/"
  mkdir -p -- "${SK}/tests"; cp -- "${KIT_ROOT}/tests/validate-xml.py" "${KIT_ROOT}/tests/check-security-policy.py" "${SK}/tests/"
  cp -- "${KIT_ROOT}/README.md" "${SK}/README.md"
  if [[ -f "${KIT_ROOT}/DESIGN.md" ]]; then cp -- "${KIT_ROOT}/DESIGN.md" "${SK}/DESIGN.md"; fi
  if [[ -d "${KIT_ROOT}/assets" ]]; then cp -a -- "${KIT_ROOT}/assets" "${SK}/"; fi
  cp -- "${O}/pro/autounattend.xml" "${SK}/iso-overlay/autounattend.xml"
  check "${B}: edition autounattend passes tests/validate-xml.py" python3 "${SK}/tests/validate-xml.py"
  check "${B}: edition autounattend passes tests/check-security-policy.py" python3 "${SK}/tests/check-security-policy.py"

  # ---- trim
  if build "${B}" "${TMP}/multi.iso" "${O}/trimonly.iso" trim > "${O}/trimonly.log" 2>&1; then bad "${B}: trim without edition accepted"; else
    check "${B}: --trim-editions without --edition errors" grep -q 'needs .*[Ee]dition' "${O}/trimonly.log"
  fi
  if build "${B}" "${TMP}/multi.iso" "${O}/trim.iso" edition 'Windows 11 Home' trim > "${O}/trim.log" 2>&1; then ok "${B}: trim build"; else bad "${B}: trim build"; cat "${O}/trim.log"; fi
  extract "${O}/trim.iso" "${O}/trim"
  if [[ "$(image_count "${O}/trim/sources/install.wim")" == "1" ]]; then ok "${B}: trimmed WIM has exactly 1 image"; else bad "${B}: trimmed WIM image count"; fi
  wimexport "${TMP}/multi-src/sources/install.wim" 1 "${O}/ref-home.wim" --compress=LZX >/dev/null 2>&1
  if python3 - "${TMP}/multi-src/sources/install.wim" 1 "${O}/trim/sources/install.wim" <<'PY'
import subprocess, sys, xml.etree.ElementTree as ET
src, idx, dst = sys.argv[1:4]
def xml(p, i=None):
    cmd = ["wimlib-imagex", "info", p] + ([i] if i else []) + ["--xml"]
    d = subprocess.run(cmd, capture_output=True, check=True).stdout
    t = d.decode("utf-16") if d[:2] in (b"\xff\xfe", b"\xfe\xff") else d.decode()
    return ET.fromstring(t)
def fields(img):
    return sorted((e.tag, (e.text or "")) for e in img.iter() if not len(e) and e.tag not in ("HIGHPART", "LOWPART"))
s = [i for i in xml(src).findall("IMAGE") if i.get("INDEX") == idx][0]
dimgs = xml(dst).findall("IMAGE")
def listing(p, i):
    out = subprocess.run(["wimlib-imagex", "dir", p, str(i), "--detailed"], capture_output=True, check=True).stdout.decode()
    keep, cur, res = ("Full Path", "Attributes", "Hash", "Uncompressed size"), None, {}
    for line in out.splitlines():
        k, _, v = line.partition("=")
        k, v = k.strip(), v.strip()
        if k == "Full Path":
            cur = v; res[cur] = []
        elif cur and k in keep:
            res[cur].append((k, v))
    return res
ok = len(dimgs) == 1 and fields(s) == fields(dimgs[0]) and listing(src, idx) == listing(dst, 1)
print("fields", len(fields(s)), "entries", len(listing(src, idx)))
sys.exit(0 if ok else 1)
PY
  then ok "${B}: trimmed image metadata and file list match source index 1"; else bad "${B}: trimmed image differs from source index 1"; fi
  check "${B}: trim log reports size saved" grep -q 'saved [0-9]* bytes' "${O}/trim.log"
  check "${B}: trimmed build keeps /IMAGE/NAME=Windows 11 Home" grep -qx 'VALUE=Windows 11 Home' <<< "$(xml_edition "${O}/trim/autounattend.xml")"
  check "${B}: trimmed WIM keeps LZX compression" bash -c "wiminfo '$O/trim/sources/install.wim' | grep -q '^Compression: *LZX'"

  if WIN11MACOS_TEST_CORRUPT_TRIM=1 build "${B}" "${TMP}/multi.iso" "${O}/corrupt.iso" edition 2 trim > "${O}/corrupt.log" 2>&1; then
    bad "${B}: corrupted trim export was accepted"
  else
    if grep -qi 'trim verification' "${O}/corrupt.log" && [[ ! -e "${O}/corrupt.iso" ]]; then ok "${B}: corrupted trim export fails verification and removes output"; else bad "${B}: corrupted trim failure unclear"; cat "${O}/corrupt.log"; fi
  fi

  # ---- ESD
  if build "${B}" "${TMP}/esd.iso" "${O}/esd.iso" edition 'Windows 11 Pro' trim > "${O}/esd.log" 2>&1; then
    extract "${O}/esd.iso" "${O}/esd"
    if [[ -f "${O}/esd/sources/install.esd" && ! -e "${O}/esd/sources/install.wim" && "$(image_count "${O}/esd/sources/install.esd")" == "1" ]] \
       && wimlib-imagex info "${O}/esd/sources/install.esd" --blobs | grep -q 'Solid resource'; then
      ok "${B}: ESD input stays install.esd, solid, 1 image"
    else bad "${B}: ESD trim output wrong"; fi
    check "${B}: ESD trim verification passed" grep -q 'Trim verification passed' "${O}/esd.log"
  else bad "${B}: ESD trim build"; cat "${O}/esd.log"; fi

  # ---- combined drivers + edition + trim
  if build "${B}" "${TMP}/multi.iso" "${O}/combo.iso" drivers "${DRV}" edition 2 trim > "${O}/combo.log" 2>&1 && iso_has "${O}/combo.iso" '$WinPEDriver$/storage/vmd.inf'; then
    ok "${B}: drivers + edition + trim combined"
  else bad "${B}: combined build"; cat "${O}/combo.log"; fi
done

# ---- image version parsing (Windows Get-WindowsImage returns a string)
if [[ -n "${PWSH_BIN}" ]]; then
  version_rc=0
  "${PWSH_BIN}" -NoLogo -NoProfile -NonInteractive -File "${SCRIPT_DIR}/ps/test-image-version.ps1" -Builder "${BUILD_PS1}" -TempDir "${TMP}" > "${TMP}/version.log" 2>&1 || version_rc=$?
  version_checks=0
  while IFS= read -r line; do
    case "${line}" in
      '[v12] PASS: '*) ok "${line#\[v12\] PASS: }"; version_checks=$((version_checks + 1)) ;;
      '[v12] FAIL: '*) bad "${line#\[v12\] FAIL: }"; version_checks=$((version_checks + 1)) ;;
      *) printf '%s\n' "${line}" ;;
    esac
  done < "${TMP}/version.log"
  if [[ "${version_checks}" -eq 0 ]] || { [[ "${version_rc}" -ne 0 ]] && ! grep -q '^\[v12\] FAIL:' "${TMP}/version.log"; }; then
    bad "image version tests did not complete (exit ${version_rc})"
  fi
fi

# ---- trim export splat binding and dism.exe fallback
if [[ -n "${PWSH_BIN}" ]]; then
  export_rc=0
  "${PWSH_BIN}" -NoLogo -NoProfile -NonInteractive -File "${SCRIPT_DIR}/ps/test-export-trimmed-image.ps1" -Builder "${BUILD_PS1}" -TempDir "${TMP}/export-trim" > "${TMP}/export-trim.log" 2>&1 || export_rc=$?
  export_checks=0
  while IFS= read -r line; do
    case "${line}" in
      '[v12] PASS: '*) ok "${line#\[v12\] PASS: }"; export_checks=$((export_checks + 1)) ;;
      '[v12] FAIL: '*) bad "${line#\[v12\] FAIL: }"; export_checks=$((export_checks + 1)) ;;
      *) printf '%s\n' "${line}" ;;
    esac
  done < "${TMP}/export-trim.log"
  if [[ "${export_checks}" -eq 0 ]] || { [[ "${export_rc}" -ne 0 ]] && ! grep -q '^\[v12\] FAIL:' "${TMP}/export-trim.log"; }; then
    bad "export trim tests did not complete (exit ${export_rc})"
  fi
fi

# ---- path traversal in the drivers path argument (bash and ps treat it as a literal path)
# A '..' component inside the folder cannot be produced by the filesystem; the scanners still
# reject any relative component equal to '..'. Check the source contains that guard.
check "bash: driver scanner rejects '..' path components" grep -q 'path traversal component' "${BUILD_SH}"
check "ps1: driver scanner rejects '..' path components" grep -q 'path traversal component' "${BUILD_PS1}"

# ---- originals untouched
if [[ "$(sha "${OVERLAY_XML}")" == "${SRC_SHA_BEFORE}" ]]; then ok "iso-overlay/autounattend.xml byte-identical before and after"; else bad "iso-overlay/autounattend.xml was modified"; fi
if [[ "$(sha "${TMP}/multi.iso")" == "${MULTI_SHA}" ]]; then ok "source fixture ISO unchanged"; else bad "source fixture ISO modified"; fi

# ---- missing wimlib message (bash)
mkdir -p -- "${TMP}/nocmd"
for t in bash env dirname basename mktemp rm cp find tr awk stat sha256sum 7z python3 mkdir cat grep od chmod mv xorriso genisoimage; do
  p="$(command -v "$t" 2>/dev/null || true)"; [[ -n "$p" ]] && ln -sf "$p" "${TMP}/nocmd/$t"
done
if PATH="${TMP}/nocmd" "${BUILD_SH}" --input "${TMP}/multi.iso" --output "${TMP}/nowim.iso" --edition 'Windows 11 Pro' > "${TMP}/nowim.log" 2>&1; then
  bad "bash: --edition succeeded without wimlib"
else
  check "bash: missing wimlib gives a clear message" grep -q 'need wimlib' "${TMP}/nowim.log"
fi

# ---- parity (static)
if python3 "${SCRIPT_DIR}/check-builder-parity-v12.py"; then ok "builder flag parity"; else bad "builder flag parity"; fi

echo "[v12] RESULT: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
