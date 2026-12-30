"""H3: uninstall deletes must not follow junctions or symbolic links out of their roots."""

from __future__ import annotations

import os
import re

import pytest

from ps_harness import SCRIPTS, run_ps

COMMON = SCRIPTS / "lib" / "Common.psm1"
EXTRAS = SCRIPTS / "lib" / "Extras.psm1"
UNINSTALL = SCRIPTS / "Uninstall-MacOSTheme.ps1"

SAFE = [("lib/Common.psm1", n) for n in (
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem",
    "Test-WinMacOSSafeDeleteHandleMode",
)]

SETUP = r'''
$script:Logs = New-Object System.Collections.ArrayList
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) [void]$script:Logs.Add([string]$Message) }
function Save-Result($Object) {
    [System.IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Object -Depth 10))
}
$qa = $env:QA_TMP
$root = Join-Path $qa 'local/Win11MacOS'
$outside = Join-Path $qa 'outside'
[void][System.IO.Directory]::CreateDirectory($root)
[void][System.IO.Directory]::CreateDirectory($outside)
[System.IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'protected')
[System.IO.File]::WriteAllText((Join-Path $root 'own.txt'), 'kit')
function Link-Dir([string]$Link, [string]$Target) {
    [void][System.IO.Directory]::CreateSymbolicLink($Link, $Target)
}
function Outside-Intact {
    return ([System.IO.File]::Exists((Join-Path $outside 'keep.txt')) -and
            [System.IO.File]::ReadAllText((Join-Path $outside 'keep.txt')) -eq 'protected')
}
function Try-Delete([string]$Path, [string[]]$Roots, [switch]$FileOnly) {
    $err = ''
    try { Remove-WinMacOSSafeItem -Path $Path -Root $Roots -FileOnly:$FileOnly -ErrorAction Stop | Out-Null }
    catch { $err = [string]$_.Exception.Message }
    return $err
}
'''


def run(tmp_path, body, functions=None):
    return run_ps(tmp_path, functions or SAFE, SETUP + body)


def test_plain_tree_inside_root_is_deleted(tmp_path):
    (tmp_path / "local" / "Win11MacOS" / "Cursors" / "sub").mkdir(parents=True)
    (tmp_path / "local" / "Win11MacOS" / "Cursors" / "sub" / "a.cur").write_text("x")
    run(tmp_path, r'''
$err = Try-Delete (Join-Path $root 'Cursors') @($root)
Check ($err -eq '') "Delete failed: $err"
Check (-not [System.IO.Directory]::Exists((Join-Path $root 'Cursors'))) 'Cursor folder was not deleted'
Check ([System.IO.File]::Exists((Join-Path $root 'own.txt'))) 'Sibling file was deleted'
''')


def test_symlink_inside_per_user_folder_is_not_followed(tmp_path):
    cursors = tmp_path / "local" / "Win11MacOS" / "Cursors"
    cursors.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    os.symlink(outside, cursors / "escape", target_is_directory=True)
    os.symlink(outside / "keep.txt", cursors / "file-link")
    run(tmp_path, r'''
$err = Try-Delete (Join-Path $root 'Cursors') @($root)
Check ($err -eq '') "Delete failed: $err"
Check (Outside-Intact) 'Delete followed a symbolic link and removed the outside target'
Check ([System.IO.Directory]::Exists($outside)) 'Outside directory was removed'
Check (-not [System.IO.Directory]::Exists((Join-Path $root 'Cursors'))) 'Cursor folder was not deleted'
''')


def test_junction_like_directory_link_as_target_is_removed_only_as_link(tmp_path):
    local = tmp_path / "local" / "Win11MacOS"
    local.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    # Linux has no junctions; a directory symbolic link is the equivalent reparse point.
    os.symlink(outside, local / "Cursors", target_is_directory=True)
    run(tmp_path, r'''
$link = Join-Path $root 'Cursors'
$err = Try-Delete $link @($root)
Check ($err -eq '') "Delete failed: $err"
Check (Outside-Intact) 'Deleting a directory link removed the outside target contents'
Check (-not (Test-Path -LiteralPath $link)) 'Directory link itself was not removed'
''')


def test_ancestor_link_is_refused(tmp_path):
    local = tmp_path / "local"
    local.mkdir()
    outside = tmp_path / "outside"
    (outside / "Win11MacOS" / "Cursors").mkdir(parents=True)
    (outside / "keep.txt").write_text("protected")
    (outside / "Win11MacOS" / "Cursors" / "a.cur").write_text("x")
    # %LOCALAPPDATA%\Win11MacOS replaced by a link to an outside folder.
    os.symlink(outside / "Win11MacOS", local / "Win11MacOS", target_is_directory=True)
    run(tmp_path, r'''
$err = Try-Delete (Join-Path $root 'Cursors') @((Join-Path $qa 'local'))
Check ($err -like 'Refusing delete*') "Ancestor link was not refused: $err"
Check ([System.IO.File]::Exists((Join-Path $outside 'Win11MacOS/Cursors/a.cur'))) 'Delete followed an ancestor link'
Check (@($script:Logs | Where-Object { $_ -like 'Refusing delete*' }).Count -ge 1) 'Refusal was not logged'
''')


def test_linked_root_is_refused(tmp_path):
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    (tmp_path / "local").mkdir()
    os.symlink(outside, tmp_path / "local" / "Win11MacOS", target_is_directory=True)
    run(tmp_path, r'''
$err = Try-Delete (Join-Path $root 'keep.txt') @($root) -FileOnly
Check ($err -like 'Refusing delete*expected root is a junction*') "Linked root was not refused: $err"
Check (Outside-Intact) 'Delete through a linked root removed the outside file'
''')


def test_dangling_link_inside_tree_is_removed(tmp_path):
    cursors = tmp_path / "local" / "Win11MacOS" / "Cursors"
    cursors.mkdir(parents=True)
    os.symlink(tmp_path / "missing", cursors / "dangling")
    run(tmp_path, r'''
$err = Try-Delete (Join-Path $root 'Cursors') @($root)
Check ($err -eq '') "Delete failed: $err"
Check (-not [System.IO.Directory]::Exists((Join-Path $root 'Cursors'))) 'Folder with dangling link was not deleted'
''')


PREFIX_BODY = r'''
$sibling = Join-Path $qa 'local/Win11MacOS2'
[void][System.IO.Directory]::CreateDirectory($sibling)
[System.IO.File]::WriteAllText((Join-Path $sibling 'keep.txt'), 'protected')
$err = Try-Delete (Join-Path $sibling 'keep.txt') @($root) -FileOnly
Check ($err -like 'Refusing delete*not inside the expected root*') "Prefix sibling was not refused: $err"
Check ([System.IO.File]::Exists((Join-Path $sibling 'keep.txt'))) 'Prefix sibling file was deleted'
$err = Try-Delete $root @($root)
Check ($err -like 'Refusing delete*not inside the expected root*') "Deleting the root itself was not refused: $err"
Check ([System.IO.File]::Exists((Join-Path $root 'own.txt'))) 'Root contents were deleted'
'''


def test_prefix_trick_is_refused(tmp_path):
    run(tmp_path, PREFIX_BODY)


def test_dotdot_escape_is_refused(tmp_path):
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    run(tmp_path, r'''
foreach ($p in @(($root + '/../Win11MacOS/../../outside/keep.txt'), ($root + '/../../outside'), ($root + '/sub/../../../outside/keep.txt'))) {
    $err = Try-Delete $p @($root)
    Check ($err -like 'Refusing delete*not inside the expected root*') "Traversal was not refused for $p : $err"
}
Check (Outside-Intact) 'Traversal delete removed the outside file'
Check ([System.IO.Directory]::Exists($outside)) 'Traversal delete removed the outside directory'
''')


def test_remove_theme_object_uses_safe_delete(tmp_path):
    cursors = tmp_path / "local" / "Win11MacOS" / "Cursors"
    cursors.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    os.symlink(outside, cursors / "escape", target_is_directory=True)
    functions = SAFE + [("lib/Common.psm1", "Get-WinMacOSUserDeleteRoots"),
                        ("lib/Common.psm1", "Get-WinMacOSKitDeleteRoots"),
                        ("Uninstall-MacOSTheme.ps1", "Invoke-ThemeRestore"),
                        ("Uninstall-MacOSTheme.ps1", "Remove-ThemeObject")]
    run(tmp_path, r'''
$logName = 'uninstall.log'
$extrasRestoreFailures = 0
$env:LOCALAPPDATA = Join-Path $qa 'local'
Remove-ThemeObject -Path (Join-Path $env:LOCALAPPDATA 'Win11MacOS/Cursors')
Check (Outside-Intact) 'Remove-ThemeObject followed a link out of the cursor folder'
Check ($extrasRestoreFailures -eq 0) "Remove-ThemeObject reported $extrasRestoreFailures failures"
Check (-not [System.IO.Directory]::Exists((Join-Path $root 'Cursors'))) 'Cursor folder was not deleted'

# A linked kit folder must be refused and counted as a failure.
[System.IO.Directory]::Delete((Join-Path $qa 'local/Win11MacOS'), $true)
Link-Dir (Join-Path $qa 'local/Win11MacOS') $outside
Remove-ThemeObject -Path (Join-Path $env:LOCALAPPDATA 'Win11MacOS/Cursors')
Remove-ThemeObject -Path (Join-Path $env:LOCALAPPDATA 'Win11MacOS/keep.txt') -FileOnly
Check (Outside-Intact) 'Remove-ThemeObject deleted through a linked kit folder'
''', functions)


def _code(path):
    return path.read_text(encoding="utf-8")


def test_no_recursive_remove_item_on_file_system_paths():
    uninstall = _code(UNINSTALL)
    # The only remaining recursive Remove-Item in the uninstall removes a registry key.
    for m in re.finditer(r"Remove-Item\s+-LiteralPath\s+\$Path\s+-Recurse", uninstall):
        before = uninstall[:m.start()]
        assert "if ($isRegistry)" in before[-400:], "Recursive Remove-Item outside the registry branch"
    assert not re.search(r"Remove-Item[^\n]*-Recurse", _code(EXTRAS)), "Extras still deletes recursively with Remove-Item"
    purge = uninstall[uninstall.index("if ($Purge -and $extrasRestoreFailures -gt 0)"):]
    assert "Remove-WinMacOSSafeItem" in purge
    assert "Remove-WinMacOSSafeItem" in _code(COMMON)


def test_per_user_cleanup_runs_limited_and_falls_back_safely():
    uninstall = _code(UNINSTALL)
    assert re.search(r"New-ScheduledTaskPrincipal[^\n]*-RunLevel Limited", uninstall)
    assert "-UserFileCleanup" in uninstall
    assert "Remove-WinMacOSUserFiles" in uninstall
