"""Verify hash-locked Agent Control dependency installation and license credits."""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

_POLICY_PATH = Path(__file__).resolve().parents[1] / "check-security-policy.py"
_spec = importlib.util.spec_from_file_location("winmacos_security_policy", _POLICY_PATH)
_policy = importlib.util.module_from_spec(_spec)
_previous = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    _spec.loader.exec_module(_policy)
finally:
    sys.dont_write_bytecode = _previous

norm = _policy._lock_norm
parse_lock = _policy._lock_parse_lock
load = _policy._lock_load
direct_requirements = _policy._lock_direct_requirements
pip_calls = _policy._lock_pip_calls
test_lock_files_are_fully_pinned_and_targeted = _policy.lockcheck_lock_files_are_fully_pinned_and_targeted
test_lock_parser_rejects_unlocked_lines = _policy.lockcheck_lock_parser_rejects_unlocked_lines
test_installer_uses_hashed_locks_and_fails_closed = _policy.lockcheck_installer_uses_hashed_locks_and_fails_closed
test_pip_upgrade_is_pinned_or_absent = _policy.lockcheck_pip_upgrade_is_pinned_or_absent
same_name = _policy._lock_same_name
test_every_locked_package_has_license_credit = _policy.lockcheck_every_locked_package_has_license_credit
test_installer_recreates_fresh_venv = _policy.lockcheck_installer_recreates_fresh_venv
test_pip_installs_disable_cache = _policy.lockcheck_pip_installs_disable_cache
test_pip_is_isolated = _policy.lockcheck_pip_is_isolated
test_python_version_is_verified = _policy.lockcheck_python_version_is_verified
test_tasks_disabled_until_success = _policy.lockcheck_tasks_disabled_until_success
test_processes_match_executable_paths = _policy.lockcheck_processes_match_executable_paths
test_winget_python_is_pinned = _policy.lockcheck_winget_python_is_pinned
test_failed_install_blocks_enabling = _policy.lockcheck_failed_install_blocks_enabling
test_kit_acl_hardening = _policy.lockcheck_kit_acl_hardening
test_hklm_python_and_authenticode = _policy.lockcheck_hklm_python_and_authenticode

test_round6_backup_restore_and_user_data = _policy.lockcheck_round6_backup_restore_and_user_data
