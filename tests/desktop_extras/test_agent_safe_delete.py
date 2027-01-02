"""Agent uninstall and browser-profile reset must stay inside their roots and not follow links."""

from __future__ import annotations

import os
import re
import shutil
from pathlib import Path

import pytest

from ps_harness import SCRIPTS, run_ps

UNINSTALL = "Uninstall-AgentControl.ps1"
RESET = "Reset-AgentBrowserProfile.ps1"

SAFE = [("lib/Common.psm1", n) for n in (
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem",
    "Test-WinMacOSSafeDeleteHandleMode",
)]

EXPECTED = {
    UNINSTALL: [
        ("$secretsDir", "$agentRoot"),
        ("$venvDir", "$agentRoot"),
        ("$profileDir", "$profileRoot"),
        ("$shortcutPath", "$shortcutDeleteRoot"),
        ("$openSshMarker", "$kitRoot"),
        ("$child", "$agentUserParent"),
        ("$agentUserRoot", "$agentUserParent"),
    ],
    RESET: [("$profileDir", "$profileRoot")],
}


@pytest.mark.parametrize("name", [UNINSTALL, RESET])
def test_agent_scripts_have_only_rooted_safe_recursive_deletes(name):
    text = (SCRIPTS / name).read_text(encoding="utf-8")
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    assert not re.search(r"(?i)-Recurse\b", code)
    assert not re.search(r"(?i)::Delete\s*\(", code)
    calls = re.findall(r"Remove-WinMacOSSafeItem\s+-Path\s+(\$\w+)\s+-Root\s+(\$\w+)", code)
    assert calls == EXPECTED[name]
    assert len(re.findall(r"Remove-WinMacOSSafeItem\b", code)) == len(EXPECTED[name])
    assert "$profileRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'" in code
    assert "$profileDir = Join-Path $profileRoot 'browser-profile'" in code
    if name == UNINSTALL:
        assert "$agentRoot = Join-Path $kitRoot 'agent-control'" in code
        assert "$secretsDir = Join-Path $agentRoot 'secrets'" in code
        assert "$venvDir = Join-Path $agentRoot 'venv'" in code


SETUP = r"""
Set-StrictMode -Version Latest
$qa = $env:QA_TMP
$script:Logs = New-Object System.Collections.ArrayList
$script:Calls = New-Object System.Collections.ArrayList
$script:SafeImpl = (Get-Command Remove-WinMacOSSafeItem).ScriptBlock
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) [void]$script:Logs.Add([string]$Message) }
function Remove-WinMacOSSafeItem {
    [CmdletBinding()]
    param([string]$Path, [string[]]$Root, [switch]$FileOnly, [string]$LogName = 'uninstall.log')
    [void]$script:Calls.Add(($Path + '|' + ($Root -join ',')))
    return (& $script:SafeImpl -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName)
}
$script:EscapeRoot = $false
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    if ($script:EscapeRoot -and $ChildPath -in @('secrets', 'venv', 'browser-profile')) {
        $depth = $Path.TrimEnd('/').Split('/').Length - $env:QA_TMP.TrimEnd('/').Split('/').Length
        return [IO.Path]::Combine($Path, ((@('..') * $depth) -join '/'), 'outside')
    }
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$agentRoot = [IO.Path]::Combine($qa, 'kit', 'agent-control')
$logName = 'uninstall.log'
$script:agentRestoreFailures = 0
$PurgeBrowserProfile = $true
$DisableOpenSSH = $false
function Test-AgentUninstallElevated { return $false }
$profileRootExpected = [IO.Path]::Combine($env:LOCALAPPDATA, 'WinMacOS-Agent')

# Run the actual cleanup statements from the script, skipping process and task handling.
function Invoke-KitCleanup([string]$Name) {
    $file = [IO.Path]::Combine($env:QA_SCRIPTS, $Name)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    Check (-not $errors.Count) "Parse error in $Name"
    $selected = New-Object System.Collections.Generic.List[string]
    foreach ($s in $ast.EndBlock.Statements) {
        $t = $s.Extent.Text
        if ($t.Contains('$shortcutTargets')) { continue }
        if ($t -match '^\$(secretsDir|venvDir|profileRoot|profileDir)\s*=') {
            $selected.Add($t)
        } elseif ($t.Contains('Remove-WinMacOSSafeItem') -or
                  ($Name -eq 'Reset-AgentBrowserProfile.ps1' -and $t -match '^New-Item\b')) {
            $selected.Add($t)
        }
    }
    Check ($selected.Count -gt 0) "No cleanup statements found in $Name"
    . ([scriptblock]::Create(($selected -join [Environment]::NewLine)))
}
"""


def prepare(tmp_path):
    agent = tmp_path / "kit" / "agent-control"
    profile_root = tmp_path / "local" / "WinMacOS-Agent"
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "keep.txt").write_text("protected")
    for d in (agent / "secrets", agent / "venv" / "sub", profile_root / "browser-profile" / "sub"):
        d.mkdir(parents=True)
    (agent / "secrets" / "token").write_text("token")
    (agent / "venv" / "sub" / "a.txt").write_text("a")
    (profile_root / "browser-profile" / "sub" / "b.txt").write_text("b")
    (agent / "sibling.txt").write_text("sibling")
    (profile_root / "sibling.txt").write_text("sibling")

    bindir = tmp_path / "bin"
    bindir.mkdir()
    for tool in ("icacls.exe", "attrib.exe"):
        p = bindir / tool
        p.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "' + str(tmp_path / "acl-calls.txt") + '"\nexit 0\n')
        p.chmod(0o755)
    return agent, profile_root / "browser-profile", outside


def run(tmp_path, body):
    path = str(tmp_path / "bin").replace("'", "''")
    prefix = "$env:PATH = '" + path + "' + [IO.Path]::PathSeparator + $env:PATH\n"
    return run_ps(tmp_path, SAFE, prefix + SETUP + body)


posix = pytest.mark.skipif(os.name == "nt", reason="uses POSIX mock permission tools")


@posix
@pytest.mark.parametrize("name", [UNINSTALL, RESET])
def test_cleanup_removes_normal_trees_and_unlinks_nested_links(tmp_path, name):
    agent, profile, outside = prepare(tmp_path)
    for d in (agent / "secrets", agent / "venv", profile):
        os.symlink(outside, d / "escape", target_is_directory=True)
    run(tmp_path, """
Invoke-KitCleanup '@NAME@'
Check ($script:agentRestoreFailures -eq 0) ('Unexpected failures: ' + ($script:Logs -join '; '))
$expected = New-Object System.Collections.ArrayList
if ('@NAME@' -eq 'Uninstall-AgentControl.ps1') {
    [void]$expected.Add([IO.Path]::Combine($agentRoot, 'secrets') + '|' + $agentRoot)
    [void]$expected.Add([IO.Path]::Combine($agentRoot, 'venv') + '|' + $agentRoot)
}
[void]$expected.Add([IO.Path]::Combine($profileRootExpected, 'browser-profile') + '|' + $profileRootExpected)
Check ((@($script:Calls) -join [char]10) -eq (@($expected) -join [char]10)) ('Wrong delete calls: ' + ($script:Calls -join ', '))
""".replace("@NAME@", name))
    assert not profile.is_symlink()
    if name == RESET:
        assert profile.is_dir() and list(profile.iterdir()) == []
        assert (agent / "secrets" / "token").exists()
    else:
        assert not profile.exists()
        assert not (agent / "secrets").exists()
        assert not (agent / "venv").exists()
        calls = (tmp_path / "acl-calls.txt").read_text()
        assert "/T" not in calls.split()
    assert (outside / "keep.txt").read_text() == "protected"
    assert (agent / "sibling.txt").exists()
    assert (profile.parent / "sibling.txt").exists()


REFUSAL = r"""
$threw = $false
try { Invoke-KitCleanup '@NAME@' } catch { $threw = $true }
if ('@NAME@' -eq 'Reset-AgentBrowserProfile.ps1') {
    Check $threw 'Reset did not fail on an unsafe path'
} else {
    Check ($script:agentRestoreFailures -eq 3) ('Expected 3 failures, got ' + $script:agentRestoreFailures)
}
"""


@posix
@pytest.mark.parametrize("name", [UNINSTALL, RESET])
def test_linked_root_is_refused(tmp_path, name):
    agent, profile, outside = prepare(tmp_path)
    (outside / "browser-profile").mkdir()
    (outside / "browser-profile" / "keep.txt").write_text("protected")
    shutil.rmtree(profile.parent)
    os.symlink(outside, profile.parent, target_is_directory=True)
    if name == UNINSTALL:
        for n in ("secrets", "venv"):
            (outside / n).mkdir()
            (outside / n / "token").write_text("protected")
        shutil.rmtree(agent)
        os.symlink(outside, agent, target_is_directory=True)
    run(tmp_path, REFUSAL.replace("@NAME@", name))
    assert (outside / "keep.txt").read_text() == "protected"
    assert (outside / "browser-profile" / "keep.txt").read_text() == "protected"
    if name == UNINSTALL:
        assert (outside / "secrets" / "token").read_text() == "protected"
        assert (outside / "venv" / "token").read_text() == "protected"
    assert not (tmp_path / "acl-calls.txt").exists()


@posix
@pytest.mark.parametrize("name", [UNINSTALL, RESET])
def test_linked_target_is_removed_without_following_it(tmp_path, name):
    agent, profile, outside = prepare(tmp_path)
    targets = [profile] if name == RESET else [agent / "secrets", agent / "venv", profile]
    for t in targets:
        shutil.rmtree(t)
        os.symlink(outside, t, target_is_directory=True)
    run(tmp_path, """
Invoke-KitCleanup '@NAME@'
Check ($script:agentRestoreFailures -eq 0) ('Unexpected failures: ' + ($script:Logs -join '; '))
""".replace("@NAME@", name))
    for t in targets:
        assert not t.is_symlink()
    assert (outside / "keep.txt").read_text() == "protected"
    assert not (tmp_path / "acl-calls.txt").exists()


@posix
@pytest.mark.parametrize("name", [UNINSTALL, RESET])
def test_path_outside_root_is_refused(tmp_path, name):
    agent, profile, outside = prepare(tmp_path)
    run(tmp_path, "$script:EscapeRoot = $true\n" + REFUSAL.replace("@NAME@", name))
    assert (outside / "keep.txt").read_text() == "protected"
    assert not (tmp_path / "acl-calls.txt").exists()



@pytest.mark.parametrize("mode", ["elevated", "unknown", "standard", "standard-missing-profile"])
def test_reset_browser_profile_refuses_elevation_before_any_change(tmp_path, mode):
    import subprocess

    if mode == "unknown" and os.name == "nt":
        pytest.skip("uses Linux to exercise failed Windows elevation detection")

    pwsh = shutil.which("pwsh") or "/tmp/pwsh/pwsh"
    _, profile, outside = prepare(tmp_path)
    if mode == "standard-missing-profile":
        shutil.rmtree(profile)

    scripts = tmp_path / "scripts"
    (scripts / "lib").mkdir(parents=True)
    source = (SCRIPTS / RESET).read_text(encoding="utf-8-sig")
    if mode != "unknown":
        start = source.index("function Test-AgentBrowserResetElevated {")
        end = source.index("if (Test-AgentBrowserResetElevated) {")
        value = "$true" if mode == "elevated" else "$false"
        source = source[:start] + "function Test-AgentBrowserResetElevated { return " + value + " }\n\n" + source[end:]
    script = scripts / RESET

    # Extract the real safe-delete implementation into a module for the copied script.
    module = scripts / "lib" / "Common.psm1"
    run_ps(tmp_path, SAFE, r"""
$parts = New-Object System.Collections.Generic.List[string]
$definitions = Get-Content -LiteralPath $env:QA_DEFS -Raw | ConvertFrom-Json
foreach ($d in @($definitions)) {
    $tokens=$null; $errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile([IO.Path]::Combine($env:QA_SCRIPTS,[string]$d[0]),[ref]$tokens,[ref]$errors)
    $name=[string]$d[1]
    $fn=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    Check ($fn.Count -eq 1) ('Missing function ' + $name)
    $parts.Add($fn[0].Extent.Text)
}
$parts.Add(@'
[IO.File]::AppendAllText($env:QA_EVENTS, "import" + [Environment]::NewLine)
function Record-TestEvent([string]$Event) {
    [IO.File]::AppendAllText($env:QA_EVENTS, $Event + [Environment]::NewLine)
}
function Write-WinMacOSLog { [CmdletBinding()] param($Message,$Level,$LogName) Record-TestEvent ('log:' + $Message) }
function Get-CimInstance {
    [CmdletBinding()] param([Parameter(Position=0)]$ClassName)
    Record-TestEvent 'processes'
    [PSCustomObject]@{ProcessId=999999; CommandLine='browser WinMacOS-Agent\browser-profile'; ExecutablePath='C:\Browser\browser.exe'; CreationDate=[datetime]'2026-01-01'}
}
function Stop-Process { [CmdletBinding()] param($Id,[switch]$Force) Record-TestEvent 'unexpected-stop-process-by-id' }
function Stop-WinMacOSVerifiedProcess {
    [CmdletBinding()] param([int]$ProcessId,[string]$ExpectedPath,[object]$ExpectedStartTime)
    if ($ProcessId -eq 999999 -and $ExpectedPath -eq 'C:\Browser\browser.exe' -and $ExpectedStartTime -eq [datetime]'2026-01-01') {
        Record-TestEvent 'stop-process'
    } else {
        Record-TestEvent 'unexpected-unverified-stop'
    }
}
function Start-Sleep { [CmdletBinding()] param($Milliseconds) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
Export-ModuleMember -Function @(
    'Write-WinMacOSLog','Get-CimInstance','Stop-Process','Stop-WinMacOSVerifiedProcess','Start-Sleep',
    'Remove-WinMacOSSafeItem','Join-Path'
)
'@)
[IO.File]::WriteAllText([IO.Path]::Combine($env:QA_TMP,'scripts','lib','Common.psm1'), ($parts -join [Environment]::NewLine))
""")
    # The copied script uses a Windows separator when loading its module.
    script.write_text(source.replace("'lib\\Common.psm1'", "'lib/Common.psm1'"), encoding="utf-8")

    events = tmp_path / "events.txt"

    def snapshot():
        base = tmp_path / "local"
        return sorted(
            (str(p.relative_to(base)), "dir" if p.is_dir() else p.read_text(encoding="utf-8"))
            for p in base.rglob("*")
        )

    before = snapshot()
    env = dict(os.environ, LOCALAPPDATA=str(tmp_path / "local"),
               APPDATA=str(tmp_path / "roaming"), QA_EVENTS=str(events),
               QA_TMP=str(tmp_path))
    proc = subprocess.run(
        [pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", str(script)],
        capture_output=True, text=True, env=env, timeout=60,
    )
    output = proc.stdout + proc.stderr
    recorded = events.read_text(encoding="utf-8").splitlines() if events.exists() else []

    if mode in ("elevated", "unknown"):
        assert proc.returncode != 0, output
        assert "normal (non-admin) PowerShell window" in output, output
        assert "No changes were made" in output, output
        assert recorded == [], recorded
        assert snapshot() == before
        assert (profile / "sub" / "b.txt").read_text() == "b"
    else:
        assert proc.returncode == 0, output
        assert profile.is_dir() and list(profile.iterdir()) == []
        assert "import" in recorded
        assert "stop-process" in recorded
        assert any("wiped and recreated cleanly" in e for e in recorded)
        assert "normal (non-admin) PowerShell window" not in output
    assert (profile.parent / "sibling.txt").read_text() == "sibling"
    assert (outside / "keep.txt").read_text() == "protected"



@pytest.mark.parametrize("mode", ["elevated", "unknown", "standard", "standard-missing", "linked-start-menu"])
def test_uninstall_agent_shortcuts_respect_elevation(tmp_path, mode):
    if mode in ("unknown", "linked-start-menu") and os.name == "nt":
        pytest.skip("uses Linux elevation detection or symbolic links")

    fixture = tmp_path / "shortcut-fixture"
    fixture.mkdir()
    desktop = fixture / "Desktop"
    programs = fixture / "Start Menu" / "Programs"
    start = programs / "Win11 macOS"
    outside = fixture / "outside"
    for d in (desktop, start, outside):
        d.mkdir(parents=True, exist_ok=True)
    names = ["Toggle Agent Control.lnk", "Start Agent Browser Debug.lnk", "Reset Agent Browser Profile.lnk"]
    for d in (desktop, start, outside):
        (d / "keep.lnk").write_text("keep")
        for name in names:
            (d / name).write_text("shortcut")
    for d in (desktop, start, outside):
        assert d.is_dir()
        for name in names:
            assert (d / name).is_file()
    if mode == "standard-missing":
        for d in (desktop, start):
            for name in names:
                (d / name).unlink()
    if mode == "linked-start-menu":
        shutil.rmtree(start)
        os.symlink(outside, start, target_is_directory=True)
    if mode == "standard":
        (desktop / names[0]).unlink()
        os.symlink(outside / "missing", desktop / names[0])

    source = (SCRIPTS / UNINSTALL).read_text(encoding="utf-8")
    begin = source.index("$desktopPath = [Environment]::GetFolderPath('Desktop')")
    end = source.index("if ($DisableOpenSSH) {", begin)
    block = source[begin:end]
    assert block.count("[Environment]::GetFolderPath('Desktop')") == 1
    assert block.count("[Environment]::GetFolderPath('Programs')") == 1
    block = block.replace("[Environment]::GetFolderPath('Desktop')", "[IO.Path]::Combine($env:QA_TMP, '@FIXTURE@', 'Desktop')")
    block = block.replace("[Environment]::GetFolderPath('Programs')", "[IO.Path]::Combine($env:QA_TMP, '@FIXTURE@', 'Start Menu', 'Programs')")
    block = block.replace('@FIXTURE@', fixture.name)
    (tmp_path / "shortcuts.ps1").write_text(block, encoding="utf-8")

    body = r"""
Set-StrictMode -Version Latest
$logName='test.log'
$script:agentRestoreFailures=0
$script:Calls=New-Object System.Collections.ArrayList
$script:RealDelete=(Get-Command Remove-WinMacOSSafeItem).ScriptBlock
function Write-WinMacOSLog { [CmdletBinding()] param($Message,$Level,$LogName) }
function Remove-WinMacOSSafeItem {
 [CmdletBinding()] param([string]$Path,[string[]]$Root,[switch]$FileOnly,[string]$LogName)
 [void]$script:Calls.Add(($Path+'|'+($Root -join ',')+'|'+[bool]$FileOnly))
 & $script:RealDelete -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName
}
"""
    funcs = list(SAFE)
    if mode == "unknown":
        funcs.append((UNINSTALL, "Test-AgentUninstallElevated"))
    else:
        body += "function Test-AgentUninstallElevated { return $" + ("true" if mode == "elevated" else "false") + " }\n"
    body += r"""
$code=[IO.File]::ReadAllText([IO.Path]::Combine($env:QA_TMP,'shortcuts.ps1'))
$printed=@(. ([scriptblock]::Create($code)) 6>&1 | ForEach-Object { [string]$_ })
$result=@{calls=@($script:Calls.ToArray()); printed=@($printed); failures=$script:agentRestoreFailures}
[IO.File]::WriteAllText($env:QA_RESULT,(ConvertTo-Json -InputObject $result -Depth 5))
"""
    result = run_ps(tmp_path, funcs, body)
    expected = {desktop / n for n in names} | {start / n for n in names}

    assert (desktop / "keep.lnk").exists()
    assert (start / "keep.lnk").exists()
    if mode in ("elevated", "unknown"):
        assert result["calls"] == []
        assert result["failures"] == 0
        assert any("Remove the following files yourself" in line for line in result["printed"])
        for p in expected:
            assert p.exists()
            assert str(p) in result["printed"]
    elif mode == "standard-missing":
        assert result["calls"] == []
        assert result["failures"] == 0
    elif mode == "linked-start-menu":
        assert result["failures"] == 3, result
        for name in names:
            assert not (desktop / name).exists()
            assert (outside / name).read_text() == "shortcut"
    else:
        assert result["failures"] == 0, result
        for p in expected:
            assert not p.exists() and not p.is_symlink()
        wanted = {str(desktop / n) + "|" + str(desktop) + "|True" for n in names}
        wanted |= {str(start / n) + "|" + str(programs) + "|True" for n in names}
        assert set(result["calls"]) == wanted
        for name in names:
            assert (outside / name).read_text() == "shortcut"
