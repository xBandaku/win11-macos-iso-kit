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
trap 'rm -rf -- "${STAGE}"' EXIT
cp -- "${SRC}" "${STAGE}/autounattend.xml"
mkdir -p -- "$(dirname -- "${OUT}")"
# Joliet + Rock Ridge so Windows Setup sees the root file name autounattend.xml.
xorriso -as mkisofs -quiet -J -r -V BASELINE_UNATTEND -o "${OUT}" "${STAGE}"
echo "[baseline-answer-iso] wrote ${OUT}"
