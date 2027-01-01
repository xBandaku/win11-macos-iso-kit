"""Round 6 behavioral checks for ACL restore validation, integrity, and limited user data."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from ps_harness import run_ps

COMMON = "lib/Common.psm1"
EXTRAS = "lib/Extras.psm1"

pytestmark = pytest.mark.skipif(os.name == "nt", reason="uses Linux harness mocks")


def test_restore_rejects_outside_dotdot_and_untrusted_snapshot(tmp_path):
    kit = tmp_path / "kit"
    backup = kit / "backup"
    backup.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    body = r'''
$ErrorActionPreference = 'Stop'
$env:WINMACOS_TEST_WINDOWS = '1'
$script:KitRoot = Join-Path $env:QA_TMP 'kit'
$script:BackupDir = Join-Path $script:KitRoot 'backup'
$script:WinMacOSTrustedOwnerSids = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$script:Owner = 'S-1-5-32-544'
$script:UsersWrite = $false
$script:Applied = New-Object System.Collections.ArrayList
function Get-Acl {
    param([string]$LiteralPath)
    $acl = [pscustomobject]@{ OwnerSid = $script:Owner; UsersWrite = $script:UsersWrite }
    $acl | Add-Member ScriptMethod GetOwner { param($t) [pscustomobject]@{ Value = $this.OwnerSid } }
    $acl | Add-Member ScriptMethod GetAccessRules {
        param($explicit, $inherited, $type)
        if ($this.UsersWrite) {
            return @([pscustomobject]@{
                AccessControlType = [System.Security.AccessControl.AccessControlType]::Allow
                IdentityReference = [pscustomobject]@{ Value = 'S-1-5-32-545' }
                FileSystemRights = [System.Security.AccessControl.FileSystemRights]::Modify
            })
        }
        return @()
    }
    $acl | Add-Member ScriptMethod SetSecurityDescriptorSddlForm { param($sddl) }
    return $acl
}
function Set-Acl { param([string]$LiteralPath, $AclObject) [void]$script:Applied.Add($LiteralPath) }
$snapshot = Join-Path $script:BackupDir 'acl-snapshot.json'
$outside = Join-Path $env:QA_TMP 'outside'
[IO.File]::WriteAllText($snapshot, ('{"version":1,"entries":[{"Path":"' + $outside.Replace('\','/') + '","Sddl":"O:BA"}]}'))
$outsideResult = 'applied'
try { Restore-WinMacOSAclSnapshot -LogName 'test.log' } catch { $outsideResult = $_.Exception.Message }
$outsideApplied = $script:Applied.Count
[IO.File]::WriteAllText($snapshot, ('{"version":1,"entries":[{"Path":"' + $script:KitRoot.Replace('\','/') + '/../outside","Sddl":"O:BA"}]}'))
$dotdot = 'applied'
try { Restore-WinMacOSAclSnapshot -LogName 'test.log' } catch { $dotdot = $_.Exception.Message }
$script:Owner = 'S-1-5-32-545'
[IO.File]::WriteAllText($snapshot, '{"version":1,"entries":[]}')
$owner = 'applied'
try { Restore-WinMacOSAclSnapshot -LogName 'test.log' } catch { $owner = $_.Exception.Message }
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{
    outside = $outsideResult
    outsideApplied = $outsideApplied
    dotdot = $dotdot
    owner = $owner
    applied = $script:Applied.Count
}))
'''
    result = run_ps(tmp_path, [(COMMON, n) for n in (
        "Test-WinMacOSIsWindows", "Get-WinMacOSAclSnapshotPath", "Test-WinMacOSSecretsPath",
        "Test-WinMacOSAclHasUsersWrite", "Assert-WinMacOSAdminOnlyAcl", "Assert-WinMacOSRestoreParentChain",
        "Resolve-WinMacOSRestorePath", "Restore-WinMacOSAclSnapshot",
    )], body)
    assert "outside" in result["outside"]
    assert result["outsideApplied"] == 0
    assert ".." in result["dotdot"]
    assert "owner" in result["owner"].lower() or "owned" in result["owner"].lower()
    assert result["applied"] == 0


def test_hotcorners_migration_refuses_elevated_and_linked_parent(tmp_path):
    kit = tmp_path / "kit" / "hotcorners"
    kit.mkdir(parents=True)
    (kit / "config.json").write_text('{"enabled": true}')
    local = tmp_path / "local"
    local.mkdir()
    body = r'''
$script:Root = Join-Path $env:QA_TMP 'kit'
$env:LOCALAPPDATA = Join-Path $env:QA_TMP 'local'
$script:Logs = New-Object System.Collections.ArrayList
function Write-XLog { param($Message, $Level='INFO') [void]$script:Logs.Add([string]$Message) }
function Test-XAdmin { return $true }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$dest = Sync-XHotUserConfig
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{
    exists = [IO.File]::Exists($dest)
    logs = @($script:Logs)
}))
'''
    result = run_ps(tmp_path, [(EXTRAS, n) for n in (
        "Get-XHotUserConfigPath", "Test-XHotPathIsLink", "Test-XHotUserPathChain", "Sync-XHotUserConfig",
    )], body)
    assert result["exists"] is False
    assert any("elevated" in str(x) for x in result["logs"])


def test_integrity_mismatch_fails_closed(tmp_path):
    kit = tmp_path / "kit"
    agent = kit / "agent-control" / "agent_control"
    agent.mkdir(parents=True)
    (agent / "app.py").write_text("print('ok')\n")
    (kit / "agent-control" / "requirements.lock").write_text("lock\n")
    body = r'''
$ErrorActionPreference = 'Stop'
$script:KitRoot = Join-Path $env:QA_TMP 'kit'
function Write-WinMacOSLog { param($Message, $Level='INFO', $LogName) }
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$missing = 'ok'
try { Assert-WinMacOSAgentSourceIntegrity -LogName 'test.log' } catch { $missing = $_.Exception.Message }
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{ missing = $missing }))
'''
    result = run_ps(tmp_path, [(COMMON, "Assert-WinMacOSAgentSourceIntegrity"), (COMMON, "Test-WinMacOSIsWindows")], body)
    assert "agent-integrity.sha256" in result["missing"].lower() and "missing" in result["missing"].lower()
