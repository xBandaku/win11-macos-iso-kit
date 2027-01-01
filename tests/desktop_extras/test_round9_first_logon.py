"""Round 9: verification severity, App Installer upgrade checks, ACL markers, theme errors."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from ps_harness import run_ps

posix = pytest.mark.skipif(os.name == "nt", reason="uses POSIX mock layout")

SETUP = r'''
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$scriptsDir = [IO.Path]::Combine($kitRoot, 'scripts')
$stateDir = [IO.Path]::Combine($kitRoot, 'state')
$doneMarker = [IO.Path]::Combine($stateDir, 'first-logon.done')
$failedMarker = [IO.Path]::Combine($stateDir, 'first-logon.failed')
foreach ($d in @($kitRoot, $scriptsDir, $stateDir, [IO.Path]::Combine($kitRoot, 'logs'))) {
    [void][IO.Directory]::CreateDirectory($d)
}
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$script:Logs = New-Object System.Collections.Generic.List[string]
function Write-WinMacOSLog {
    [CmdletBinding()] param($Message, $Level='INFO', $LogName)
    $script:Logs.Add("$Level|$Message")
}
function Get-KitText([string]$Name) { [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_SCRIPTS, $Name)) }
function Get-KitSection([string]$Name, [string]$Start, [string]$End) {
    $text = Get-KitText $Name
    $a = $text.IndexOf($Start, [StringComparison]::Ordinal)
    if ($a -lt 0) { throw "Missing start marker in $Name : $Start" }
    $b = $text.IndexOf($End, $a, [StringComparison]::Ordinal)
    if ($b -le $a) { throw "Missing end marker in $Name : $End" }
    return $text.Substring($a, $b - $a)
}
function Import-KitFunction([string]$File, [string]$Name) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile([IO.Path]::Combine($env:QA_SCRIPTS, $File), [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "Parse error in $File" }
    $found = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true))
    if ($found.Count -ne 1) { throw "Expected one function $Name in $File" }
    . ([scriptblock]::Create($found[0].Extent.Text))
}
function Save-TestResult($Object) {
    [IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Object -Depth 8))
}
'''

UPGRADE = r'''

$criticalFailures = New-Object System.Collections.Generic.List[string]
$trustEntries = New-Object System.Collections.Generic.List[object]
$manifest = Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS, 'download-pins.json')) -Raw | ConvertFrom-Json
$downloadPins = @{}
foreach ($p in $manifest.downloads) { $downloadPins[[string]$p.id] = $p }

$case = $env:QA_CASE
$script:VersionCalls = 0
$script:Downloads = New-Object System.Collections.Generic.List[string]
$script:DepInstalls = 0
$script:BundleInstalls = 0

function winget {
    $script:VersionCalls++
    $global:LASTEXITCODE = 0
    if ($case -eq 'unreadable-then-new') {
        if ($script:VersionCalls -eq 1) { return 'winget is not recognized' }
        return 'v1.30.320'
    }
    if ($case -eq 'still-old') { return 'v1.6.10121' }
    if ($case -eq 'already-new') { return 'v1.30.320' }
    if ($script:VersionCalls -eq 1) { return 'v1.6.10121' }
    return 'v1.30.320'
}
function Initialize-WinMacOSStagingDirectory {
    $d = [IO.Path]::Combine($kitRoot, 'staging')
    [void][IO.Directory]::CreateDirectory($d)
    return $d
}
function Get-WinMacOSStagingDirectory { return [IO.Path]::Combine($kitRoot, 'staging') }
function Clear-WinMacOSStagingDirectory { }
function Clear-WinMacOSCurrentTrustRecord {
    $records = [AppDomain]::CurrentDomain.GetData('Win11MacOS.TrustVerificationRecords')
    if ($null -ne $records) { $records.Remove('current') }
}
function Update-SessionPath { }
function Invoke-SafeHttpsDownload {
    [CmdletBinding()] param($Url, $Destination, $ExpectedSha256)
    $script:Downloads.Add([string]$Url)
    if ($case -eq 'hash-mismatch') {
        throw (New-WinMacOSVerificationException -Kind hash -Message "SHA-256 mismatch for $Url")
    }
    if ($case -eq 'network') { throw 'Unable to connect to the remote server' }
    [IO.File]::WriteAllText($Destination, 'payload')
}
function Expand-Archive {
    [CmdletBinding()] param($LiteralPath, $DestinationPath, [switch]$Force)
    $x64 = [IO.Path]::Combine($DestinationPath, 'x64')
    [void][IO.Directory]::CreateDirectory($x64)
    [IO.File]::WriteAllText([IO.Path]::Combine($x64, 'Microsoft.VCLibs.x64.14.00.Desktop.appx'), 'dep')
}
function Add-AppxPackage {
    [CmdletBinding()] param($Path, [switch]$ForceApplicationShutdown)
    if ([string]$Path -like '*.appx') {
        $script:DepInstalls++
        if ($case -eq 'dep-fail') { throw 'dependency package rejected' }
        return
    }
    $script:BundleInstalls++
}
function Test-WinMacOSAuthenticodeSignature {
    [CmdletBinding()] param($Path, $SignaturePolicy, $ExpectedSigner, $Pin, [switch]$FailClosed)
    if ($case -eq 'signer-mismatch') {
        throw (New-WinMacOSVerificationException -Kind signer -Message "Authenticode verification failed for $Path : signer mismatch")
    }
    return [PSCustomObject]@{
        Passed = $true
        Status = 'Valid'
        Signer = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
        TimestampSigner = 'CN=Microsoft Time-Stamp Service, O=Microsoft Corporation'
    }
}

$section = Get-KitSection 'FirstLogon-Setup.ps1' '# Upgrade outdated inbox App Installer' '# Agent-ready runtimes first'
. ([scriptblock]::Create($section))

Save-TestResult @{
    downloads = @($script:Downloads)
    depInstalls = $script:DepInstalls
    bundleInstalls = $script:BundleInstalls
    critical = @($criticalFailures)
    logs = @($script:Logs)
    entries = @($trustEntries | ForEach-Object { @{ Name = [string]$_.Name; HashCheck = [string]$_.HashCheck; Signer = [string]$_.Signer; Result = [string]$_.Result } })
    entryCount = $trustEntries.Count
}
'''


UPGRADE_FUNCS = [
    ("lib/Common.psm1", "New-WinMacOSVerificationException"),
    ("lib/Common.psm1", "Test-WinMacOSVerificationFailure"),
    ("FirstLogon-Setup.ps1", "Add-WinMacOSCriticalFailure"),
    ("FirstLogon-Setup.ps1", "Test-WinMacOSWingetAtLeast110"),
    ("FirstLogon-Setup.ps1", "Register-WinMacOSDownloadFailure"),
]


def run_upgrade(tmp_path, case):
    os.environ["QA_CASE"] = case
    try:
        return run_ps(tmp_path, UPGRADE_FUNCS, SETUP + "\n" + UPGRADE)
    finally:
        os.environ.pop("QA_CASE", None)


def joined(result):
    return "\n".join(result.get("logs") or [])


@posix
def test_dependency_install_failure_is_logged_and_fails_upgrade(tmp_path):
    result = run_upgrade(tmp_path, "dep-fail")
    logs = joined(result)
    assert "ERROR|App Installer dependency" in logs
    assert result["entryCount"] == 1
    entry = result["entries"][0]
    assert entry["Result"].startswith("FAIL")
    assert "dependency install failed" in entry["Result"]
    assert result["bundleInstalls"] == 0
    assert result["critical"], result
    assert any("dependency install failed" in c for c in result["critical"])


@posix
def test_unreadable_winget_version_triggers_upgrade(tmp_path):
    result = run_upgrade(tmp_path, "unreadable-then-new")
    assert len(result["downloads"]) >= 1
    assert result["bundleInstalls"] == 1
    assert "unreadable" in joined(result)
    assert result["entries"][0]["Result"].startswith("PASS")
    assert result["critical"] == []


@posix
def test_post_upgrade_version_below_110_is_fail_but_not_critical(tmp_path):
    result = run_upgrade(tmp_path, "still-old")
    assert result["bundleInstalls"] == 1
    entry = result["entries"][0]
    assert entry["Result"].startswith("FAIL")
    assert "expected >= 1.10" in entry["Result"]
    assert "ERROR|App Installer update did not reach winget >= 1.10" in joined(result)
    assert result["critical"] == []


@posix
def test_current_winget_skips_upgrade(tmp_path):
    result = run_upgrade(tmp_path, "already-new")
    assert result["downloads"] == []
    assert result["entryCount"] == 0
    assert result["critical"] == []


@posix
def test_app_installer_hash_mismatch_is_critical(tmp_path):
    result = run_upgrade(tmp_path, "hash-mismatch")
    assert result["critical"], result
    assert any("verification failure" in c for c in result["critical"])
    assert "ERROR|Critical verification failure" in joined(result)
    assert result["entries"][0]["Result"].startswith("FAIL")


@posix
def test_app_installer_signer_mismatch_is_critical(tmp_path):
    result = run_upgrade(tmp_path, "signer-mismatch")
    assert result["critical"], result
    assert any("verification failure" in c for c in result["critical"])


@posix
def test_app_installer_network_failure_is_not_critical(tmp_path):
    result = run_upgrade(tmp_path, "network")
    assert result["critical"] == []
    assert result["entries"][0]["Result"].startswith("FAIL")
    assert "non-critical" in joined(result)


@posix
def test_app_installer_records_authenticode_status_and_timestamp_signer(tmp_path):
    result = run_upgrade(tmp_path, "success")
    logs = joined(result)
    assert "Authenticode Status=Valid" in logs
    assert "timestamp signer=CN=Microsoft Time-Stamp Service" in logs
    signer = result["entries"][0]["Signer"]
    assert signer.startswith("Valid:")
    assert "timestamp signer: CN=Microsoft Time-Stamp Service" in signer
    assert result["entries"][0]["Result"].startswith("PASS")
    assert result["critical"] == []


def test_timestamp_signer_is_read_from_authenticode_result(tmp_path):
    body = r'''
$pkg = [IO.Path]::Combine($env:QA_TMP, 'bundle.msixbundle')
[IO.File]::WriteAllText($pkg, 'bundle')
function Get-AuthenticodeSignature {
    [CmdletBinding()] param($LiteralPath)
    [PSCustomObject]@{
        Status = 'Valid'
        SignerCertificate = [PSCustomObject]@{ Subject = 'CN=Microsoft Corporation'; Thumbprint = ('A' * 40) }
        TimeStamperCertificate = [PSCustomObject]@{ Subject = 'CN=Microsoft Time-Stamp Service' }
    }
}
$r = Test-WinMacOSAuthenticodeSignature -Path $pkg -SignaturePolicy 'require-valid' -ExpectedSigner 'CN=Microsoft Corporation'
Save-TestResult @{ status = [string]$r.Status; ts = [string]$r.TimestampSigner; passed = [bool]$r.Passed }
'''
    result = run_ps(tmp_path, [("lib/Common.psm1", "Get-WinMacOSTrustRecords"), ("lib/Common.psm1", "Test-WinMacOSAuthenticodeSignature")], SETUP + "\n" + body)
    assert result["passed"] is True
    assert result["status"] == "Valid"
    assert result["ts"] == "CN=Microsoft Time-Stamp Service"


def test_verification_marker_distinguishes_network_errors(tmp_path):
    body = r'''
$typed = $null
try { throw (New-WinMacOSVerificationException -Kind hash -Message 'SHA-256 mismatch') } catch { $typed = Test-WinMacOSVerificationFailure -ErrorRecord $_ }
$plain = $null
try { throw 'Unable to connect to the remote server' } catch { $plain = Test-WinMacOSVerificationFailure -ErrorRecord $_ }
Save-TestResult @{ typed = [bool]$typed; plain = [bool]$plain }
'''
    result = run_ps(tmp_path, [("lib/Common.psm1", "New-WinMacOSVerificationException"), ("lib/Common.psm1", "Test-WinMacOSVerificationFailure")], SETUP + "\n" + body)
    assert result["typed"] is True
    assert result["plain"] is False


LOADER = r'''
$tokens = $null; $errors = $null
$commonAst = [System.Management.Automation.Language.Parser]::ParseFile([IO.Path]::Combine($env:QA_SCRIPTS, 'lib/Common.psm1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Parse error loading Common.psm1' }
foreach ($wanted in @('Assert-WinMacOSNoReparsePoint','Assert-WinMacOSNotLink','Assert-WinMacOSSafeDeletePath','Close-WinMacOSSafeDeleteEntries','ConvertTo-WinMacOSComparablePath','Get-WinMacOSPathEntryKind','Get-WinMacOSReparseTag','Get-WinMacOSSafeDeleteRelativeParts','Initialize-WinMacOSDirectories','Initialize-WinMacOSSafeDeleteNative','New-WinMacOSAccessRuleObject','New-WinMacOSDirectorySecurityObject','New-WinMacOSSidObject','Open-WinMacOSSafeDeleteChain','Protect-WinMacOSBackupDirectory','Remove-WinMacOSHandleChildren','Remove-WinMacOSLinkOnly','Remove-WinMacOSSafeChildren','Remove-WinMacOSSafeItem','Remove-WinMacOSSafeItemHandle','Set-WinMacOSDirectoryAcl','Test-WinMacOSIsWindows','Test-WinMacOSPathWithinRoot','Test-WinMacOSSafeDeleteHandleMode','Write-WinMacOSAtomicText','Write-WinMacOSHandleRelativeText','Write-WinMacOSSafeDeleteLog')) {
  $found = @($commonAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $wanted }, $true))
  if ($found.Count -ne 1) { throw "Expected one function $wanted" }
  . ([scriptblock]::Create($found[0].Extent.Text))
}
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile([IO.Path]::Combine($env:QA_SCRIPTS, 'FirstLogon-Setup.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Parse error loading early marker helper' }
$found = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-WinMacOSEarlyFailureMarker' }, $true))
if ($found.Count -ne 1) { throw 'Expected early marker helper' }
. ([scriptblock]::Create($found[0].Extent.Text))
'''

def test_acl_lock_failure_writes_first_logon_failed(tmp_path):
    body = r'''
function Protect-WinMacOSScriptsDirectory { throw 'scripts ACL refused' }
function Protect-WinMacOSKitAcl { throw 'kit ACL refused' }
Set-Content -LiteralPath $doneMarker -Value 'status=ok' -Encoding UTF8
$section = Get-KitSection 'FirstLogon-Setup.ps1' "try {`n    Assert-WinMacOSFirstLogonCanContinue -Step 'securing kit scripts' -KeepLock" "Assert-WinMacOSFirstLogonCanContinue -Step 'starting first-logon' -KeepLock"
$threw = $false
try { . ([scriptblock]::Create($section)) } catch { $threw = $true }
Save-TestResult @{
    threw = $threw
    failed = [IO.File]::Exists($failedMarker)
    done = [IO.File]::Exists($doneMarker)
    text = $(if ([IO.File]::Exists($failedMarker)) { [IO.File]::ReadAllText($failedMarker) } else { '' })
}
'''
    result = run_ps(tmp_path, [], SETUP + "\n" + LOADER + body)
    assert result["threw"] is True
    assert result["failed"] is True
    assert result["done"] is False
    assert "ACL lock failed" in result["text"]


@posix
def test_theme_error_stream_is_critical(tmp_path):
    body = r'''
$criticalFailures = New-Object System.Collections.Generic.List[string]
$installedByKit = @()
function Set-WinMacOSCursorVerification { [CmdletBinding()] param([switch]$Clear) }
$themeScript = [IO.Path]::Combine($scriptsDir, 'Apply-MacOSTheme.ps1')
[IO.File]::WriteAllText($themeScript, "Write-Error 'theme registry write failed'`n")
$kitConfig = [PSCustomObject]@{ theme = 'dark' }
$section = Get-KitSection 'FirstLogon-Setup.ps1' '# 6. Apply macOS theme' '# 7. Agent OS Control'
. ([scriptblock]::Create($section))
Save-TestResult @{ critical = @($criticalFailures); logs = @($script:Logs) }
'''
    result = run_ps(tmp_path, [], SETUP + "\n" + body)
    assert result["critical"], result
    assert any("Apply-MacOSTheme" in c for c in result["critical"])
    assert "theme registry write failed" in " ".join(result["critical"])


def test_uninstall_winget_output_does_not_leak_into_return():
    common = Path(__file__).resolve().parents[2] / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts" / "lib" / "Common.psm1"
    text = common.read_text(encoding="utf-8")
    start = text.index("function Uninstall-PinnedWingetPackage")
    end = text.index("function Get-RegistryValueOrAbsent")
    body = text[start:end]
    assert "winget uninstall" in body
    assert "| Out-Host" in body
