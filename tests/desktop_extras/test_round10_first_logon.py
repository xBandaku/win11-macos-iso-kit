"""Round 10: Python signer criticality, dependency failures, early marker reparse safety."""

from __future__ import annotations

import os

import pytest

from ps_harness import run_ps

posix = pytest.mark.skipif(os.name == "nt", reason="uses POSIX symlinks")

SETUP = r"""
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
function Save-TestResult($Object) {
    [IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Object -Depth 8))
}
"""

loader = r"""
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
"""

ACL_FUNCS = [("FirstLogon-Setup.ps1", "Write-WinMacOSEarlyFailureMarker")]


def test_acl_lock_failure_writes_marker_without_following_links(tmp_path):
    body = r"""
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
    logs = @($script:Logs)
    text = $(if ([IO.File]::Exists($failedMarker)) { [IO.File]::ReadAllText($failedMarker) } else { '' })
}
"""
    result = run_ps(tmp_path, [], SETUP + "\n" + loader + body)
    assert result["threw"] is True
    assert result["failed"] is True
    assert result["done"] is False
    assert "ACL lock failed" in result["text"]


@posix
@pytest.mark.parametrize("plant", ["state-link", "failed-link", "done-link", "kit-link"])
def test_early_marker_refuses_planted_reparse_point(tmp_path, plant):
    body = r"""
function Protect-WinMacOSScriptsDirectory { throw 'scripts ACL refused' }
function Protect-WinMacOSKitAcl { throw 'kit ACL refused' }
$outside = [IO.Path]::Combine($env:QA_TMP, 'outside')
[void][IO.Directory]::CreateDirectory($outside)
$outsideFile = [IO.Path]::Combine($outside, 'target.txt')
[IO.File]::WriteAllText($outsideFile, 'outside-original')
$plant = $env:QA_PLANT
if ($plant -eq 'state-link') {
    Remove-Item -LiteralPath $stateDir -Recurse -Force
    New-Item -ItemType SymbolicLink -Path $stateDir -Target $outside | Out-Null
} elseif ($plant -eq 'failed-link') {
    New-Item -ItemType SymbolicLink -Path $failedMarker -Target $outsideFile | Out-Null
} elseif ($plant -eq 'done-link') {
    New-Item -ItemType SymbolicLink -Path $doneMarker -Target $outsideFile | Out-Null
} elseif ($plant -eq 'kit-link') {
    $real = [IO.Path]::Combine($env:QA_TMP, 'real-kit')
    Move-Item -LiteralPath $kitRoot -Destination $real
    New-Item -ItemType SymbolicLink -Path $kitRoot -Target $real | Out-Null
}
$section = Get-KitSection 'FirstLogon-Setup.ps1' "try {`n    Assert-WinMacOSFirstLogonCanContinue -Step 'securing kit scripts' -KeepLock" "Assert-WinMacOSFirstLogonCanContinue -Step 'starting first-logon' -KeepLock"
$threw = $false
try { . ([scriptblock]::Create($section)) } catch { $threw = $true }
$outsideText = [IO.File]::ReadAllText($outsideFile)
$outsideNames = @(Get-ChildItem -LiteralPath $outside -Force | ForEach-Object { $_.Name })
Save-TestResult @{
    threw = $threw
    outsideText = $outsideText
    outsideNames = $outsideNames
    logs = @($script:Logs)
}
"""
    os.environ["QA_PLANT"] = plant
    try:
        result = run_ps(tmp_path, [], SETUP + "\n" + loader + body)
    finally:
        os.environ.pop("QA_PLANT", None)
    assert result["threw"] is True
    assert result["outsideText"] == "outside-original"
    assert "target.txt" in result["outsideNames"]
    assert "first-logon.failed" not in result["outsideNames"]
    assert any("Could not record first-logon.failed safely" in line for line in result["logs"])


def test_python_fail_result_is_critical(tmp_path):
    body = r"""
$criticalFailures = New-Object System.Collections.Generic.List[string]
$trustEntries = New-Object System.Collections.Generic.List[object]
$trustEntries.Add([PSCustomObject]@{
    Name = 'Python python.exe'
    HashCheck = 'not applicable'
    Result = 'FAIL (Authenticode verification failed)'
})
$section = Get-KitSection 'FirstLogon-Setup.ps1' 'foreach ($entry in $trustEntries)' 'try {'
. ([scriptblock]::Create($section))
Save-TestResult @{ critical = @($criticalFailures); logs = @($script:Logs) }
"""
    result = run_ps(tmp_path, [], SETUP + "\n" + body)
    assert result["critical"], result
    assert any("Python python.exe" in c for c in result["critical"])


def test_python_pass_result_is_not_critical(tmp_path):
    body = r"""
$criticalFailures = New-Object System.Collections.Generic.List[string]
$trustEntries = New-Object System.Collections.Generic.List[object]
$trustEntries.Add([PSCustomObject]@{
    Name = 'Python python.exe'
    HashCheck = 'not applicable'
    Result = 'PASS (Authenticode valid, Python Software Foundation)'
})
$section = Get-KitSection 'FirstLogon-Setup.ps1' 'foreach ($entry in $trustEntries)' 'try {'
. ([scriptblock]::Create($section))
Save-TestResult @{ critical = @($criticalFailures) }
"""
    result = run_ps(tmp_path, [], SETUP + "\n" + body)
    assert result["critical"] == []


def test_staging_file_is_typed_verification_failure(tmp_path):
    body = r"""
$target = [IO.Path]::Combine($env:QA_TMP, 'not-a-dir')
[IO.File]::WriteAllText($target, 'file')
$typed = $false
$message = ''
try {
    $null = Get-WinMacOSStagingEntryState -Path $target
} catch {
    $message = $_.Exception.Message
    $typed = Test-WinMacOSVerificationFailure -ErrorRecord $_
}
Save-TestResult @{ typed = [bool]$typed; message = $message }
"""
    result = run_ps(
        tmp_path,
        [("lib/Common.psm1", "Get-WinMacOSStagingEntryState"), ("lib/Common.psm1", "Test-WinMacOSVerificationFailure"), ("lib/Common.psm1", "New-WinMacOSVerificationException")],
        SETUP + "\n" + body,
    )
    assert result["typed"] is True
    assert "not a directory" in result["message"]
