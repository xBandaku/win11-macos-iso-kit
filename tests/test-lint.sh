#!/usr/bin/env bash
# Suite 3: Script lint & syntax checks across the entire kit.
# - shellcheck + bash -n on all .sh files
# - PowerShell 7 AST parse ([System.Management.Automation.Language.Parser]::ParseFile) on all .ps1/.psm1
# - python3 -m py_compile on all .py files (compiled into a temp dir so no repo __pycache__ changes)

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
KIT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

PWSH_BIN="$(command -v pwsh 2>/dev/null || true)"
if [[ -z "${PWSH_BIN}" && -x /tmp/pwsh/pwsh ]]; then
  PWSH_BIN="/tmp/pwsh/pwsh"
fi

PY_BIN="${PY_BIN:-/tmp/win11-macos-qa-venv/bin/python}"
if [[ ! -x "${PY_BIN}" ]]; then
  PY_BIN="$(command -v python3)"
fi

PAYLOAD_DIR="$KIT_ROOT"/iso-overlay/sources/\$OEM\$/\$1/Win11MacOS
for required in scripts/lib/Extras.psm1 scripts/Toggle-CmdShortcuts.ps1 scripts/Toggle-HotCorners.ps1 hotcorners/corner_logic.py hotcorners/hotcorners.py; do
  if [[ ! -f "$PAYLOAD_DIR/$required" ]]; then
    echo "FAIL: required desktop extras file missing: $required" >&2
    exit 1
  fi
done

echo "[test-lint] Checking .sh files with bash -n and shellcheck..."
sh_count=0
while IFS= read -r -d '' f; do
  bash -n "${f}"
  shellcheck -x "${f}"
  sh_count=$((sh_count + 1))
done < <(find "${KIT_ROOT}" -type f -name '*.sh' -not -path '*/artifacts/*' -print0 | sort -z)
echo "[test-lint] PASS: ${sh_count} .sh files passed bash -n and shellcheck"

echo "[test-lint] Checking .ps1 and .psm1 files with PowerShell AST parser..."
[[ -n "${PWSH_BIN}" ]] || { echo "FAIL: pwsh not found (checked PATH and /tmp/pwsh/pwsh)" >&2; exit 1; }
# shellcheck disable=SC2016
KIT_ROOT_FOR_PWSH="${KIT_ROOT}" "${PWSH_BIN}" -NoLogo -NoProfile -NonInteractive -Command '
  $ErrorActionPreference = "Stop"
  $root = $env:KIT_ROOT_FOR_PWSH
  $files = Get-ChildItem -Path $root -Recurse -File | Where-Object { $_.Extension -in ".ps1", ".psm1" } | Sort-Object FullName
  $errs = 0
  foreach ($f in $files) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
      foreach ($pe in $parseErrors) {
        Write-Error ("PS AST error in {0}:{1}:{2}: {3}" -f $f.FullName, $pe.Extent.StartLineNumber, $pe.Extent.StartColumnNumber, $pe.Message)
      }
      $errs += $parseErrors.Count
    }
  }
  if ($errs -gt 0) { exit 1 }
  Write-Host ("[test-lint] PASS: {0} PowerShell (.ps1/.psm1) files passed pwsh AST parse" -f $files.Count)
'

echo "[test-lint] Checking .py files with python3 -m py_compile..."
TMP_PYC="$(mktemp -d "${TMPDIR:-/tmp}/win11-pyc.XXXXXX")"
OWNED_TMP_PYC="$TMP_PYC"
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
  for cleanup_dir in "${OWNED_TMP_PYC:-}" ''; do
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
"${PY_BIN}" - "${KIT_ROOT}" "${TMP_PYC}" <<'PY'
import os
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
py_files = sorted(
    p for p in root.rglob('*.py')
    if '__pycache__' not in p.parts and 'artifacts' not in p.relative_to(root).parts
)
env = dict(os.environ, PYTHONPYCACHEPREFIX=sys.argv[2])
env.pop('PYTHONDONTWRITEBYTECODE', None)
subprocess.run([sys.executable, '-m', 'py_compile', *map(str, py_files)], check=True, env=env)
print(f'[test-lint] PASS: {len(py_files)} .py files passed py_compile')
PY
