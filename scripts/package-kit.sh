#!/usr/bin/env bash
# package-kit.sh - stage Frontend assets into the ISO overlay, validate the kit,
# scan for secrets, write checksums.sha256, and build artifacts/win11-macos-iso-kit.zip.
# See DESIGN.md sections 2 and 7.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

OEM_REL="iso-overlay/sources/\$OEM\$"  # literal $OEM$ directory name
PAYLOAD_REL="${OEM_REL}/\$1/Win11MacOS"
STAGE_ASSETS_REL="${PAYLOAD_REL}/assets"
ZIP_REL="artifacts/win11-macos-iso-kit.zip"
ZIP_SHA_REL="artifacts/win11-macos-iso-kit.zip.sha256"
CHECKSUMS_REL="checksums.sha256"
FIXED_TIME="2026-12-28 00:00:00 UTC"

# Agent Control integrity manifest, written into the Win11MacOS overlay directory.
# One entry per covered item, relative to Win11MacOS/ with forward slashes:
# a directory is walked recursively; a file is listed as-is. Edit this list to change coverage.
# Missing items fail packaging. __pycache__ and *.pyc under the listed directories are deleted
# before manifest generation; anything remaining fails packaging.
AGENT_INTEGRITY_COVERAGE=(
  'agent-control/agent_control' 'agent-control/hud'
  'agent-control/requirements.lock' 'agent-control/build-requirements.lock'
  'agent-control/pip.lock' 'agent-control/config.default.json'
)
AGENT_INTEGRITY_REL="${PAYLOAD_REL}/agent-integrity.sha256"

MODE="build"
STAGE=""

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

log()  { printf '[package-kit] %s\n' "$*"; }
warn() { printf '[package-kit] WARNING: %s\n' "$*" >&2; }
die()  { printf '[package-kit] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: package-kit.sh [options]

Stages assets/ into iso-overlay/sources/$OEM$/$1/Win11MacOS/assets/, checks that every
required kit file exists, scans the kit for secrets, writes checksums.sha256, and builds
artifacts/win11-macos-iso-kit.zip plus artifacts/win11-macos-iso-kit.zip.sha256.

Before generating agent-integrity.sha256, every mode deletes __pycache__ directories and
*.pyc files under the covered directories in AGENT_INTEGRITY_COVERAGE. This includes
--check-only and --dry-run, which are equivalent and already write staged assets and the
manifest. A symlink named __pycache__ or *.pyc, or a symlinked covered directory, stops
the run; symbolic links are never followed by this cleanup.

Options:
      --check-only   Stage assets and run all validation and secret scans, but do not
                     write checksums.sha256 or build the zip
      --dry-run      Same as --check-only
      --no-stage     Do not copy assets/ (validate the overlay as it is)
      --manifest-only
                     Only generate and self-test the Win11MacOS agent-integrity.sha256;
                     do not stage assets, write checksums.sha256 or build the zip
  -h, --help         Show this help
EOF
}

OWNED_PYCACHE_TMP=""
OWNED_STAGE=""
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
  for cleanup_dir in "${OWNED_PYCACHE_TMP:-}" "${OWNED_STAGE:-}"; do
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

# Required files, relative to the kit root. "$OEM$" and "$1" are literal directory names.
required_files() {
  local p="${PAYLOAD_REL}"
  local ac="${p}/agent-control"
  cat <<EOF
DESIGN.md
README.md
LICENSE
NOTICE
LICENSE-THIRD-PARTY.md
iso-overlay/autounattend.xml
${AGENT_INTEGRITY_REL}
${OEM_REL}/\$\$/Setup/Scripts/SetupComplete.cmd
${p}/kit.json
${p}/scripts/FirstLogon-Setup.ps1
${p}/scripts/Apply-MacOSTheme.ps1
${p}/scripts/Invoke-LightDebloat.ps1
${p}/scripts/Switch-ThemeMode.ps1
${p}/scripts/Install-AgentControl.ps1
${p}/scripts/Toggle-AgentControl.ps1
${p}/scripts/Enable-OpenSSH.ps1
${p}/scripts/Start-BrowserDebug.ps1
${p}/scripts/Reset-AgentBrowserProfile.ps1
${p}/scripts/Uninstall-AgentControl.ps1
${p}/scripts/Uninstall-MacOSTheme.ps1
${p}/scripts/lib/Common.psm1
${p}/scripts/lib/Extras.psm1
${p}/scripts/Toggle-CmdShortcuts.ps1
${p}/scripts/Toggle-HotCorners.ps1
${p}/hotcorners/corner_logic.py
${p}/hotcorners/hotcorners.py
${p}/hotcorners/config.json
${ac}/requirements.txt
${ac}/requirements-dev.txt
iso-overlay/sources/\$OEM\$/\$1/Win11MacOS/agent-control/requirements.lock
iso-overlay/sources/\$OEM\$/\$1/Win11MacOS/agent-control/build-requirements.lock
iso-overlay/sources/\$OEM\$/\$1/Win11MacOS/agent-control/pip.lock
${ac}/config.default.json
${ac}/agent_control/__init__.py
${ac}/agent_control/__main__.py
${ac}/agent_control/app.py
${ac}/agent_control/mcp_server.py
${ac}/agent_control/auth.py
${ac}/agent_control/middleware.py
${ac}/agent_control/audit.py
${ac}/agent_control/config.py
${ac}/agent_control/state.py
${ac}/agent_control/notify.py
${ac}/agent_control/webhook.py
${ac}/agent_control/schemas.py
${ac}/agent_control/backends/__init__.py
${ac}/agent_control/backends/protocol.py
${ac}/agent_control/backends/windows.py
${ac}/agent_control/backends/mock.py
${ac}/agent_control/backends/crossfs.py
${ac}/hud/hud_state.py
${ac}/hud/hud_client.py
${ac}/hud/hud_app.py
${p}/assets/wallpapers/macos-wave-light.png
${p}/assets/wallpapers/macos-wave-dark.png
${p}/assets/sounds/chime.wav
${p}/assets/sounds/alert.wav
${p}/assets/sounds/trash-empty.wav
${p}/assets/sounds/shutter.wav
${p}/assets/cursors/manifest.json
${p}/assets/configs/seelen/settings.json
${p}/assets/configs/launcher/Settings.json
${p}/assets/configs/launcher/explorer-plugin-Settings.json
${p}/assets/configs/autodarkmode/config.yaml
${p}/assets/configs/powertoys/settings.json
${p}/assets/configs/powertoys/fancyzones/settings.json
${p}/assets/configs/powertoys/fancyzones/custom-layouts.json
${p}/assets/configs/flameshot/flameshot.ini
${p}/assets/configs/powertoys/keyboardmanager/cmd-shortcuts.json
${p}/assets/configs/micaforeveryone/default.json
${p}/assets/configs/ditto/ditto-settings.json
${p}/assets/configs/imageglass/igconfig.json
scripts/build-iso.sh
scripts/Build-Win11MacOSIso.ps1
scripts/package-kit.sh
scripts/generate-assets.py
EOF
}

# Required directories that must exist and contain at least one file.
required_dirs() {
  cat <<EOF
${PAYLOAD_REL}/assets/icons
${PAYLOAD_REL}/assets/configs/ditto
${PAYLOAD_REL}/assets/configs/micaforeveryone
${PAYLOAD_REL}/assets/configs/imageglass
EOF
}

stage_assets() {
  local src="${KIT_ROOT}/assets"
  local dst="${KIT_ROOT}/${STAGE_ASSETS_REL}"
  if [[ ! -d "${src}" ]]; then
    if [[ -d "${dst}" ]]; then
      warn "top-level assets/ not found; using existing ${STAGE_ASSETS_REL}/"
      return 0
    fi
    die "neither assets/ nor ${STAGE_ASSETS_REL}/ exists"
  fi
  mkdir -p -- "${dst}"
  # Clean mirror: remove previously staged entries, then copy. Idempotent.
  find "${dst}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  cp -R -- "${src}/." "${dst}/"
  find "${dst}" -name '__pycache__' -type d -prune -exec rm -rf -- {} +
  find "${dst}" -type f \( -name '*.pyc' -o -name '.DS_Store' -o -name 'Thumbs.db' \) -delete
  log "Staged assets/ into ${STAGE_ASSETS_REL}/"
}

check_required() {
  local missing=0 f d
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    if [[ ! -f "${KIT_ROOT}/${f}" ]]; then
      printf '  MISSING FILE: %s\n' "${f}" >&2
      missing=$((missing + 1))
    elif [[ ! -s "${KIT_ROOT}/${f}" ]]; then
      printf '  EMPTY FILE:   %s\n' "${f}" >&2
      missing=$((missing + 1))
    fi
  done < <(required_files)
  while IFS= read -r d; do
    [[ -n "${d}" ]] || continue
    if [[ ! -d "${KIT_ROOT}/${d}" ]] || [[ -z "$(find "${KIT_ROOT}/${d}" -type f -print -quit)" ]]; then
      printf '  MISSING OR EMPTY DIRECTORY: %s\n' "${d}" >&2
      missing=$((missing + 1))
    fi
  done < <(required_dirs)
  if [[ "${missing}" -gt 0 ]]; then
    die "${missing} required kit item(s) missing or empty (listed above)"
  fi
  log "All required kit files are present"
}

# Secret scan. Patterns are assembled from pieces so this script does not match itself.
scan_secrets() {
  local root="$1" findings=0 f rel base
  local pk_a='-----BEGIN '
  local pk_b='PRIVATE '
  local pk_c='KEY-----'
  local pk_re="${pk_a}([A-Z0-9]+ )?${pk_b}${pk_c}"
  local putty_re="PuTTY-User-Key-File-[0-9]+:"
  local gh_re='gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}'
  local aws_re='AKIA[0-9A-Z]{16}'
  local slack_re='xox[baprs]-[A-Za-z0-9-]{10,}'
  local google_re='AIza[0-9A-Za-z_-]{35}'
  local openai_re='sk-[A-Za-z0-9]{32,}'
  local bearer_re='[Bb]earer[[:space:]]+[A-Za-z0-9._~+/=-]{24,}'
  local assign_re="(?i)(password|passwd|pwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret)[\"']?[[:space:]]*[:=][[:space:]]*[\"'][^\"'[:space:]]{8,}[\"']"

  while IFS= read -r -d '' f; do
    rel="${f#"${root}"/}"
    base="${rel##*/}"
    case "${base}" in
      .env|.env.*|*.pem|*.pfx|*.p12|id_rsa|id_ed25519|id_ecdsa|*.ppk)
        # Public certificates are fine; private key containers are not.
        if [[ "${base}" == *.pem ]] && ! grep -Eq -- "${pk_re}" "${f}" 2>/dev/null; then
          :
        else
          printf '  SECRET FILE: %s\n' "${rel}" >&2
          findings=$((findings + 1))
          continue
        fi ;;
    esac
    if [[ "${rel}" == *secrets/token || "${base}" == "token" ]]; then
      printf '  TOKEN FILE: %s\n' "${rel}" >&2
      findings=$((findings + 1))
      continue
    fi
    # Text files only.
    if ! grep -Iq . -- "${f}" 2>/dev/null; then continue; fi

    local hit
    for hit in "${pk_re}" "${putty_re}" "${gh_re}" "${aws_re}" "${slack_re}" "${google_re}" "${openai_re}"; do
      if grep -Eq -- "${hit}" "${f}"; then
        printf '  SECRET PATTERN in %s: %s\n' "${rel}" "$(grep -En -- "${hit}" "${f}" | head -n 1 | cut -d: -f1)" >&2
        findings=$((findings + 1))
      fi
    done

    # Literal bearer tokens, ignoring placeholders such as <token>, $TOKEN, {token}.
    local line
    while IFS= read -r line; do
      local tok
      tok="$(printf '%s\n' "${line}" | grep -Eo -- "${bearer_re}" | awk '{print $2}' | head -n 1)"
      [[ -n "${tok}" ]] || continue
      if [[ "${tok}" =~ [0-9] ]] && [[ "${tok}" =~ [A-Za-z] ]] && [[ ! "${tok}" =~ ^(your|example|placeholder|changeme) ]]; then
        printf '  LITERAL BEARER TOKEN in %s\n' "${rel}" >&2
        findings=$((findings + 1))
      fi
    done < <(grep -E -- "${bearer_re}" "${f}" || true)

    if command -v grep >/dev/null 2>&1 && grep -Pq -- "${assign_re}" "${f}" 2>/dev/null; then
      local m val
      while IFS= read -r m; do
        val="$(printf '%s' "${m}" | sed -E "s/.*[:=][[:space:]]*[\"']([^\"']*)[\"'].*/\1/")"
        if [[ "${val}" =~ ^(\<|\$|\{|%|\*) ]] || \
           [[ "$(lower "${val}")" =~ (placeholder|example|changeme|your[_-]|redacted|dummy|sample|xxxx|\*\*\*) ]]; then
          continue
        fi
        printf '  HARDCODED SECRET ASSIGNMENT in %s\n' "${rel}" >&2
        findings=$((findings + 1))
      done < <(grep -Po -- "${assign_re}" "${f}" || true)
    fi
  done < <(find "${root}" -type f -print0)

  if [[ "${findings}" -gt 0 ]]; then
    die "secret scan found ${findings} problem(s); refusing to package"
  fi
  log "Secret scan passed: no private keys, tokens, API keys, or hardcoded passwords"
}

# Files that belong in the kit archive / checksum list.
list_kit_files() {
  local root="$1"
  ( cd -- "${root}" && find . \( -path ./tests/fixtures/real-boot -o -path ./logs -o -name iso-cache -o -name .git -o -name artifacts -o -name __pycache__ -o -name .pytest_cache -o -name .venv -o -name node_modules \) -prune -o \
      -type f ! -iname '*.iso' ! -name '*.iso.sha256' ! -iname '*.wim' ! -iname '*.esd' ! -iname '*.swm' ! -name '*.pyc' ! -name 'wim-dump-*.json' ! -name '.DS_Store' ! -name 'Thumbs.db' \
      ! -name '*.tmp' ! -name '*~' ! -name "${CHECKSUMS_REL}" ! -name '*.zip' -print \
    | sed 's|^\./||' | LC_ALL=C sort )
}

# Delete Python cache directories and files only under the directory entries of
# AGENT_INTEGRITY_COVERAGE. All modes delete, including --check-only and --dry-run,
# because those modes already stage assets and regenerate the manifest.
# A symlink named __pycache__ or *.pyc stops the run before any cache is deleted;
# neither the link nor its target is removed.
PYCACHE_TMP=""
RESOLVED_CACHE_PATH=""

resolve_cache_path() {
  local value
  value="$(realpath -e -- "$1" && printf x)" || die "agent cleanup: cannot resolve path: $1"
  value="${value%x}"
  RESOLVED_CACHE_PATH="${value%$'\n'}"
}

clean_agent_pycache() {
  local base="${KIT_ROOT}/${PAYLOAD_REL}"
  local overlay item tree f resolved name rel count=0
  local -a targets=() owners=() nested=()
  PYCACHE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/package-kit-clean.XXXXXX")" \
    || die "agent cleanup: cannot create temporary directory"
  OWNED_PYCACHE_TMP="$PYCACHE_TMP"

  [[ -d "${base}" ]] || die "agent cleanup: Win11MacOS overlay directory not found: ${PAYLOAD_REL}"
  resolve_cache_path "${base}"
  overlay="${RESOLVED_CACHE_PATH}"
  [[ "${overlay}" == "${base}" ]] \
    || die "agent cleanup: refusing symbolic link in overlay path: ${PAYLOAD_REL}"

  # Validate every covered tree and collect every target before deleting anything.
  for item in "${AGENT_INTEGRITY_COVERAGE[@]}"; do
    [[ -n "${item}" ]] || die "agent cleanup: empty entry in AGENT_INTEGRITY_COVERAGE"
    case "/${item}/" in
      //*|*'..'*) die "agent cleanup: invalid coverage path: ${item}" ;;
    esac
    case "${item}" in
      .|./*|*/./*|*/.|*//*) die "agent cleanup: invalid coverage path: ${item}" ;;
      */) die "agent cleanup: invalid coverage path: ${item}" ;;
    esac
    if [[ -L "${base}/${item}" ]]; then
      die "agent cleanup: refusing symbolic link: ${PAYLOAD_REL}/${item}"
    fi
    if [[ -f "${base}/${item}" ]]; then
      continue
    fi
    [[ -d "${base}/${item}" ]] \
      || die "agent integrity: covered file or directory not found: ${PAYLOAD_REL}/${item}"
    resolve_cache_path "${base}/${item}"
    tree="${RESOLVED_CACHE_PATH}"
    [[ "${tree}" == "${overlay}/"* && "${tree}" == "${base}/${item}" ]] \
      || die "agent cleanup: covered directory is outside the overlay or reached through a symbolic link: ${PAYLOAD_REL}/${item}"
    [[ "${tree##*/}" != "__pycache__" ]] \
      || die "agent cleanup: refusing to remove a covered directory itself: ${item}"

    find -P "${tree}" -xdev -type l \( -name __pycache__ -o -name '*.pyc' \) -print0 \
      > "${PYCACHE_TMP}/links" \
      || die "agent cleanup: could not read covered directory ${item}"
    if [[ -s "${PYCACHE_TMP}/links" ]]; then
      while IFS= read -r -d '' f; do
        printf '  SYMLINK: %s\n' "${f#"${overlay}/"}" >&2
      done < "${PYCACHE_TMP}/links"
      die "agent cleanup: refusing symbolic links named __pycache__ or *.pyc (listed above); remove them manually"
    fi

    find -P "${tree}" -xdev \( \( -type d -name __pycache__ -prune \) -o \( -type f -name '*.pyc' \) \) -print0 \
      > "${PYCACHE_TMP}/targets" \
      || die "agent cleanup: could not read covered directory ${item}"
    while IFS= read -r -d '' f; do
      targets+=("${f}")
      owners+=("${tree}")
    done < "${PYCACHE_TMP}/targets"
  done

  local i=0
  while [[ "${i}" -lt "${#targets[@]}" ]]; do
    f="${targets[${i}]}"
    tree="${owners[${i}]}"
    i=$((i + 1))
    if [[ -L "${f}" ]]; then
      die "agent cleanup: refusing symbolic link: ${f#"${overlay}/"}"
    fi
    [[ -e "${f}" ]] || continue   # already removed through an overlapping coverage entry
    resolve_cache_path "${f}"
    resolved="${RESOLVED_CACHE_PATH}"
    if [[ "${resolved}" != "${overlay}/"* || "${resolved}" != "${tree}/"* || "${resolved}" != "${f}" ]]; then
      die "agent cleanup: refusing unsafe path outside the covered overlay directory: ${f}"
    fi
    name="${resolved##*/}"
    rel="${resolved#"${overlay}/"}"
    if [[ -d "${resolved}" && ! -L "${resolved}" && "${name}" == "__pycache__" ]]; then
      find -P "${resolved}" -xdev -mindepth 1 \( \( -type d -name __pycache__ \) -o \( -type f -name '*.pyc' \) \) -print0 \
        > "${PYCACHE_TMP}/nested" \
        || die "agent cleanup: could not read ${rel}"
      nested=()
      while IFS= read -r -d '' f; do
        nested+=("${f#"${overlay}/"}")
      done < "${PYCACHE_TMP}/nested"
      rm -rf --one-file-system -- "${resolved}" || die "agent cleanup: could not remove ${rel}"
      if [[ -e "${resolved}" || -L "${resolved}" ]]; then
        die "agent cleanup: could not fully remove ${rel}"
      fi
      for f in ${nested[@]+"${nested[@]}"}; do
        log "Removed ${f}"
        count=$((count + 1))
      done
      log "Removed ${rel}"
      count=$((count + 1))
    elif [[ -f "${resolved}" && ! -L "${resolved}" && "${name}" == *.pyc ]]; then
      rm -f -- "${resolved}" || die "agent cleanup: could not remove ${rel}"
      log "Removed ${rel}"
      count=$((count + 1))
    else
      die "agent cleanup: refusing unexpected path: ${rel}"
    fi
  done
  rm -rf -- "${PYCACHE_TMP}"
  PYCACHE_TMP=""
  log "Python cache cleanup: removed ${count} path(s)"
}

# Generate and self-test the manifest that the Agent Control installer verifies on the target.
write_agent_integrity() {
  local base="${KIT_ROOT}/${PAYLOAD_REL}"
  local out="${KIT_ROOT}/${AGENT_INTEGRITY_REL}"
  local item f line path cache hash tmp=""
  local -a files=() found=() check_opts=()
  [[ -d "${base}" ]] || die "agent integrity: Win11MacOS overlay directory not found: ${PAYLOAD_REL}"

  for item in "${AGENT_INTEGRITY_COVERAGE[@]}"; do
    [[ -n "${item}" ]] || die "agent integrity: empty entry in AGENT_INTEGRITY_COVERAGE"
    if [[ -L "${base}/${item}" ]]; then
      die "agent integrity: refusing symbolic link: ${PAYLOAD_REL}/${item}"
    fi
    if [[ -d "${base}/${item}" ]]; then
      cache="$(cd -- "${base}" && find -- "${item}" \( -name __pycache__ -o -name '*.pyc' \) -print)" \
        || die "agent integrity: could not read covered directory ${PAYLOAD_REL}/${item}"
      if [[ -n "${cache}" ]]; then
        printf '%s\n' "${cache}" >&2
        die "agent integrity: remove the __pycache__ directories and .pyc files listed above from ${PAYLOAD_REL}/ (they would ship to the target)"
      fi
      cache="$(cd -- "${base}" && find -- "${item}" ! -type d ! -type f -print)" \
        || die "agent integrity: could not read covered directory ${PAYLOAD_REL}/${item}"
      if [[ -n "${cache}" ]]; then
        printf '%s\n' "${cache}" >&2
        die "agent integrity: covered directory ${PAYLOAD_REL}/${item} contains symbolic links or special files"
      fi
      found=()
      while IFS= read -r -d '' f; do
        found+=("${f}")
      done < <(cd -- "${base}" && find -- "${item}" -type d -name __pycache__ -prune -o -type f ! -name '*.pyc' -print0)
      [[ "${#found[@]}" -gt 0 ]] || die "agent integrity: covered directory is empty: ${PAYLOAD_REL}/${item}"
      files+=("${found[@]}")
    elif [[ -f "${base}/${item}" ]]; then
      case "/${item}" in
        */__pycache__/*|*.pyc) die "agent integrity: covered file is a Python cache file: ${PAYLOAD_REL}/${item}" ;;
      esac
      files+=("${item}")
    else
      die "agent integrity: covered file or directory not found: ${PAYLOAD_REL}/${item}"
    fi
  done
  [[ "${#files[@]}" -gt 0 ]] || die "agent integrity: no files covered"

  for f in "${files[@]}"; do
    case "${f}" in
      /*|*'..'*|*\\*|*[[:cntrl:]]*) die "agent integrity: invalid relative path: ${f}" ;;
    esac
  done

  tmp="${out}.tmp"
  : > "${tmp}" || die "agent integrity: cannot write ${tmp}"
  while IFS= read -r -d '' f; do
    [[ "${f}" == "agent-integrity.sha256" ]] && continue
    hash="$(cd -- "${base}" && sha256sum < "${f}")" || { rm -f -- "${tmp}"; die "agent integrity: could not hash ${f}"; }
    printf '%s  %s\n' "${hash%% *}" "${f}" >> "${tmp}"
  done < <(printf '%s\0' "${files[@]}" | LC_ALL=C sort -z -u)

  chmod 644 -- "${tmp}"
  mv -f -- "${tmp}" "${out}"

  # Self-test: non-empty, expected format, and every checksum matches.
  local re='^[[:xdigit:]]{64}  [^/\\].*$'
  local count=0
  [[ -s "${out}" ]] || die "agent integrity: manifest is empty: ${AGENT_INTEGRITY_REL}"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ ! "${line}" =~ ${re} ]]; then
      die "agent integrity: malformed manifest line in ${AGENT_INTEGRITY_REL}: ${line}"
    fi
    path="${line:66}"
    case "${path}" in
      *'..'*|*\\*|/*|*[[:cntrl:]]*) die "agent integrity: invalid path in manifest line: ${line}" ;;
    esac
    count=$((count + 1))
  done < "${out}"
  if sha256sum --help 2>/dev/null | grep -q -- '--strict'; then
    check_opts=(--strict)
  fi
  ( cd -- "${base}" && sha256sum -c --quiet "${check_opts[@]}" agent-integrity.sha256 ) \
    || die "agent integrity: self-test failed for ${AGENT_INTEGRITY_REL}"
  log "Wrote and verified ${AGENT_INTEGRITY_REL} (${count} files)"
}

write_checksums() {
  local root="$1" f
  local out="${root}/${CHECKSUMS_REL}"
  : > "${out}"
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    ( cd -- "${root}" && sha256sum -- "${f}" ) >> "${out}"
  done < <(list_kit_files "${root}")
  log "Wrote ${CHECKSUMS_REL} ($(wc -l < "${out}" | tr -d ' ') files)"
}

# CI completion hooks are generated only in temporary VM test media.
assert_no_ci_completion_hook() {
  local f abs ci_marker_a ci_marker_b baseline_name baseline_base
  baseline_name='baseline-'
  baseline_name="${baseline_name}autounattend.xml"
  ci_marker_a='WINMACOS_CI_ONLY_'
  ci_marker_a="${ci_marker_a}COMPLETION_HOOK_V1"
  ci_marker_b='WinMacOS-CI-'
  ci_marker_b="${ci_marker_b}Completion"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    abs="${KIT_ROOT}/$f"
    case "$f" in
      iso-overlay/*|assets/*|driver-app/*|scripts/*)
          if grep -aqF -e "$ci_marker_a" -e "$ci_marker_b" -- "$abs"; then
          die "CI-only completion hook found in release payload or builder: $f"
        fi
        ;;
    esac
    case "$(basename -- "$f")" in
      "${ci_marker_b}.ps1"|ci-completion.py)
        [[ "$f" == tests/ci/* ]] || die "CI-only completion file outside tests/ci: $f"
        ;;
    esac
    baseline_base="$(basename -- "$f" | tr '[:upper:]' '[:lower:]')"
    if [[ "$baseline_base" == "$baseline_name" ]]; then
      [[ "$f" == "tests/ci/fixtures/$baseline_name" ]] || die "Test-only baseline answer file outside tests/ci/fixtures: $f"
    fi
  done < <(list_kit_files "$KIT_ROOT")
  python3 "${SCRIPT_DIR:-${KIT_ROOT}/scripts}/check-baseline-release.py" --root "${KIT_ROOT}" || die "Test-only baseline answer file guard failed"
}

build_zip() {
  assert_no_ci_completion_hook
  command -v zip >/dev/null 2>&1 || die "zip is not installed (apt-get install zip)"
  STAGE="$(mktemp -d "${TMPDIR:-/tmp}/win11macos-package.XXXXXX")"
  OWNED_STAGE="$STAGE"
  local stage_kit="${STAGE}/kit"
  mkdir -p -- "${stage_kit}" "${KIT_ROOT}/artifacts"

  local f
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    mkdir -p -- "${stage_kit}/$(dirname -- "${f}")"
    cp -p -- "${KIT_ROOT}/${f}" "${stage_kit}/${f}"
  done < <(list_kit_files "${KIT_ROOT}")
  cp -p -- "${KIT_ROOT}/${CHECKSUMS_REL}" "${stage_kit}/${CHECKSUMS_REL}"

  # Deterministic archive: fixed timestamps, sorted order, no extra attributes.
  find "${stage_kit}" -exec touch -h -d "${FIXED_TIME}" -- {} +
  rm -f -- "${KIT_ROOT}/${ZIP_REL}"
  ( cd -- "${stage_kit}" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | zip -X -q "${KIT_ROOT}/${ZIP_REL}" -@ )
  ( cd -- "${KIT_ROOT}/artifacts" && sha256sum -- "win11-macos-iso-kit.zip" > "win11-macos-iso-kit.zip.sha256" )
  log "Built ${ZIP_REL}"
  log "SHA-256 $(cut -d' ' -f1 "${KIT_ROOT}/${ZIP_SHA_REL}")"

  # Verify archive integrity and that checksums match.
  unzip -tq "${KIT_ROOT}/${ZIP_REL}" >/dev/null || die "zip integrity check failed"
  local vdir="${STAGE}/verify"
  mkdir -p -- "${vdir}"
  unzip -q "${KIT_ROOT}/${ZIP_REL}" -d "${vdir}"
  ( cd -- "${vdir}" && sha256sum -c --quiet -- "${CHECKSUMS_REL}" ) || die "checksums.sha256 does not match zip contents"
  if unzip -Z1 "${KIT_ROOT}/${ZIP_REL}" | grep -Eq '(^|/)(\.git|artifacts)/|\.iso$|secrets/token$'; then
    die "zip contains excluded or sensitive entries"
  fi
  if unzip -Z1 "${KIT_ROOT}/${ZIP_REL}" | grep -Eiq '\.(iso|wim|esd|swm)$|(^|/)tests/fixtures/real-boot(/|$)|(^|/)iso-cache(/|$)|^logs(/|$)|(^|/)wim-dump-[^/]*\.json$'; then
    die "zip contains Windows images, real boot fixtures, ISO cache, or WIM diagnostic logs"
  fi
  log "Zip verified: $(unzip -Z1 "${KIT_ROOT}/${ZIP_REL}" | wc -l | tr -d ' ') entries, checksums match"
}

main() {
  local do_stage=1
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check-only|--dry-run) MODE="check"; shift ;;
      --no-stage) do_stage=0; shift ;;
      --manifest-only) MODE="manifest"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
  done

  cd -- "${KIT_ROOT}"
  if [[ "${MODE}" == "manifest" ]]; then
    clean_agent_pycache
    write_agent_integrity
    log "Manifest-only mode: checksums and zip not written"
    exit 0
  fi
  if [[ "${do_stage}" -eq 1 ]]; then stage_assets; fi
  clean_agent_pycache
  write_agent_integrity
  check_required
  scan_secrets "${KIT_ROOT}"

  if [[ "${MODE}" == "check" ]]; then
    log "Check-only mode: checksums and zip not written"
    exit 0
  fi
  write_checksums "${KIT_ROOT}"
  build_zip
  log "Done"
}

main "$@"
