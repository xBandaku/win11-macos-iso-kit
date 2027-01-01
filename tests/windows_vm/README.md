# Windows VM tests for H3 (safe delete)

These tests need real Windows features: NTFS junctions (mklink /J), file symbolic
links, and scheduled tasks. On Linux they are skipped with the reason
"Windows-only: ... run on the Win11 VM".

## Run on the Windows 11 VM

1. Copy the kit folder to the VM.
2. Install pytest (python -m pip install pytest).
3. From the kit root:

       python -m pytest -q -rs tests/windows_vm

Junctions do not need elevation. The file symbolic link test needs Developer Mode
or elevation; if mklink fails it prints SKIP and passes without checking.

## Tests

| Test | What it checks | Needs handle path (Phase B) |
| --- | --- | --- |
| test_handle_mode_is_active_on_windows | Windows uses the handle-based helper | yes |
| test_junction_as_target_is_removed_only_as_link | junction target removed as link only | no |
| test_junction_as_parent_is_refused | junction above the target refuses the delete | no |
| test_junction_as_child_is_removed_only_as_link | junctions inside the tree removed as links | no |
| test_file_symlink_is_removed_only_as_link | file symlink removed as link only | no |
| test_readonly_file_inside_tree_is_deleted | read-only attribute cleared through the handle | yes |
| test_folder_swapped_for_junction_during_walk_never_escapes | racing loop swaps the folder for a junction, 300 iterations, outside file must survive | yes |
| test_limited_task_failure_does_not_delete_elevated | source check: no result file, no elevated fallback | no |

Tests marked "yes" are also tagged REQUIRES-HANDLE-PATH in the test file.
