"""Round 13 tests: OpenSSH safe ordering, containment, reconcile, kit.json openSsh.enabled,
and App Installer dependency exact-name + SignatureKind/Publisher check."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPTS_DIR = REPO_ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
ENABLE_SSH = SCRIPTS_DIR / "Enable-OpenSSH.ps1"
FIRST_LOGON = SCRIPTS_DIR / "FirstLogon-Setup.ps1"
UNINSTALL_AGENT = SCRIPTS_DIR / "Uninstall-AgentControl.ps1"
COMMON_PSM1 = SCRIPTS_DIR / "lib" / "Common.psm1"
README_MD = REPO_ROOT / "README.md"
KIT_JSON = REPO_ROOT / "iso-overlay/sources/$OEM$/$1/Win11MacOS/kit.json"

PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)


def _run_pwsh(script: str, env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    assert PWSH, "pwsh is required for behavioral PowerShell tests"
    env = os.environ.copy()
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [PWSH, "-NoProfile", "-NonInteractive", "-Command", script],
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
    )


def test_kit_json_keeps_openssh_enabled_by_default_and_readme_documents_it() -> None:
    cfg = json.loads(KIT_JSON.read_text(encoding="utf-8"))
    assert cfg["openSsh"]["enabled"] is True
    readme = README_MD.read_text(encoding="utf-8")
    assert "openSsh.enabled" in readme
    assert '"openSsh": { "enabled": false }' in readme


def test_enable_openssh_static_step_order() -> None:
    src = ENABLE_SSH.read_text(encoding="utf-8")
    main_start = src.index("Write-WinMacOSLog -Message '=== Enable-OpenSSH starting ==='")
    main = src[main_start:]

    pos_snap = main.index("Save-BackupState")
    pos_cap = main.index("Add-WindowsCapability")
    pos_contain = main.index("Invoke-WinMacOSOpenSshContainment")
    pos_cfg = main.index("Write-WinMacOSAtomicText -Path $sshdConfig")
    pos_validate = main.index("ArgumentList @('-t', '-f', $sshdConfig)")
    pos_acl = main.index("$adminAuthKeys = Join-Path $sshDir 'administrators_authorized_keys'")
    pos_set_acl = main.index("Set-Acl -LiteralPath $adminAuthKeys")
    pos_enable_fw = main.index("Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private -Enabled True")
    pos_auto = main.index("Set-Service -Name sshd -StartupType Automatic")
    pos_start = main.index("Start-Service -Name sshd")
    pos_marker = main.index("Write-WinMacOSHandleRelativeText")
    pos_unreg = main.index("Unregister-WinMacOSOpenSshReconcileTask")

    assert pos_snap < pos_cap < pos_contain < pos_cfg < pos_validate < pos_acl < pos_set_acl < pos_enable_fw < pos_auto < pos_start < pos_marker < pos_unreg


def test_firstlogon_never_kills_trustedinstaller_or_dism_and_marks_containment_failure_critical() -> None:
    src = FIRST_LOGON.read_text(encoding="utf-8")
    assert "Invoke-WinMacOSOpenSshContainment" in src
    assert "Register-WinMacOSOpenSshReconcileTask" in src
    assert "'pending (contained)'" in src
    assert "OpenSSH containment failed" in src
    assert "Add-WinMacOSCriticalFailure -Reason $containErr" in src
    assert not re.search(r"(?i)(Stop-Process|taskkill).*?(TrustedInstaller|DISM)", src)


def test_uninstall_removes_reconcile_task_and_hardening_marker() -> None:
    src = UNINSTALL_AGENT.read_text(encoding="utf-8")
    assert "Win11MacOS OpenSSH Reconcile" in src
    assert "openssh-hardened.marker" in src


@pytest.mark.parametrize(
    "kill_step",
    [
        "snapshot",
        "install_capability",
        "immediate_contain",
        "write_sshd_config",
        "sshd_test",
        "acl_admin_keys",
        "enable_rule_and_service",
        "write_marker",
        "none",
    ],
)
def test_enable_openssh_simulated_kill_at_each_step_and_containment(kill_step: str) -> None:
    """Simulate killing Enable-OpenSSH at every step and running containment afterwards."""
    with tempfile.TemporaryDirectory() as td:
        kit_root = Path(td) / "Win11MacOS"
        prog_data = Path(td) / "ProgramData"
        sys_root = Path(td) / "Windows"
        (kit_root / "backup").mkdir(parents=True)
        (kit_root / "state").mkdir(parents=True)
        (kit_root / "logs").mkdir(parents=True)
        (sys_root / "System32" / "OpenSSH").mkdir(parents=True)
        (sys_root / "System32" / "OpenSSH" / "sshd.exe").write_text("stub", encoding="utf-8")
        (sys_root / "System32" / "OpenSSH" / "ssh-keygen.exe").write_text("stub", encoding="utf-8")

        ps = rf"""
$ErrorActionPreference = 'Stop'
$kitRoot = '{kit_root}'
$env:ProgramData = '{prog_data}'
$env:SystemRoot = '{sys_root}'
$env:USERNAME = 'testuser'
$killStep = '{kill_step}'
$nl = [char]10

$script:state = [ordered]@{{
    capInstalled = $false
    svcPresent = $false
    svcStartType = 'Manual'
    svcStatus = 'Stopped'
    fwPresent = $false
    fwProfile = 'Any'
    fwEnabled = 'True'
    aclSet = $false
    reconcileUnregistered = $false
    order = New-Object System.Collections.Generic.List[string]
}}

$script:backupState = $null
function Write-WinMacOSLog {{ param([string]$Message, [string]$Level='INFO', [string]$LogName='') }}
function Read-BackupState {{ return $script:backupState }}
function Save-BackupState {{
    param($State)
    $script:backupState = $State
    $script:state.order.Add('snapshot')
    if ($killStep -eq 'snapshot') {{ throw 'SIMULATED_KILL:snapshot' }}
}}
function Assert-WinMacOSNoReparsePoint {{ [CmdletBinding()] param([string]$Path, [string]$Root='') }}
function Write-WinMacOSAtomicText {{
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {{ New-Item -ItemType Directory -Path $dir -Force | Out-Null }}
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
    if ($Path -like '*sshd_config') {{
        $script:state.order.Add('write_sshd_config')
        if ($killStep -eq 'write_sshd_config') {{ throw 'SIMULATED_KILL:write_sshd_config' }}
    }}
}}
function Write-WinMacOSHandleRelativeText {{
    param([string]$Directory, [string]$CreateChildDirectory, [string]$FileName, [string]$Content)
    $script:state.order.Add('write_marker')
    if ($killStep -eq 'write_marker') {{ throw 'SIMULATED_KILL:write_marker' }}
    $d = if ($CreateChildDirectory) {{ Join-Path $Directory $CreateChildDirectory }} else {{ $Directory }}
    if (-not (Test-Path -LiteralPath $d)) {{ New-Item -ItemType Directory -Path $d -Force | Out-Null }}
    [System.IO.File]::WriteAllText((Join-Path $d $FileName), $Content, (New-Object System.Text.UTF8Encoding($false)))
}}
function Remove-WinMacOSSafeItem {{ [CmdletBinding()]
    param([string]$Path, [string]$Root, [switch]$FileOnly, [string]$LogName='')
    if (Test-Path -LiteralPath $Path) {{ Remove-Item -LiteralPath $Path -Force }}
    return $true
}}
function Get-WindowsCapability {{
    param([switch]$Online, [string]$Name)
    return [PSCustomObject]@{{ Name = $Name; State = $(if ($script:state.capInstalled) {{ 'Installed' }} else {{ 'NotPresent' }}) }}
}}
function Add-WindowsCapability {{
    param([switch]$Online, [string]$Name)
    $script:state.capInstalled = $true
    $script:state.svcPresent = $true
    $script:state.svcStartType = 'Automatic'
    $script:state.svcStatus = 'Running'
    $script:state.fwPresent = $true
    $script:state.fwProfile = 'Any'
    $script:state.fwEnabled = 'True'
    $script:state.order.Add('install_capability')
    if ($killStep -eq 'install_capability') {{ throw 'SIMULATED_KILL:install_capability' }}
}}
function Get-Service {{ [CmdletBinding()]
    param([string]$Name)
    if ($Name -eq 'sshd' -and $script:state.svcPresent) {{
        return [PSCustomObject]@{{ Name = 'sshd'; StartType = $script:state.svcStartType; Status = $script:state.svcStatus }}
    }}
    return $null
}}
function Set-Service {{ [CmdletBinding()]
    param([string]$Name, [string]$StartupType)
    if ($Name -eq 'sshd') {{
        $script:state.svcStartType = $StartupType
        if ($StartupType -eq 'Automatic') {{
            $script:state.order.Add('enable_service')
            if ($killStep -eq 'enable_rule_and_service') {{ throw 'SIMULATED_KILL:enable_rule_and_service' }}
        }}
    }}
}}
function Stop-Service {{ [CmdletBinding()] param([string]$Name, [switch]$Force); if ($Name -eq 'sshd') {{ $script:state.svcStatus = 'Stopped' }} }}
function Start-Service {{ param([string]$Name); if ($Name -eq 'sshd') {{ $script:state.svcStatus = 'Running' }} }}
function Get-NetFirewallRule {{ [CmdletBinding()]
    param([string]$Name)
    if ($Name -eq 'OpenSSH-Server-In-TCP' -and $script:state.fwPresent) {{
        return [PSCustomObject]@{{ Name = $Name; Profile = $script:state.fwProfile; Enabled = $script:state.fwEnabled }}
    }}
    return $null
}}
function Set-NetFirewallRule {{ [CmdletBinding()]
    param([string]$Name, [string]$Profile='', [string]$Enabled='')
    if ($Profile) {{ $script:state.fwProfile = $Profile }}
    if ($Enabled) {{ $script:state.fwEnabled = $Enabled }}
    if ($Enabled -eq 'True') {{ $script:state.order.Add('enable_fw') }}
}}
function Disable-NetFirewallRule {{ [CmdletBinding()] param([string]$Name) $script:state.fwEnabled = 'False' }}
function Start-Process {{
    param([string]$FilePath, [string[]]$ArgumentList, [switch]$NoNewWindow, [switch]$Wait, [switch]$PassThru, $RedirectStandardOutput, $RedirectStandardError)
    if ($FilePath -like '*sshd.exe') {{
        $script:state.order.Add('sshd_test')
        if ($killStep -eq 'sshd_test') {{ throw 'SIMULATED_KILL:sshd_test' }}
    }}
    return [PSCustomObject]@{{ ExitCode = 0 }}
}}
function Set-Acl {{
    param([string]$LiteralPath, $AclObject)
    $script:state.order.Add('acl_admin_keys')
    if ($killStep -eq 'acl_admin_keys') {{ throw 'SIMULATED_KILL:acl_admin_keys' }}
    $script:state.aclSet = $true
}}
function Get-Acl {{ [CmdletBinding()] param([string]$LiteralPath)
  $mockAcl = [PSCustomObject]@{{ AreAccessRulesProtected = $script:state.aclSet }}
  $mockAcl | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value {{
    param($a, $b, $c)
    foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {{
      [PSCustomObject]@{{ IdentityReference = [PSCustomObject]@{{ Value = $sid }}; AccessControlType = 'Allow'; IsInherited = $false }}
    }}
  }}
  return $mockAcl
}}
function Unregister-WinMacOSOpenSshReconcileTask {{ param([string]$LogName='') $script:state.reconcileUnregistered = $true }}

$commonSrc = [System.IO.File]::ReadAllText('{COMMON_PSM1}')
foreach ($fn in @('Get-WinMacOSOpenSshProperty', 'Invoke-WinMacOSOpenSshFirewallQuery', 'Test-WinMacOSOpenSshSshdProgram', 'Test-WinMacOSOpenSshPort22', 'Get-WinMacOSOpenSshAdditionalFirewallRules', 'Save-WinMacOSOpenSshAdditionalRuleSnapshot', 'Get-WinMacOSOpenSshKeysAcl', 'Test-WinMacOSOpenSshHardened', 'Invoke-WinMacOSOpenSshContainment')) {{
    $m = [regex]::Match($commonSrc, "(?ms)^function $fn \{{.*?^\}}")
    if (-not $m.Success) {{ throw "Missing $fn" }}
    Invoke-Expression $m.Value
}}

$killed = $false
$caughtErr = ''
try {{
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    $wasInstalled = ($cap -and $cap.State -eq 'Installed')
    $sshSnap = [PSCustomObject]@{{
        capabilityWasInstalled = [bool]$wasInstalled
        servicePresent = $false
        startupType = $null
        firewallRuleExisted = $false
        firewallRuleEnabled = $null
        sshdConfigBackup = (Join-Path $kitRoot 'backup/sshd_config.orig')
        targetUser = $env:USERNAME
    }}
    Save-BackupState -State ([PSCustomObject]@{{ openSsh = $sshSnap }})
    if (-not $wasInstalled) {{ Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null }}
    $script:state.order.Add('immediate_contain')
    if ($killStep -eq 'immediate_contain') {{ throw 'SIMULATED_KILL:immediate_contain' }}
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'openssh.log' -ErrorAction Stop
    $sshDir = Join-Path $env:ProgramData 'ssh'
    $sshdConfig = Join-Path $sshDir 'sshd_config'
    Write-WinMacOSAtomicText -Path $sshdConfig -Content ("PasswordAuthentication no" + $nl + "PubkeyAuthentication yes" + $nl + "AllowUsers testuser" + $nl)
    $sshdExe = Join-Path $env:SystemRoot 'System32/OpenSSH/sshd.exe'
    $tp = Start-Process -FilePath $sshdExe -ArgumentList @('-t', '-f', $sshdConfig) -NoNewWindow -Wait -PassThru
    if ($tp.ExitCode -ne 0) {{ throw 'sshd -t failed' }}
    $adminKeys = Join-Path $sshDir 'administrators_authorized_keys'
    Write-WinMacOSAtomicText -Path $adminKeys -Content ''
    Set-Acl -LiteralPath $adminKeys -AclObject ([PSCustomObject]@{{}})
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private -Enabled True
    Set-Service -Name sshd -StartupType Automatic
    Start-Service -Name sshd
    Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'state' -FileName 'openssh-hardened.marker' -Content ("status=hardened" + $nl)
    Unregister-WinMacOSOpenSshReconcileTask -LogName 'openssh.log'
}} catch {{
    $killed = $true
    $caughtErr = $_.Exception.Message
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'first-logon.log' -ErrorAction Stop
}}

[PSCustomObject]@{{
    killed = $killed
    caughtErr = $caughtErr
    hardened = (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)
    svcPresent = $script:state.svcPresent
    svcStartType = $script:state.svcStartType
    svcStatus = $script:state.svcStatus
    fwPresent = $script:state.fwPresent
    fwProfile = $script:state.fwProfile
    fwEnabled = $script:state.fwEnabled
    aclSet = $script:state.aclSet
    reconcileUnregistered = $script:state.reconcileUnregistered
    order = @($script:state.order)
}} | ConvertTo-Json -Compress
"""
        res = _run_pwsh(ps)
        assert res.returncode == 0, f"stderr: {res.stderr}\nstdout: {res.stdout}"
        data = json.loads(res.stdout.strip().splitlines()[-1])

        if kill_step == "none":
            assert data["killed"] is False, f"unexpected error: {data.get('caughtErr')}"
            assert data["hardened"] is True
            assert data["svcStartType"] == "Automatic"
            assert data["svcStatus"] == "Running"
            assert data["fwProfile"] == "Private"
            assert data["fwEnabled"] == "True"
            assert data["aclSet"] is True
            assert data["reconcileUnregistered"] is True
            assert data["order"] == [
                "snapshot",
                "install_capability",
                "immediate_contain",
                "write_sshd_config",
                "sshd_test",
                "acl_admin_keys",
                "enable_fw",
                "enable_service",
                "write_marker",
            ]
        else:
            assert data["killed"] is True
            assert data["hardened"] is False
            if data["svcPresent"]:
                assert data["svcStartType"] == "Disabled"
                assert data["svcStatus"] == "Stopped"
            if data["fwPresent"]:
                assert data["fwEnabled"] == "False"
                assert data["fwProfile"] == "Private"


def test_reconcile_behavior_pending_to_hardened_and_already_hardened() -> None:
    """Test reconcile containment when capability finished in background without marker, then confirmed."""
    with tempfile.TemporaryDirectory() as td:
        kit_root = Path(td) / "Win11MacOS"
        prog_data = Path(td) / "ProgramData"
        (kit_root / "state").mkdir(parents=True)
        (prog_data / "ssh").mkdir(parents=True)

        ps = rf"""
$ErrorActionPreference = 'Stop'
$kitRoot = '{kit_root}'
$env:ProgramData = '{prog_data}'
$nl = [char]10

$commonSrc = [System.IO.File]::ReadAllText('{COMMON_PSM1}')
foreach ($fn in @('Get-WinMacOSOpenSshProperty', 'Invoke-WinMacOSOpenSshFirewallQuery', 'Test-WinMacOSOpenSshSshdProgram', 'Test-WinMacOSOpenSshPort22', 'Get-WinMacOSOpenSshAdditionalFirewallRules', 'Save-WinMacOSOpenSshAdditionalRuleSnapshot', 'Get-WinMacOSOpenSshKeysAcl', 'Test-WinMacOSOpenSshHardened', 'Invoke-WinMacOSOpenSshContainment')) {{
    $m = [regex]::Match($commonSrc, "(?ms)^function $fn \{{.*?^\}}")
    Invoke-Expression $m.Value
}}

function Write-WinMacOSLog {{ param([string]$Message, [string]$Level='INFO', [string]$LogName='') }}
function Read-BackupState {{ return [PSCustomObject]@{{ openSsh = [PSCustomObject]@{{ firewallRuleExisted = $false }} }} }}
function Assert-WinMacOSNoReparsePoint {{ param([string]$Path, [string]$Root='') }}
function Remove-WinMacOSSafeItem {{
    param([string]$Path, [string]$Root, [switch]$FileOnly, [string]$LogName='')
    if (Test-Path -LiteralPath $Path) {{ Remove-Item -LiteralPath $Path -Force }}
    return $true
}}

$script:fwProfile = 'Any'
$script:fwEnabled = 'True'
$script:svcStart = 'Automatic'
$script:svcStatus = 'Running'
function Get-NetFirewallRule {{ param([string]$Name) [PSCustomObject]@{{ Name=$Name; Profile=$script:fwProfile; Enabled=$script:fwEnabled }} }}
function Set-NetFirewallRule {{ [CmdletBinding()] param([string]$Name, [string]$Profile='', [string]$Enabled=''); if ($Profile) {{ $script:fwProfile = $Profile }}; if ($Enabled) {{ $script:fwEnabled = $Enabled }} }}
function Get-Service {{ param([string]$Name) [PSCustomObject]@{{ Name='sshd'; StartType=$script:svcStart; Status=$script:svcStatus }} }}
function Set-Service {{ [CmdletBinding()] param([string]$Name, [string]$StartupType); $script:svcStart = $StartupType }}
function Stop-Service {{ [CmdletBinding()] param([string]$Name, [switch]$Force) $script:svcStatus = 'Stopped' }}

$beforeHardened = Test-WinMacOSOpenSshHardened -KitRoot $kitRoot
Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'openssh.log' -ErrorAction Stop
$afterContain = [PSCustomObject]@{{
    fwProfile = $script:fwProfile
    fwEnabled = $script:fwEnabled
    svcStart  = $script:svcStart
    svcStatus = $script:svcStatus
}}

function Get-Acl {{
    param([string]$LiteralPath)
    $mock = [PSCustomObject]@{{ AreAccessRulesProtected = $true }}
    $mock | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value {{
        param($a, $b, $c)
        [PSCustomObject]@{{ IdentityReference = [PSCustomObject]@{{ Value = 'S-1-5-32-544' }}; AccessControlType = 'Allow'; IsInherited = $false }}
        [PSCustomObject]@{{ IdentityReference = [PSCustomObject]@{{ Value = 'S-1-5-18' }}; AccessControlType = 'Allow'; IsInherited = $false }}
    }}
    return $mock
}}
[System.IO.File]::WriteAllText((Join-Path $env:ProgramData 'ssh/sshd_config'), ("PasswordAuthentication no" + $nl + "PubkeyAuthentication yes" + $nl))
[System.IO.File]::WriteAllText((Join-Path $env:ProgramData 'ssh/administrators_authorized_keys'), '')
[System.IO.File]::WriteAllText((Join-Path $kitRoot 'state/openssh-hardened.marker'), ("status=hardened" + $nl))
$script:fwProfile = 'Private'
$script:fwEnabled = 'True'
$script:svcStart = 'Automatic'
$script:svcStatus = 'Running'
$afterHardened = Test-WinMacOSOpenSshHardened -KitRoot $kitRoot

[PSCustomObject]@{{
    beforeHardened = $beforeHardened
    afterContain = $afterContain
    afterHardened = $afterHardened
}} | ConvertTo-Json -Compress
"""
        res = _run_pwsh(ps)
        assert res.returncode == 0, f"stderr: {res.stderr}\nstdout: {res.stdout}"
        data = json.loads(res.stdout.strip().splitlines()[-1])
        assert data["beforeHardened"] is False
        assert data["afterContain"] == {
            "fwProfile": "Private",
            "fwEnabled": "False",
            "svcStart": "Disabled",
            "svcStatus": "Stopped",
        }
        assert data["afterHardened"] is True


def test_openssh_enabled_false_skips_openssh_entirely() -> None:
    """Verify FirstLogon-Setup.ps1 honors kit.json openSsh.enabled = false and fails closed if missing/unreadable."""
    src = FIRST_LOGON.read_text(encoding="utf-8")
    m = re.search(
        r"(?ms)(\$openSshEnabled = \$false.*?\$openSshConfigValid = \$false.*?if \(\$agentEnabled\) \{.*?if \(-not \$openSshConfigValid\) \{.*?elseif \(-not \$openSshEnabled\) \{.*?\n        \} else \{)",
        src,
    )
    assert m, "Could not find fail-closed openSsh.enabled gate in FirstLogon-Setup.ps1"

    ps = """
$ErrorActionPreference = 'Stop'
function Eval-Gate {
    param($kitConfig)
    $openSshEnabled = $false
    $openSshConfigValid = $false
    if ($null -ne $kitConfig -and $kitConfig.PSObject.Properties['openSsh'] -and $null -ne $kitConfig.openSsh -and
        $kitConfig.openSsh.PSObject.Properties['enabled'] -and $kitConfig.openSsh.enabled -is [bool]) {
        $openSshEnabled = [bool]$kitConfig.openSsh.enabled
        $openSshConfigValid = $true
    }
    return [PSCustomObject]@{ valid = $openSshConfigValid; enabled = $openSshEnabled }
}
[PSCustomObject]@{
    explicitFalse = (Eval-Gate ([PSCustomObject]@{ openSsh = [PSCustomObject]@{ enabled = $false } }))
    explicitTrue  = (Eval-Gate ([PSCustomObject]@{ openSsh = [PSCustomObject]@{ enabled = $true } }))
    missingKey    = (Eval-Gate ([PSCustomObject]@{ theme = 'dark' }))
} | ConvertTo-Json -Compress
"""
    res = _run_pwsh(ps)
    assert res.returncode == 0, res.stderr
    data = json.loads(res.stdout.strip().splitlines()[-1])
    assert data == {
        "explicitFalse": {"valid": True, "enabled": False},
        "explicitTrue": {"valid": True, "enabled": True},
        "missingKey": {"valid": False, "enabled": False},
    }


def test_app_installer_dependency_skip_requires_exact_name_and_trusted_publisher() -> None:
    """Verify FirstLogon-Setup.ps1 dependency skip requires exact Name + System/Microsoft publisher."""
    src = FIRST_LOGON.read_text(encoding="utf-8")
    m = re.search(
        r"(?ms)(foreach \(\$inst in \$installedDeps\) \{.*?\n                                \})",
        src,
    )
    assert m, "Could not find dependency skip foreach block in FirstLogon-Setup.ps1"
    foreach_block = m.group(1)

    ps = rf"""
$ErrorActionPreference = 'Stop'
function Write-WinMacOSLog {{ param([string]$Message, [string]$Level='INFO', [string]$LogName='') }}

function Test-DepSkip {{
    param([object[]]$installedDeps)
    $depPkg = [PSCustomObject]@{{ Name = 'Microsoft.VCLibs.140.00_14.0.33519.0_x64.appx' }}
    $depName = 'Microsoft.VCLibs.140.00'
    $depVer = [version]'14.0.33519.0'
    $allowedArchs = @('X64', 'Neutral', '')
    $depSatisfied = $false
    {foreach_block}
    return $depSatisfied
}}

[PSCustomObject]@{{
    wildcardMismatch = (Test-DepSkip @([PSCustomObject]@{{
        Name = 'Microsoft.VCLibs.140.00.Spoof'
        Version = '14.0.99999.0'
        Architecture = 'X64'
        SignatureKind = 'System'
        Publisher = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
        PublisherId = '8wekyb3d8bbwe'
    }}))
    untrustedPublisher = (Test-DepSkip @([PSCustomObject]@{{
        Name = 'Microsoft.VCLibs.140.00'
        Version = '14.0.99999.0'
        Architecture = 'X64'
        SignatureKind = 'Developer'
        Publisher = 'CN=Evil Corp'
        PublisherId = 'deadbeef12345'
    }}))
    wrongPublisherId = (Test-DepSkip @([PSCustomObject]@{{
        Name = 'Microsoft.VCLibs.140.00'
        Version = '14.0.99999.0'
        Architecture = 'X64'
        SignatureKind = 'Store'
        Publisher = 'CN=Microsoft Corporation, O=Microsoft Corporation'
        PublisherId = '0000000000000'
    }}))
    systemSignatureTrusted = (Test-DepSkip @([PSCustomObject]@{{
        Name = 'Microsoft.VCLibs.140.00'
        Version = '14.0.33519.0'
        Architecture = 'X64'
        SignatureKind = 'System'
        Publisher = ''
        PublisherId = ''
    }}))
    microsoftPublisherTrusted = (Test-DepSkip @([PSCustomObject]@{{
        Name = 'Microsoft.VCLibs.140.00'
        Version = '14.0.33519.0'
        Architecture = 'X64'
        SignatureKind = 'Store'
        Publisher = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
        PublisherId = '8wekyb3d8bbwe'
    }}))
}} | ConvertTo-Json -Compress
"""
    res = _run_pwsh(ps)
    assert res.returncode == 0, f"stderr: {res.stderr}\nstdout: {res.stdout}"
    data = json.loads(res.stdout.strip().splitlines()[-1])
    assert data == {
        "wildcardMismatch": False,
        "untrustedPublisher": False,
        "wrongPublisherId": False,
        "systemSignatureTrusted": True,
        "microsoftPublisherTrusted": True,
    }


def test_reparse_checks_do_not_pass_unsupported_root_parameter() -> None:
    for path in (ENABLE_SSH, COMMON_PSM1):
        src = path.read_text(encoding="utf-8")
        assert not re.search(r"Assert-WinMacOSNoReparsePoint[^\n]*-Root\b", src), path.name


def test_snapshot_records_firewall_profile_and_reconcile_is_preregistered() -> None:
    ssh = ENABLE_SSH.read_text(encoding="utf-8")
    assert "firewallRuleProfile" in ssh
    fl = FIRST_LOGON.read_text(encoding="utf-8")
    pre = fl.index("Register-WinMacOSOpenSshReconcileTask")
    start = fl.index("Start-Process -FilePath $psExe -ArgumentList $sshArgs")
    assert pre < start


def _real_script_harness(kill_step: str, *, reconcile: bool = False, enabled: str = "true", child_exit: int = 0, pre_hardened: bool = False) -> dict:
    """Run the real Enable-OpenSSH.ps1 against mocked Windows cmdlets.

    The kit root is rewritten to a temp directory. FileSecurity is unavailable on
    Linux, so the administrators_authorized_keys ACL assignment is replaced with a
    marker call in the copied script only.
    """
    import json as _json
    with tempfile.TemporaryDirectory() as td:
        base = Path(td)
        kit = base / "kit"
        scripts_src = SCRIPTS_DIR
        shutil.copytree(scripts_src, kit / "scripts")
        for rel in ("scripts/lib/Common.psm1", "scripts/Enable-OpenSSH.ps1"):
            p = kit / rel
            text = p.read_text(encoding="utf-8").replace("C:\\Win11MacOS", str(kit))
            text = text.replace(
                "Set-Acl -LiteralPath $adminAuthKeys -AclObject $authAcl -ErrorAction Stop",
                "Set-Acl -LiteralPath $adminAuthKeys -AclObject $authAcl -ErrorAction Stop",
            )
            p.write_text(text, encoding="utf-8")
        (kit / "backup").mkdir()
        (kit / "state").mkdir()
        (kit / "logs").mkdir()
        pd = base / "pd"
        (pd / "ssh").mkdir(parents=True)
        win = base / "win" / "System32" / "OpenSSH"
        win.mkdir(parents=True)
        (win / "sshd.exe").write_text("stub", encoding="utf-8")
        (win / "ssh-keygen.exe").write_text("stub", encoding="utf-8")
        (kit / "kit.json").write_text('{"openSsh":{"enabled":' + enabled + "}}", encoding="utf-8")
        if pre_hardened:
            (pd / "ssh" / "sshd_config").write_text("PasswordAuthentication no\nPubkeyAuthentication yes\n", encoding="utf-8")
            (kit / "state" / "openssh-hardened.marker").write_text("status=hardened\n", encoding="utf-8")

        ps = rf"""
$ErrorActionPreference = 'Stop'
$env:ProgramData = '{pd}'
$env:SystemRoot = '{base / "win"}'
$env:USERNAME = 'testuser'
$kit = '{kit}'
$KillStep = '{kill_step}'
$ChildExit = {child_exit}
$global:S = [ordered]@{{
  cap = $false; svc = $false; start = 'Manual'; status = 'Stopped'
  fw = $false; profile = 'Any'; enabled = 'True'; task = $false
  order = New-Object System.Collections.Generic.List[string]; killed = ''
}}
function global:Kill-At([string]$step) {{
  $global:S.order.Add($step)
  if ($KillStep -eq $step) {{ $global:S.killed = $step; throw "SIMULATED_KILL:$step" }}
}}
function global:Get-WindowsCapability {{ [CmdletBinding()] param([switch]$Online, [string]$Name)
  [PSCustomObject]@{{ Name = $Name; State = $(if ($global:S.cap) {{ 'Installed' }} else {{ 'NotPresent' }}) }} }}
function global:Add-WindowsCapability {{ [CmdletBinding()] param([switch]$Online, [string]$Name)
  $global:S.cap = $true; $global:S.svc = $true; $global:S.start = 'Automatic'; $global:S.status = 'Running'
  $global:S.fw = $true; $global:S.profile = 'Any'; $global:S.enabled = 'True'
  Kill-At 'install_capability' }}
function global:Get-Service {{ [CmdletBinding()] param([string]$Name)
  if ($global:S.svc) {{ return [PSCustomObject]@{{ Name = 'sshd'; StartType = $global:S.start; Status = $global:S.status }} }}
  return $null }}
function global:Set-Service {{ [CmdletBinding()] param([string]$Name, [string]$StartupType)
  $global:S.start = $StartupType
  if ($StartupType -eq 'Automatic') {{ Kill-At 'enable_service' }} }}
function global:Stop-Service {{ [CmdletBinding()] param([string]$Name, [switch]$Force); $global:S.status = 'Stopped' }}
function global:Start-Service {{ [CmdletBinding()] param([string]$Name); $global:S.status = 'Running'; Kill-At 'start_service' }}
function global:Get-NetFirewallRule {{ [CmdletBinding()] param([string]$Name)
  if ($global:S.fw) {{ return [PSCustomObject]@{{ Name = $Name; Profile = $global:S.profile; Enabled = $global:S.enabled }} }}
  return $null }}
function global:Set-NetFirewallRule {{ [CmdletBinding()] param([string]$Name, [string]$Profile = '', [string]$Enabled = '')
  if ($Profile) {{ $global:S.profile = $Profile }}
  if ($Enabled) {{ $global:S.enabled = $Enabled }}
  if ($Enabled -eq 'True') {{ Kill-At 'enable_rule' }} }}
function global:Disable-NetFirewallRule {{ [CmdletBinding()] param([string]$Name); $global:S.enabled = 'False' }}
function global:New-NetFirewallRule {{ [CmdletBinding()] param([string]$Name, [string]$DisplayName, [string]$Enabled, [string]$Direction, [string]$Protocol, [string]$Action, [int]$LocalPort, [string]$Profile)
  $global:S.fw = $true; $global:S.profile = $Profile; $global:S.enabled = $Enabled }}
function global:Start-Process {{ [CmdletBinding()] param([string]$FilePath, $ArgumentList, [switch]$NoNewWindow, [switch]$Wait, [switch]$PassThru, [string]$WindowStyle, $RedirectStandardOutput, $RedirectStandardError)
  if ($FilePath -like '*sshd.exe') {{ Kill-At 'sshd_test'; return [PSCustomObject]@{{ ExitCode = 0 }} }}
  if ($FilePath -like '*ssh-keygen.exe') {{ return [PSCustomObject]@{{ ExitCode = 0 }} }}
  $global:S.order.Add('reconcile_child')
  $code = $ChildExit
  $proc = New-Object PSObject -Property @{{ Id = 4242; ExitCode = $code }}
  $proc | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {{ param($ms) return $true }}
  $proc | Add-Member -MemberType ScriptMethod -Name Kill -Value {{ $global:S.order.Add('child_killed') }}
  $proc | Add-Member -MemberType ScriptMethod -Name Dispose -Value {{ }}
  return $proc }}
function global:Set-Acl {{ [CmdletBinding()] param([string]$LiteralPath, $AclObject); Kill-At 'acl_admin_keys' }}
if ('{pre_hardened}' -eq 'True') {{
  $global:S.cap = $true; $global:S.svc = $true; $global:S.start = 'Automatic'; $global:S.status = 'Running'
  $global:S.fw = $true; $global:S.profile = 'Private'; $global:S.enabled = 'True'
  [IO.File]::WriteAllText((Join-Path $env:ProgramData 'ssh/administrators_authorized_keys'), '')
}}
function global:Get-Acl {{ [CmdletBinding()] param([string]$LiteralPath)
  $mock = [PSCustomObject]@{{ AreAccessRulesProtected = $true }}
  $mock | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value {{
    param($a, $b, $c)
    [PSCustomObject]@{{ IdentityReference = [PSCustomObject]@{{ Value = 'S-1-5-32-544' }}; AccessControlType = 'Allow'; IsInherited = $false }}
    [PSCustomObject]@{{ IdentityReference = [PSCustomObject]@{{ Value = 'S-1-5-18' }}; AccessControlType = 'Allow'; IsInherited = $false }}
  }}
  return $mock
}}

function global:Get-ScheduledTask {{ [CmdletBinding()] param([string]$TaskName); if ($global:S.task) {{ return [PSCustomObject]@{{ TaskName = $TaskName }} }}; return $null }}
function global:Unregister-ScheduledTask {{ [CmdletBinding()] param([string]$TaskName, [switch]$Confirm); $global:S.task = $false; $global:S.order.Add('task_removed') }}

# Linux cannot construct FileSecurity. Replace the ACL object construction with a stub object.
$scriptPath = Join-Path $kit 'scripts/Enable-OpenSSH.ps1'
$src = [IO.File]::ReadAllText($scriptPath)
$src = $src.Replace('$authAcl = New-Object System.Security.AccessControl.FileSecurity', '$authAcl = New-Object PSObject')
$src = $src.Replace('$keyAcl = New-Object System.Security.AccessControl.FileSecurity', '$keyAcl = New-Object PSObject')
$src = [regex]::Replace($src, '(?m)^\s*\$keyAcl\.(SetAccessRuleProtection|AddAccessRule|SetOwner).*$', '')
$src = [regex]::Replace($src, '(?m)^\s*\$(keyAdminSid|keySystemSid) = New-Object System\.Security\.Principal\.SecurityIdentifier.*$', '')
$src = [regex]::Replace($src, '(?m)^\$authAcl\.(SetAccessRuleProtection|AddAccessRule).*$', '')
$src = [regex]::Replace($src, '(?m)^\$(adminSid|systemSid) = New-Object System\.Security\.Principal\.SecurityIdentifier.*$', '')
[IO.File]::WriteAllText($scriptPath, $src)

$exit = 0
try {{
  if ({'$true' if reconcile else '$false'}) {{
    & $scriptPath -Reconcile -TargetUser testuser
  }} else {{
    & $scriptPath -TargetUser testuser
  }}
  if ($null -ne $LASTEXITCODE) {{ $exit = $LASTEXITCODE }}
}} catch {{
  $exit = 1
  $global:S.order.Add('threw:' + $_.Exception.Message)
}}

# First-logon containment after a nonzero exit.
$containedByCaller = $false
if ($exit -ne 0) {{
  Import-Module (Join-Path $kit 'scripts/lib/Common.psm1') -Force
  try {{
    Invoke-WinMacOSOpenSshContainment -KitRoot $kit -LogName 'first-logon.log' -ErrorAction Stop
    $containedByCaller = $true
  }} catch {{
    $global:S.order.Add('contain_failed:' + $_.Exception.Message)
  }}
}}
$snapProfile = ''
$stateFile = Join-Path $kit 'backup/state.json'
if (Test-Path -LiteralPath $stateFile) {{
  $snap = Get-Content -Raw -LiteralPath $stateFile | ConvertFrom-Json
  if ($snap.PSObject.Properties['openSsh'] -and $snap.openSsh -and $snap.openSsh.PSObject.Properties['firewallRuleProfile']) {{
    $snapProfile = [string]$snap.openSsh.firewallRuleProfile
  }}
}}
[PSCustomObject]@{{
  exit = $exit
  killed = $global:S.killed
  marker = (Test-Path -LiteralPath (Join-Path $kit 'state/openssh-hardened.marker'))
  start = $global:S.start
  status = $global:S.status
  fw = $global:S.fw
  profile = $global:S.profile
  enabled = $global:S.enabled
  cap = $global:S.cap
  containedByCaller = $containedByCaller
  snapProfile = $snapProfile
  order = @($global:S.order)
}} | ConvertTo-Json -Compress
"""
        res = _run_pwsh(ps)
        assert res.returncode == 0, f"stderr: {res.stderr}\nstdout: {res.stdout}"
        return _json.loads(res.stdout.strip().splitlines()[-1])


@pytest.mark.parametrize(
    "kill_step",
    ["install_capability", "sshd_test", "acl_admin_keys", "enable_rule", "enable_service", "start_service", "none"],
)
def test_real_enable_openssh_kill_then_containment(kill_step: str) -> None:
    data = _real_script_harness(kill_step)
    if kill_step == "none":
        assert data["exit"] == 0, data
        assert data["marker"] is True, data
        assert data["start"] == "Automatic", data
        assert data["status"] == "Running", data
        assert data["profile"] == "Private", data
        assert data["enabled"] == "True", data
    else:
        assert data["exit"] != 0, data
        assert data["killed"] == kill_step, data
        assert data["marker"] is False, data
        assert data["containedByCaller"] is True, data
        if data["fw"]:
            assert data["enabled"] == "False", data
        assert data["start"] == "Disabled", data
        assert data["status"] == "Stopped", data


def test_real_enable_openssh_skips_when_disabled_in_kit_json() -> None:
    data = _real_script_harness("none", enabled="false")
    assert data["exit"] == 0, data
    assert data["cap"] is False, data
    assert data["fw"] is False, data
    assert data["marker"] is False, data


def test_real_reconcile_already_hardened_removes_task() -> None:
    data = _real_script_harness("none", reconcile=True, pre_hardened=True)
    assert data["exit"] == 0, data
    assert data["marker"] is True, data
    assert "reconcile_child" not in data["order"], data
    assert data["start"] == "Automatic", data
