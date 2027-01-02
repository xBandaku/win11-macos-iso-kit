"""Round 14 tests: reconcile preregistration, extended OpenSSH containment,
confirmed hardening, exact publisher matching, and saved firewall profile reporting."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = REPO_ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
COMMON = SCRIPTS / "lib" / "Common.psm1"
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
MICROSOFT = "CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US"

COMMON_FUNCTIONS = [
    "Get-WinMacOSOpenSshProperty",
    "Invoke-WinMacOSOpenSshFirewallQuery",
    "Test-WinMacOSOpenSshSshdProgram",
    "Test-WinMacOSOpenSshPort22",
    "Get-WinMacOSOpenSshAdditionalFirewallRules",
    "Save-WinMacOSOpenSshAdditionalRuleSnapshot",
    "Get-WinMacOSOpenSshKeysAcl",
    "Get-WinMacOSOpenSshSavedProfileMessage",
    "Test-WinMacOSOpenSshExistingExposure",
    "Test-WinMacOSOpenSshHardened",
    "Invoke-WinMacOSOpenSshContainment",
    "Write-WinMacOSTrustReport",
    "Get-WinMacOSAgentPathState",
]


def extract_function(src: str, name: str) -> str:
    m = re.search(r"(?ms)^function " + re.escape(name) + r" \{.*?^\}", src)
    assert m, name
    return m.group(0)


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a)
    return src[a:b]


PRELUDE = r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = $env:R14_ROOT
$kitRoot = Join-Path $root 'Win11MacOS'
$env:ProgramData = Join-Path $root 'ProgramData'
$env:SystemRoot = 'C:\Windows'
$scriptsDir = Join-Path $kitRoot 'scripts'
New-Item -ItemType Directory -Path (Join-Path $kitRoot 'state'), $scriptsDir, (Join-Path $env:ProgramData 'ssh') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $scriptsDir 'Enable-OpenSSH.ps1'), '')
$script:LogDir = Join-Path $kitRoot 'state'
$scenario = $env:R14_SCENARIO

$global:events = New-Object System.Collections.Generic.List[string]
$global:critical = New-Object System.Collections.Generic.List[string]
$global:backup = $null
function Add-Rule($name, $display, $group, $program, $ports, $direction='Inbound', $action='Allow', $protocol='TCP', $enabled='True') {
    [PSCustomObject]@{
        Name=$name; DisplayName=$display; Group=$group; DisplayGroup=$group
        Program=$program; LocalPort=$ports; Direction=$direction; Action=$action
        Protocol=$protocol; Enabled=$enabled; Profile='Any'
    }
}
$global:rules = @(
    (Add-Rule 'OpenSSH-Server-In-TCP' 'OpenSSH SSH Server (sshd)' '' 'Any' @('22')),
    (Add-Rule 'by-program' 'Custom server' '' '%SystemRoot%\System32\OpenSSH\sshd.exe' @('2222')),
    (Add-Rule 'by-expanded' 'Custom expanded' '' 'C:\Windows\System32\OpenSSH\sshd.exe' @('Any')),
    (Add-Rule 'by-display' 'OpenSSH custom port' '' 'Any' @('80','22')),
    (Add-Rule 'by-group' 'Custom group member' 'OpenSSH Server' 'Any' @('22')),
    (Add-Rule 'other-ssh' 'Third-party SSH server' '' 'C:\Tools\sshd.exe' @('22')),
    (Add-Rule 'outbound' 'OpenSSH outbound' '' '%SystemRoot%\System32\OpenSSH\sshd.exe' @('22') 'Outbound'),
    (Add-Rule 'block' 'OpenSSH block' '' '%SystemRoot%\System32\OpenSSH\sshd.exe' @('22') 'Inbound' 'Block'),
    (Add-Rule 'other-port' 'OpenSSH other port' '' 'Any' @('2222')),
    (Add-Rule 'udp' 'OpenSSH UDP' '' 'Any' @('22') 'Inbound' 'Allow' 'UDP'),
    (Add-Rule 'web' 'Web server' 'Web' 'C:\Windows\System32\svchost.exe' @('443'))
)
$global:startType = 'Automatic'
$global:status = 'Running'
$global:cap = 'Installed'
$global:svc = $true
$global:protected = $true
$global:aces = @(
    [PSCustomObject]@{ IdentityReference=[PSCustomObject]@{Value='S-1-5-32-544'}; AccessControlType='Allow'; IsInherited=$false },
    [PSCustomObject]@{ IdentityReference=[PSCustomObject]@{Value='S-1-5-18'}; AccessControlType='Allow'; IsInherited=$false }
)
function Write-WinMacOSLog { param([string]$Message, [string]$Level='INFO', [string]$LogName='') $global:events.Add("log:$Level") }
function Read-BackupState {
    [CmdletBinding()] param()
    if ($null -eq $global:backup) { return $null }
    return ($global:backup | ConvertFrom-Json)
}
function Save-BackupState { [CmdletBinding()] param($State) $global:backup = ConvertTo-Json -InputObject $State -Depth 10 }
function Assert-WinMacOSNoReparsePoint { [CmdletBinding()] param([string]$Path) }
function Test-WinMacOSIsWindows { return $true }
function Remove-WinMacOSSafeItem {
    [CmdletBinding()] param([string]$Path, [string]$Root, [switch]$FileOnly, [string]$LogName='')
    Remove-Item -LiteralPath $Path -Force
}

# Filter fixtures carry only filter properties, as Windows CIM filters do.
function Get-NetFirewallApplicationFilter {
    [CmdletBinding()] param()
    if ($env:R14_SCENARIO -eq 'discovery-error') { Write-Error 'firewall access denied'; return }
    foreach ($r in $global:rules) { [PSCustomObject]@{ Id=$r.Name; Program=$r.Program } }
}
function Get-NetFirewallPortFilter {
    [CmdletBinding()] param()
    foreach ($r in $global:rules) { [PSCustomObject]@{ Id=$r.Name; LocalPort=$r.LocalPort; Protocol=$r.Protocol } }
}
function Get-NetFirewallRule {
    [CmdletBinding()] param([string]$Name, [Parameter(ValueFromPipeline=$true)]$Filter)
    process {
        if ($Filter) {
            $global:rules | Where-Object { $_.Name -eq $Filter.Id }
        } elseif ($Name) {
            $matchRules = @($global:rules | Where-Object { $_.Name -eq $Name })
            if ($matchRules.Count -eq 0) {
                Write-Error -Message "No MSFT_NetFirewallRule objects found with property 'Name' equal to '$Name'." -Category ObjectNotFound
            } else { $matchRules }
        } else { $global:rules }
    }
}
function Disable-NetFirewallRule {
    [CmdletBinding()] param([string]$Name, $InputObject)
    if ($InputObject) { $Name = [string]$InputObject.Name }
    $global:events.Add("disable:$Name")
    if ($InputObject) {
        $saved = Read-BackupState
        if (-not $saved -or -not $saved.PSObject.Properties['openSshAdditionalFirewallRules'] -or
            -not @($saved.openSshAdditionalFirewallRules | Where-Object { $_.name -eq $Name }).Count) {
            throw "Disabled $Name before saving its state"
        }
    }
    if ($env:R14_SCENARIO -eq 'sticky' -and $Name -eq 'by-program') { return }
    foreach ($r in $global:rules) { if ($r.Name -eq $Name) { $r.Enabled = 'False' } }
}
function Set-NetFirewallRule {
    [CmdletBinding()] param([string]$Name, [string]$Profile, [string]$Enabled)
    if ($Name -ne 'OpenSSH-Server-In-TCP') { throw "Unexpected Set-NetFirewallRule $Name" }
    foreach ($r in $global:rules) { if ($r.Name -eq $Name) { $r.Profile=$Profile; $r.Enabled=$Enabled } }
}
function Set-NetFirewallProfile { throw 'Firewall defaults must not change' }
function Get-Service {
    [CmdletBinding()] param([string]$Name)
    if ($global:svc) { [PSCustomObject]@{ Name='sshd'; StartType=$global:startType; Status=$global:status } }
}
function Set-Service { [CmdletBinding()] param([string]$Name, [string]$StartupType) $global:startType=$StartupType }
function Stop-Service { [CmdletBinding()] param([string]$Name, [switch]$Force) $global:status='Stopped' }
function Get-WindowsCapability {
    [CmdletBinding()] param([switch]$Online, [string]$Name)
    if ($env:R14_SCENARIO -eq 'capability-error') { throw 'capability query failed' }
    [PSCustomObject]@{ Name=$Name; State=$global:cap }
}
function Get-Acl {
    [CmdletBinding()] param([string]$LiteralPath)
    $acl = [PSCustomObject]@{ AreAccessRulesProtected=$global:protected }
    $acl | Add-Member -MemberType ScriptMethod -Name GetAccessRules -Value { param($a,$b,$c) $global:aces }
    return $acl
}
function Add-WinMacOSCriticalFailure { param([string]$Reason) $global:critical.Add($Reason) }
function Register-WinMacOSOpenSshReconcileTask {
    [CmdletBinding()] param($KitRoot, $TargetUser, $LogName)
    $global:events.Add('register')
    if ($env:R14_SCENARIO -ne 'registered') { throw 'simulated registration failure' }
}
function Unregister-WinMacOSOpenSshReconcileTask { param([string]$LogName='') $global:events.Add('unregister') }
function Start-Process {
    [CmdletBinding()] param($FilePath, $ArgumentList, [switch]$PassThru, $WindowStyle)
    $global:events.Add('start')
    return [PSCustomObject]@{ Id=1234 }
}

"""


def run(tmp_path: Path, body: str, scenario: str = "") -> dict:
    assert PWSH, "pwsh is required"
    common = COMMON.read_text(encoding="utf-8")
    functions = "\n".join(extract_function(common, n) for n in COMMON_FUNCTIONS)
    script = PRELUDE + "\n" + functions + "\n" + body
    if any(token in body for token in ("FirstLogon-Setup.ps1", "Assert-WinMacOSFirstLogonCanContinue", "Enter-WinMacOSFirstLogonMutex")):
        import importlib.util
        helper_path = Path(__file__).resolve().with_name("firstlogon_guards.py")
        spec = importlib.util.spec_from_file_location("firstlogon_guards", helper_path)
        helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(helper)
        guard_loader = helper.guard_loader
        script = guard_loader() + chr(10) + script
    path = tmp_path / "run.ps1"
    path.write_text(script, encoding="utf-8")
    env = dict(os.environ, R14_ROOT=str(tmp_path), R14_SCENARIO=scenario)
    res = subprocess.run(
        [PWSH, "-NoProfile", "-NonInteractive", "-File", str(path)],
        capture_output=True, text=True, env=env, timeout=60,
    )
    assert res.returncode == 0, f"stderr: {res.stderr}\nstdout: {res.stdout}"
    return json.loads(res.stdout.strip().splitlines()[-1])





@pytest.mark.parametrize(
    "scenario,critical,starts",
    [
        ("registered", False, 1),
        ("absent", False, 0),
        ("capability", True, 0),
        ("rule", True, 0),
        ("additional", True, 0),
        ("service", True, 0),
        ("capability-error", True, 0),
        ("discovery-error", True, 0),
    ],
)
def test_firstlogon_starts_openssh_only_after_reconcile_registration(tmp_path, scenario, critical, starts):
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    block = between(src, "$reconcileRegistered = $false", "\n        Assert-WinMacOSFirstLogonCanContinue -Step 'installing Agent Control'")
    lines = block.rstrip().splitlines()
    assert lines[-1] == ' '*8 + '}' and lines[-2] == ' '*12 + '}'
    block = chr(10).join(lines[:-1])
    setup = r"""
$trustEntries = New-Object System.Collections.ArrayList
$openSshTimeoutSec = 180
$global:cap = 'NotPresent'
$global:svc = $false
$allRules = $global:rules
$global:rules = @($allRules | Where-Object { $_.Name -in @('other-ssh','web') })
switch ($scenario) {
  'capability' { $global:cap = 'Installed' }
  'rule' { $global:rules += @($allRules | Where-Object { $_.Name -eq 'OpenSSH-Server-In-TCP' }) }
  'additional' { $global:rules += @($allRules | Where-Object { $_.Name -eq 'by-group' }) }
  'service' { $global:svc = $true }
}
"""
    finish = r"""
[PSCustomObject]@{
 starts=@($global:events | Where-Object { $_ -eq 'start' }).Count
 critical=@($global:critical)
 results=@($trustEntries | ForEach-Object { $_.Result })
 disabled=@($global:events | Where-Object { $_ -like 'disable:*' })
} | ConvertTo-Json -Compress
"""
    data = run(tmp_path, setup + "\n" + block + "\n" + finish, scenario)
    assert data["starts"] == starts, data
    assert bool(data["critical"]) is critical, data
    assert data["disabled"] == []
    if starts:
        assert data["results"] == []
    else:
        assert data["results"] == ["FAIL (reconcile task not registered)"]


@pytest.mark.parametrize("scenario", ["normal", "sticky", "discovery-error"])
def test_containment_disables_and_verifies_only_openssh_allow_rules(tmp_path, scenario):
    body = r"""
$errorText = ''
try { Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -ErrorAction Stop } catch { $errorText = $_.Exception.Message }
$first = [string]$global:backup
if ($scenario -eq 'normal') {
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -ErrorAction Stop
}
$saved = Read-BackupState
$savedRules = @()
if ($saved -and $saved.PSObject.Properties['openSshAdditionalFirewallRules']) { $savedRules = @($saved.openSshAdditionalFirewallRules) }
[PSCustomObject]@{
 error=$errorText
 rules=@($global:rules | ForEach-Object { [PSCustomObject]@{name=$_.Name; enabled=$_.Enabled; profile=$_.Profile} })
 disabled=@($global:events | Where-Object { $_ -like 'disable:*' })
 saved=$savedRules
 unchangedSnapshot=($first -ceq [string]$global:backup)
 startType=$global:startType
 status=$global:status
} | ConvertTo-Json -Compress -Depth 6
"""
    data = run(tmp_path, body, scenario)
    rules = {r["name"]: r for r in data["rules"]}
    targeted = {"by-program", "by-expanded", "by-display", "by-group"}
    for name in {"other-ssh", "outbound", "block", "other-port", "udp", "web"}:
        assert rules[name] == {"name": name, "enabled": "True", "profile": "Any"}
        assert "disable:" + name not in data["disabled"]
    assert rules["OpenSSH-Server-In-TCP"]["enabled"] == "False"
    assert data["startType"] == "Disabled" and data["status"] == "Stopped"
    if scenario == "discovery-error":
        assert "discovery failed" in data["error"]
        assert "verification failed" in data["error"]
        return
    assert {r["name"] for r in data["saved"]} == targeted
    assert len(data["saved"]) == len(targeted)
    assert all(r["enabled"] == "True" and r["profile"] == "Any" for r in data["saved"])
    assert data["unchangedSnapshot"] is True
    for name in targeted:
        if scenario == "sticky" and name == "by-program":
            assert rules[name]["enabled"] == "True"
        else:
            assert rules[name]["enabled"] == "False"
    if scenario == "sticky":
        assert "additional OpenSSH firewall rule by-program is still enabled" in data["error"]
    else:
        assert data["error"] == ""


HARDENED = r"""
$ssh = Join-Path $env:ProgramData 'ssh'
$nl = [Environment]::NewLine
[IO.File]::WriteAllText((Join-Path $ssh 'sshd_config'), ('PasswordAuthentication no' + $nl + 'PubkeyAuthentication yes' + $nl))
$keys = Join-Path $ssh 'administrators_authorized_keys'
[IO.File]::WriteAllText($keys, '')
[IO.File]::WriteAllText((Join-Path $kitRoot 'state/openssh-hardened.marker'), 'status=hardened')
$main = $global:rules | Where-Object { $_.Name -eq 'OpenSSH-Server-In-TCP' }
$main.Profile = 'Private'
$main.Enabled = 'True'
foreach ($r in $global:rules) {
  if ($r.Name -in @('by-program','by-expanded','by-display','by-group')) { $r.Enabled='False' }
}
switch ($scenario) {
 'rule-missing' { $global:rules = @($global:rules | Where-Object { $_.Name -ne 'OpenSSH-Server-In-TCP' }) }
 'rule-disabled' { $main.Enabled='False' }
 'rule-any' { $main.Profile='Any' }
 'rule-public' { $main.Profile='Private, Public' }
 'service-missing' { $global:svc=$false }
 'service-manual' { $global:startType='Manual' }
 'service-disabled' { $global:startType='Disabled' }
 'acl-inherited' { $global:protected=$false }
 'acl-inherited-entry' { $global:aces[0].IsInherited=$true }
 'acl-users' {
   $global:aces += [PSCustomObject]@{ IdentityReference=[PSCustomObject]@{Value='S-1-5-32-545'}; AccessControlType='Allow'; IsInherited=$false }
 }
 'keys-absent' { Remove-Item -LiteralPath $keys; $global:protected=$false }
 'extra-public' { ($global:rules | Where-Object { $_.Name -eq 'by-program' }).Enabled='True' }
}
"""


@pytest.mark.parametrize(
    "scenario,expected",
    [
        ("good", True),
        ("keys-absent", False),
        ("rule-missing", False),
        ("rule-disabled", False),
        ("rule-any", False),
        ("rule-public", False),
        ("service-missing", False),
        ("service-manual", False),
        ("service-disabled", False),
        ("acl-inherited", False),
        ("acl-inherited-entry", False),
        ("acl-users", False),
        ("extra-public", False),
    ],
)
def test_reconcile_removes_task_only_when_all_hardening_is_confirmed(tmp_path, scenario, expected):
    src = (SCRIPTS / "Enable-OpenSSH.ps1").read_text(encoding="utf-8")
    initial = between(src, "    if (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) {", "    $capNow = Get-WindowsCapability")
    initial = initial.replace("exit 0", "return")
    final = between(src, "# Step 7:", "Write-WinMacOSLog -Message '=== Enable-OpenSSH completed ==='")
    stubs = r"""
function Write-WinMacOSHandleRelativeText {
 param($Directory,$CreateChildDirectory,$FileName,$Content)
 [IO.File]::WriteAllText((Join-Path (Join-Path $Directory $CreateChildDirectory) $FileName), $Content)
}
$logName='openssh.log'
$currentUser='testuser'
"""
    body = (
        HARDENED + stubs
        + "\n$hardened = Test-WinMacOSOpenSshHardened -KitRoot $kitRoot\n"
        + "& {\n" + initial + "\n}\n"
        + "$initialRemoved = @($global:events | Where-Object { $_ -eq 'unregister' }).Count\n"
        + "$finalError = ''\ntry {\n" + final + "\n} catch { $finalError = $_.Exception.Message }\n"
        + r"""
[PSCustomObject]@{
 hardened=[bool]$hardened
 initialRemoved=$initialRemoved
 removed=@($global:events | Where-Object { $_ -eq 'unregister' }).Count
 finalError=$finalError
} | ConvertTo-Json -Compress
"""
    )
    data = run(tmp_path, body, scenario)
    assert data["hardened"] is expected, data
    if expected:
        assert data["initialRemoved"] == 1 and data["removed"] == 2, data
        assert data["finalError"] == ""
    else:
        assert data["initialRemoved"] == 0 and data["removed"] == 0, data
        assert "hardening could not be confirmed" in data["finalError"]


@pytest.mark.parametrize(
    "publisher,publisher_id,expected",
    [
        (MICROSOFT, "8wekyb3d8bbwe", True),
        (MICROSOFT, "0000000000000", False),
        ("CN=Microsoft Corporation", "8wekyb3d8bbwe", False),
        ("CN=Microsoft Corporation Fake, O=Microsoft Corporation, L=Redmond, S=Washington, C=US", "8wekyb3d8bbwe", False),
        ("OU=Other, " + MICROSOFT, "8wekyb3d8bbwe", False),
        (MICROSOFT + ", OU=Other", "8wekyb3d8bbwe", False),
        (MICROSOFT + " ", "8wekyb3d8bbwe", False),
        ("CN=Evil Corp", "8wekyb3d8bbwe", False),
    ],
)
def test_dependency_publisher_requires_exact_full_subject(tmp_path, publisher, publisher_id, expected):
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    m = re.search(r"(?ms)(foreach \(\$inst in \$installedDeps\) \{.*?\n                                \})", src)
    assert m
    body = r"""
$depPkg = [PSCustomObject]@{ Name='Microsoft.VCLibs.140.00_14.0.33519.0_x64.appx' }
$depName='Microsoft.VCLibs.140.00'
$depVer=[version]'14.0.33519.0'
$allowedArchs=@('X64','Neutral','')
$depSatisfied=$false
$installedDeps=@([PSCustomObject]@{
 Name=$depName; Version='14.0.33519.0'; Architecture='X64'; SignatureKind='Store'
 Publisher=$env:R14_PUBLISHER; PublisherId=$env:R14_PUBLISHER_ID
})
""" + m.group(1) + "\n[PSCustomObject]@{ satisfied=[bool]$depSatisfied } | ConvertTo-Json -Compress\n"
    prefix = (
        "$env:R14_PUBLISHER = '" + publisher.replace("'", "''") + "'\n"
        + "$env:R14_PUBLISHER_ID = '" + publisher_id + "'\n"
    )
    data = run(tmp_path, prefix + body)
    assert data["satisfied"] is expected


@pytest.mark.parametrize("disable", [False, True])
@pytest.mark.parametrize("kind", ["preexisting", "new", "none"])
def test_saved_firewall_profile_is_reported(tmp_path, disable, kind):
    uninstall = (SCRIPTS / "Uninstall-AgentControl.ps1").read_text(encoding="utf-8")
    block = between(uninstall, "# Report the saved original firewall profile", "\nif ($DisableOpenSSH) {")
    snapshots = {
        "preexisting": """Save-BackupState -State ([PSCustomObject]@{ openSsh=[PSCustomObject]@{ firewallRuleExisted=$true; firewallRuleProfile='Domain, Private' } })""",
        "new": """Save-BackupState -State ([PSCustomObject]@{ openSsh=[PSCustomObject]@{ firewallRuleExisted=$false; firewallRuleProfile=$null } })""",
        "none": "",
    }
    body = snapshots[kind] + r"""
function Initialize-WinMacOSDirectories {}
function Get-WinMacOSTrustRecords { return @{} }
function Write-WinMacOSCheckedTrustFile { param([string]$Path,[string]$Content) [IO.File]::WriteAllText($Path,$Content) }
$logName='uninstall.log'
$DisableOpenSSH = [bool]DISABLE_VALUE
$report = Write-WinMacOSTrustReport -Entries @([PSCustomObject]@{Name='test';Result='PASS'}) -LogsOnly
$output = @(& {
""".replace("DISABLE_VALUE", "$true" if disable else "$false") + block + r"""
} 6>&1 | ForEach-Object { [string]$_ })
[PSCustomObject]@{
 report=[IO.File]::ReadAllText([string]$report)
 output=($output -join [Environment]::NewLine)
} | ConvertTo-Json -Compress
"""
    data = run(tmp_path, body)
    for text in (data["report"], data["output"]):
        if kind == "preexisting":
            assert "Original saved firewallRuleProfile for OpenSSH-Server-In-TCP: Domain, Private." in text
        elif kind == "new":
            assert "firewallRuleProfile for OpenSSH-Server-In-TCP: none" in text
        else:
            assert "firewallRuleProfile" not in text


def test_readme_documents_narrowing_preexisting_rule():
    readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
    assert "leaves the rule unchanged" not in readme
    section = between(readme, "If the rule already", "The firewall rules the kit creates for OpenSSH")
    assert "narrows that rule to **Private**" in section
    assert "firewallRuleProfile" in section
