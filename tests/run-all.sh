#!/usr/bin/env bash
# run-all.sh - Master QA runner for Win11 macOS-Edition ISO Kit (DESIGN.md Section 8).
# Runs all 6 test suites (XML, ISO E2E, Script Lint, Config/Security Policy, Agent Control Functional/Security, Max Stress).
# Supports --passes N (default: 1) to run consecutive determinism passes.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PASSES=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --passes)
      [[ $# -ge 2 ]] || { echo "ERROR: --passes requires a number" >&2; exit 1; }
      PASSES="$2"; shift 2 ;;
    --passes=*)
      PASSES="${1#*=}"; shift ;;
    -h|--help)
      echo "Usage: run-all.sh [--passes N]"
      exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
  esac
done

PY_BIN="${PY_BIN:-/tmp/win11-macos-qa-venv/bin/python}"
PYTEST_BIN="${PYTEST_BIN:-/tmp/win11-macos-qa-venv/bin/pytest}"
if [[ ! -x "${PY_BIN}" ]]; then PY_BIN="$(command -v python3)"; fi
if [[ ! -x "${PYTEST_BIN}" ]]; then PYTEST_BIN="$(command -v pytest)"; fi

export PYTHONDONTWRITEBYTECODE=1
OVERALL=0

run_check() {
  local label="$1" rc
  shift
  rc=0
  "$@" || rc=$?
  if (( rc == 0 )); then
    echo "[run-all] CHECK PASS: $label"
  else
    echo "[run-all] CHECK FAIL: $label (exit $rc)" >&2
    PASS_FAILED=1
    OVERALL=1
    FAILED_CHECKS+=("$label")
  fi
}
for ((pass = 1; pass <= PASSES; pass++)); do
  pass_start="$(date +%s)"
  PASS_FAILED=0
  FAILED_CHECKS=()
  echo "======================================================================"
  echo "[run-all] PASS ${pass}/${PASSES} START"
  echo "======================================================================"

  echo "--- [Pass ${pass}] Suite 1: XML Validation ---"
  run_check "xml" "${PY_BIN}" "${SCRIPT_DIR}/validate-xml.py"

  echo "--- [Pass ${pass}] Suite 2: ISO Repack E2E (standard + --large >4 GiB) ---"
  run_check "iso-e2e" "${SCRIPT_DIR}/test-iso-e2e.sh"

  echo "--- [Pass ${pass}] Suite 3: Script Lint & Syntax (shellcheck, bash -n, pwsh AST, py_compile) ---"
  run_check "lint" "${SCRIPT_DIR}/test-lint.sh"

  echo "--- [Pass ${pass}] Suite 4: Config & Security Policy Validation ---"
  run_check "configs" "${PY_BIN}" "${SCRIPT_DIR}/validate-configs.py"
  run_check "security-policy" "${PY_BIN}" "${SCRIPT_DIR}/check-security-policy.py"
  run_check "desktop-extras" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/desktop_extras"
  run_check "hotcorners" "$PYTEST_BIN" -q -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/hotcorners"
  run_check "asset-mirror-parity" "$PY_BIN" "$SCRIPT_DIR/check-mirror-parity.py"
  run_check "no-windows-images" "$PY_BIN" "$SCRIPT_DIR/ci/check-no-windows-images.py"
  run_check "baseline-answer-file-guard" "$PY_BIN" "$SCRIPT_DIR/ci/check-baseline-answer-file.py"
  run_check "baseline-answer-file-guard-unit" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/ci/test_baseline_answer_file_guard.py"
  run_check "license-inventory-unit" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/ci/test_check_license_inventory.py"
  run_check "make-report-unit" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/ci/test_make_report.py"
  run_check "vm-verdict-unit" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/ci/test_vm_verdict.py"
  run_check "detect-setup-screen-unit" "$PYTEST_BIN" -q -rs -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "$SCRIPT_DIR/ci/test_detect_setup_screen.py"
  run_check "builder-parity-v12" "$PY_BIN" "$SCRIPT_DIR/check-builder-parity-v12.py"
  run_check "drivers-edition-v12" "$SCRIPT_DIR/test-drivers-edition.sh"

  echo "--- [Pass ${pass}] Suite 5: Agent Control Functional + Security + HUD + Zip Package ---"
  run_check "agent-functional" "${PYTEST_BIN}" -q -p no:cacheprovider -o asyncio_default_fixture_loop_scope=function "${SCRIPT_DIR}/agent_control/test_functional_security.py"

  echo "--- [Pass ${pass}] Suite 6: Agent Control Max Stress Test ---"
  run_check "agent-stress" "${PYTEST_BIN}" -q -p no:cacheprovider -s -o asyncio_default_fixture_loop_scope=function "${SCRIPT_DIR}/agent_control/test_stress.py"

  pass_end="$(date +%s)"
  pass_dur=$((pass_end - pass_start))
  if (( PASS_FAILED != 0 )); then
    echo "[run-all] PASS $pass/$PASSES FAILED in ${pass_dur}s; failed checks: ${FAILED_CHECKS[*]}"
  else
    echo "[run-all] PASS ${pass}/${PASSES} COMPLETE in ${pass_dur}s"
  fi
done

if (( OVERALL != 0 )); then
  echo "[run-all] ONE OR MORE CHECKS FAILED"
  exit 1
fi

echo "======================================================================"
echo "[run-all] ALL ${PASSES} PASS(ES) SUCCEEDED"
echo "======================================================================"
