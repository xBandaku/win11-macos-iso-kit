#!/usr/bin/env bash
# Build a tiny data ISO that carries the test-only baseline answer file as
# /autounattend.xml. The stock Microsoft ISO is not modified.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/fixtures/baseline-autounattend.xml"
OUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --source) SRC="$2"; shift 2 ;;
    *) echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ -n "${OUT}" ]] || { echo "ERROR: --out is required" >&2; exit 1; }
[[ -f "${SRC}" ]] || { echo "ERROR: answer file missing: ${SRC}" >&2; exit 1; }
command -v xorriso >/dev/null || { echo "ERROR: xorriso is required to build the baseline answer ISO" >&2; exit 1; }

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/baseline-answer.XXXXXX")"
OWNED_STAGE="$STAGE"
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
  for cleanup_dir in "${OWNED_STAGE:-}" ''; do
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
cp -- "${SRC}" "${STAGE}/autounattend.xml"
mkdir -p -- "$(dirname -- "${OUT}")"
# Joliet + Rock Ridge so Windows Setup sees the root file name autounattend.xml.
xorriso -as mkisofs -quiet -J -r -V BASELINE_UNATTEND -o "${OUT}" "${STAGE}"
echo "[baseline-answer-iso] wrote ${OUT}"
