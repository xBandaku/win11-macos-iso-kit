"""Behavioral checks for kit ACL snapshots, HKLM Python selection, and config migration."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from ps_harness import run_ps

COMMON = "lib/Common.psm1"
EXTRAS = "lib/Extras.psm1"

pytestmark = pytest.mark.skipif(os.name == "nt", reason="uses Linux harness mocks")


def test_acl_snapshot_apply_recheck_and_restore(tmp_path, monkeypatch):
    monkeypatch.setenv("WINMACOS_TEST_WINDOWS", "1")
    kit = tmp_path / "kit"
    agent = kit / "agent-control"
    (agent / "secrets").mkdir(parents=True)
    (agent / "secrets" / "token").write_text("token")
    (kit / "logs").mkdir()
    (kit / "state").mkdir()
    (kit / "backup").mkdir()
    body = r'''
$ErrorActionPreference = 'Stop'
$env:WINMACOS_TEST_WINDOWS = '1'
$script:KitRoot = Join-Path $env:QA_TMP 'kit'
$script:BackupDir = Join-Path $script:KitRoot 'backup'
$script:StateDir = Join-Path $script:KitRoot 'state'
$script:LogDir = Join-Path $script:KitRoot 'logs'
$script:WinMacOSTrustedOwnerSids = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$script:Acl = @{}
$script:Events = New-Object System.Collections.ArrayList

function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) [void]$script:Events.Add([string]$Message) }
function Protect-WinMacOSBackupDirectory { [void]$script:Events.Add('protect-backup') }
function Protect-WinMacOSAclSnapshotFile {
    [void]$script:Events.Add('protect-snapshot')
    $snapshot = Join-Path $script:BackupDir 'acl-snapshot.json'
    $script:Acl[$snapshot] = New-FakeAcl 'S-1-5-32-544' 'SNAPSHOT' $true $false
}
function Initialize-WinMacOSDirectories { }

function New-WinMacOSSidObject { param([string]$Sid) [pscustomobject]@{ Value = $Sid } }
function New-WinMacOSDirectorySecurityObject { New-FakeAcl 'S-1-5-32-545' 'NEW' $false $true }
function New-WinMacOSFileSecurityObject { New-FakeAcl 'S-1-5-32-545' 'NEW' $false $true }
function New-WinMacOSAccessRuleObject { param($Sid, $Rights, $Inheritance, $Propagation, $Type) [pscustomobject]@{ Sid = $Sid } }

function New-FakeAcl([string]$Owner, [string]$Sddl, [bool]$Protected, [bool]$UsersWrite) {
    $acl = [pscustomobject]@{
        OwnerSid = $Owner
        SddlText = $Sddl
        AreAccessRulesProtected = $Protected
        UsersWrite = $UsersWrite
    }
    $acl | Add-Member ScriptMethod GetOwner { param($t) [pscustomobject]@{ Value = $this.OwnerSid } }
    $acl | Add-Member ScriptMethod GetSecurityDescriptorSddlForm { param($sections) $this.SddlText }
    $acl | Add-Member ScriptMethod SetSecurityDescriptorSddlForm { param($sddl) $this.SddlText = [string]$sddl }
    $acl | Add-Member ScriptMethod SetAccessRuleProtection { param($protected, $preserve) $this.AreAccessRulesProtected = [bool]$protected }
    $acl | Add-Member ScriptMethod SetOwner { param($sid) $this.OwnerSid = [string]$sid.Value }
    $acl | Add-Member ScriptMethod AddAccessRule { param($rule) }
    $acl | Add-Member ScriptMethod GetAccessRules {
        param($explicit, $inherited, $type)
        if ($this.UsersWrite) {
            return @([pscustomobject]@{
                AccessControlType = [System.Security.AccessControl.AccessControlType]::Allow
                PropagationFlags = [System.Security.AccessControl.PropagationFlags]::None
                IdentityReference = [pscustomobject]@{ Value = 'S-1-5-32-545' }
                FileSystemRights = [System.Security.AccessControl.FileSystemRights]::Modify
            })
        }
        return @()
    }
    return $acl
}

foreach ($path in @(
    $script:KitRoot,
    (Join-Path $script:KitRoot 'agent-control'),
    (Join-Path $script:KitRoot 'logs'),
    (Join-Path $script:KitRoot 'state'),
    (Join-Path $script:KitRoot 'backup'),
    (Join-Path $script:KitRoot 'agent-control/secrets'),
    (Join-Path $script:KitRoot 'agent-control/secrets/token')
)) {
    $script:Acl[$path] = New-FakeAcl 'S-1-5-32-545' ('ORIGINAL:' + $path) $false $true
}

function Get-Acl {
    param([string]$LiteralPath)
    if (-not $script:Acl.ContainsKey($LiteralPath)) {
        $script:Acl[$LiteralPath] = New-FakeAcl 'S-1-5-32-545' ('ORIGINAL:' + $LiteralPath) $false $true
    }
    return $script:Acl[$LiteralPath]
}
function Set-Acl {
    param([string]$LiteralPath, $AclObject)
    [void]$script:Events.Add('set:' + $LiteralPath)
    if ($AclObject.SddlText -eq 'NEW') {
        $AclObject.UsersWrite = $false
        $AclObject.SddlText = 'HARDENED:' + $LiteralPath
    }
    $script:Acl[$LiteralPath] = $AclObject
}

Protect-WinMacOSKitAcl -LogName 'test.log'
$snapshot = Join-Path $script:BackupDir 'acl-snapshot.json'
$first = [IO.File]::ReadAllText($snapshot)
$kitAcl = Get-Acl -LiteralPath $script:KitRoot
$agentPath = Join-Path $script:KitRoot 'agent-control'
$agentAcl = Get-Acl -LiteralPath $agentPath
$secretsAcl = Get-Acl -LiteralPath (Join-Path $agentPath 'secrets')
Protect-WinMacOSKitAcl -LogName 'test.log'
$second = [IO.File]::ReadAllText($snapshot)
$recheck = 'ok'
try { Assert-WinMacOSKitAcl -LogName 'test.log' } catch { $recheck = $_.Exception.Message }
$agentAcl = Get-Acl -LiteralPath $agentPath
$agentAcl.UsersWrite = $true
$drift = 'none'
try { Assert-WinMacOSKitAcl -LogName 'test.log' } catch { $drift = $_.Exception.Message }
$agentAcl.UsersWrite = $false
Restore-WinMacOSAclSnapshot -LogName 'test.log'
$restoredKit = (Get-Acl -LiteralPath $script:KitRoot).SddlText
$restoredSecrets = (Get-Acl -LiteralPath (Join-Path $agentPath 'secrets')).SddlText
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{
    snapshotExists = [IO.File]::Exists($snapshot)
    snapshotPreserved = ($first -eq $second)
    kitOwner = $kitAcl.OwnerSid
    kitProtected = [bool]$kitAcl.AreAccessRulesProtected
    agentOwner = $agentAcl.OwnerSid
    secretsSddl = $secretsAcl.SddlText
    recheck = $recheck
    drift = $drift
    restoredKit = $restoredKit
    restoredSecrets = $restoredSecrets
    snapshotHasOriginal = $first.Contains('ORIGINAL:')
}))
'''
    result = run_ps(tmp_path, [(COMMON, n) for n in (
        "Test-WinMacOSIsWindows", "New-WinMacOSSidObject", "New-WinMacOSDirectorySecurityObject",
        "New-WinMacOSFileSecurityObject", "New-WinMacOSAccessRuleObject", "Get-WinMacOSAclSnapshotPath", "Get-WinMacOSPathAclRecord",
        "Test-WinMacOSSecretsPath", "Get-WinMacOSAclTargets", "Save-WinMacOSAclSnapshot", "Set-WinMacOSDirectoryAcl",
        "Reset-WinMacOSInheritedAcl", "Protect-WinMacOSKitAcl", "Test-WinMacOSAclHasUsersWrite",
        "Assert-WinMacOSKitAcl", "Restore-WinMacOSAclSnapshot", "Assert-WinMacOSAdminOnlyAcl", "Assert-WinMacOSRestoreParentChain", "Resolve-WinMacOSRestorePath",
    )], body)
    assert result["snapshotExists"]
    assert result["snapshotPreserved"]
    assert result["snapshotHasOriginal"]
    assert result["kitOwner"] == "S-1-5-32-544"
    assert result["agentOwner"] == "S-1-5-32-544"
    assert result["kitProtected"] is True
    assert result["secretsSddl"].startswith("ORIGINAL:")
    assert result["recheck"] == "ok"
    assert "writable" in result["drift"]
    assert result["restoredKit"].startswith("ORIGINAL:")
    assert result["restoredSecrets"].startswith("ORIGINAL:")


def test_hotcorners_config_migrates_once_without_following_links(tmp_path):
    kit = tmp_path / "kit"
    hot = kit / "hotcorners"
    hot.mkdir(parents=True)
    (hot / "config.json").write_text('{"enabled": true}')
    local = tmp_path / "local"
    local.mkdir()
    body = r'''
$script:Root = Join-Path $env:QA_TMP 'kit'
$env:LOCALAPPDATA = Join-Path $env:QA_TMP 'local'
function Write-XLog { param($Message, $Level='INFO') }
function Test-XAdmin { return $false }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$dest = Sync-XHotUserConfig
$again = Sync-XHotUserConfig
$text = [IO.File]::ReadAllText($dest)
[IO.File]::WriteAllText($dest, '{"enabled": false}')
$kept = Sync-XHotUserConfig
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{
    dest = $dest
    same = ($dest -eq $again)
    migrated = $text
    kept = [IO.File]::ReadAllText($kept)
}))
'''
    result = run_ps(tmp_path, [(EXTRAS, n) for n in (
        "Get-XHotUserConfigPath", "Test-XHotPathIsLink", "Test-XHotUserPathChain", "Sync-XHotUserConfig", "Write-XJson"
    )], body)
    assert result["same"] is True
    assert result["dest"].endswith("WinMacOS-Agent/hotcorners/config.json")
    assert '"enabled": true' in result["migrated"]
    assert '"enabled": false' in result["kept"]

    linked = tmp_path / "linked"
    linked.mkdir()
    outside = tmp_path / "outside.json"
    outside.write_text('{"enabled": true}')
    source = linked / "kit" / "hotcorners"
    source.mkdir(parents=True)
    (source / "config.json").symlink_to(outside)
    body2 = body.replace("Join-Path $env:QA_TMP 'kit'", "Join-Path $env:QA_TMP 'linked/kit'")
    failed = False
    try:
        run_ps(linked, [(EXTRAS, n) for n in (
            "Get-XHotUserConfigPath", "Test-XHotPathIsLink", "Test-XHotUserPathChain", "Sync-XHotUserConfig", "Write-XJson"
        )], body2)
    except AssertionError as exc:
        failed = "linked" in str(exc)
    assert failed
    assert not (local / "WinMacOS-Agent" / "hotcorners" / "config.json").read_text().startswith("changed")


def test_audit_default_moves_legacy_kit_log(tmp_path, monkeypatch):
    import sys
    sys.path.insert(0, str(Path("/workspace/win11-macos-iso/iso-overlay/sources/$OEM$/$1/Win11MacOS/agent-control")))
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "local"))
    from agent_control.config import resolve_audit_log_path
    expected = str(tmp_path / "local" / "WinMacOS-Agent" / "audit" / "agent-audit.jsonl")
    assert resolve_audit_log_path(r"C:\Win11MacOS\logs\agent-audit.jsonl") == expected
    assert resolve_audit_log_path("") == expected
    custom = str(tmp_path / "custom-audit.jsonl")
    assert resolve_audit_log_path(custom) == custom
