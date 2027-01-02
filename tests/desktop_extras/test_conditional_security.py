"""Behavioral checks for token labels, Files signing, cursor reports, and browser cleanup."""

from __future__ import annotations

import hashlib
import json
import os

import pytest

from ps_harness import ROOT, SCRIPTS, run_ps

SUBJECT = "CN=Yair Aichenbaum, O=Yair Aichenbaum, L=Baltimore, S=Maryland, C=US"
THUMBPRINT = "8CE51C0995500AE31A86F9D62454D6F8129A57D6"
posix = pytest.mark.skipif(os.name == "nt", reason="uses POSIX mock tools")

SAFE = [("lib/Common.psm1", n) for n in (
    "Write-WinMacOSSafeDeleteLog", "ConvertTo-WinMacOSComparablePath", "Get-WinMacOSPathEntryKind",
    "Test-WinMacOSPathWithinRoot", "Assert-WinMacOSSafeDeletePath", "Remove-WinMacOSLinkOnly",
    "Remove-WinMacOSSafeChildren", "Remove-WinMacOSSafeItem",
    "Test-WinMacOSSafeDeleteHandleMode",
)]

SETUP = r"""
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$script:KitRoot = $kitRoot
$script:LogDir = [IO.Path]::Combine($kitRoot, 'logs')
$assetsDir = [IO.Path]::Combine($kitRoot, 'assets')
$agentRoot = [IO.Path]::Combine($kitRoot, 'agent-control')
$tokenFile = [IO.Path]::Combine($agentRoot, 'secrets', 'token')
$logName = 'test.log'
foreach ($d in @($kitRoot, $script:LogDir, [IO.Path]::Combine($assetsDir, 'cursors'), [IO.Path]::Combine($agentRoot, 'secrets'))) {
    [void][IO.Directory]::CreateDirectory($d)
}
function Join-Path {
    param([Parameter(Position=0)][string]$Path, [Parameter(Position=1)][string]$ChildPath)
    Microsoft.PowerShell.Management\Join-Path -Path $Path -ChildPath $ChildPath.Replace('\', '/')
}
$script:Logs = New-Object System.Collections.Generic.List[string]
$script:Events = New-Object System.Collections.Generic.List[string]
function Write-WinMacOSLog {
    [CmdletBinding()] param($Message, $Level='INFO', $LogName)
    $script:Logs.Add([string]$Message)
}
function Get-KitText([string]$Name) { [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_SCRIPTS, $Name)) }
function Get-KitSection([string]$Name, [string]$Start, [string]$End) {
    $text = Get-KitText $Name
    $a = $text.IndexOf($Start, [StringComparison]::Ordinal)
    Check ($a -ge 0) ('Missing start marker in ' + $Name + ': ' + $Start)
    $b = $text.IndexOf($End, $a, [StringComparison]::Ordinal)
    Check ($b -gt $a) ('Missing end marker in ' + $Name + ': ' + $End)
    return $text.Substring($a, $b-$a)
}
function Get-OuterStatement([string]$Name, [string]$Marker) {
    $tokens=$null; $errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseInput((Get-KitText $Name),[ref]$tokens,[ref]$errors)
    Check (-not $errors.Count) ('Parse errors in ' + $Name)
    $found=@($ast.EndBlock.Statements | Where-Object { $_.Extent.Text.Contains($Marker) } | Sort-Object { $_.Extent.Text.Length })
    Check ($found.Count -gt 0) ('Missing statement in ' + $Name + ': ' + $Marker)
    return $found[0].Extent.Text
}
function Save-TestResult($Object) {
    [IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject $Object -Depth 10))
}
"""


def run(tmp_path, functions, body):
    return run_ps(tmp_path, functions, SETUP + "\n" + body)


def pins():
    data = json.loads((SCRIPTS / "download-pins.json").read_text(encoding="utf-8"))
    return {p["id"]: p for p in data["downloads"]}


TOKEN_CASES = [
    ("success", 0, 0, "High", 0),
    ("set-failed", 5, 0, "High", 0),
    ("medium-label", 0, 0, "Medium", 0),
    ("low-label", 0, 0, "Low", 0),
    ("missing-label", 0, 0, "", 0),
    ("no-sacl-misleading-dacl", 0, 0, "DaclOnly", 0),
    ("read-failed", 0, 3, "High", 0),
    ("cannot-start-rotation", 0, 0, "High", 5),
    ("cannot-start-rotation-read-failed", 0, 3, "High", 5),
]


@posix
@pytest.mark.parametrize("script", ["Install-AgentControl.ps1", "Toggle-AgentControl.ps1"])
@pytest.mark.parametrize("case,set_exit,read_exit,label,medium_exit", TOKEN_CASES, ids=[c[0] for c in TOKEN_CASES])
def test_token_requires_verified_high_integrity(tmp_path, script, case, set_exit, read_exit, label, medium_exit):
    (tmp_path / "label.txt").write_text("High")
    (tmp_path / "mock.json").write_text(json.dumps(dict(
        set_exit=set_exit, read_exit=read_exit, label=label, medium_exit=medium_exit)))
    bindir = tmp_path / "bin"
    bindir.mkdir()
    tool = bindir / "icacls.exe"
    tool.write_text(
        "#!/usr/bin/env python3\n"
        "import os,sys,json,pathlib\n"
        "base=pathlib.Path(os.environ['QA_TMP'])\n"
        "cfg=json.loads((base/'mock.json').read_text())\n"
        "p=base/'label.txt'\n"
        "a=sys.argv[1:]\n"
        "if '/setintegritylevel' in a:\n"
        " level=a[a.index('/setintegritylevel')+1]\n"
        " if level=='Medium':\n"
        "  if cfg['medium_exit']: sys.exit(cfg['medium_exit'])\n"
        "  p.write_text('Medium'); sys.exit(0)\n"
        " p.write_text(cfg['label']); sys.exit(cfg['set_exit'])\n"
        "sys.stderr.write('unexpected icacls readback')\n"
        "sys.exit(99)\n"
    )
    tool.chmod(0o755)
    venv = tmp_path / "python-mock"
    venv.write_text("#!/bin/sh\necho '" + "N" * 43 + "'\n")
    venv.chmod(0o755)
    token = tmp_path / "kit/agent-control/secrets/token"
    token.parent.mkdir(parents=True)
    token.write_text("original-token")
    body = r"""
$env:PATH=[IO.Path]::Combine($env:QA_TMP,'bin')+[IO.Path]::PathSeparator+$env:PATH
$venvPython=[IO.Path]::Combine($env:QA_TMP,'python-mock')
$RotateToken=$true
$parserName='@SCRIPT@'
$pt=$null; $pe=$null
$pa=[System.Management.Automation.Language.Parser]::ParseFile([IO.Path]::Combine($env:QA_SCRIPTS,$parserName),[ref]$pt,[ref]$pe)
Check (-not $pe.Count) ('Parse error in '+$parserName)
$pf=@($pa.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-WinMacOSHighIntegritySddl'},$true))
Check ($pf.Count -eq 1) 'Missing SDDL parser'
. ([scriptblock]::Create($pf[0].Extent.Text))

function Get-WinMacOSTokenLabelSddl {
 param([Parameter(Mandatory=$true)][string]$Path)
 Check ($Path -eq $tokenFile) 'Requested integrity label for the wrong file'
 $script:Events.Add('read-label')
 $cfg=Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_TMP,'mock.json')) -Raw | ConvertFrom-Json
 if($cfg.read_exit -ne 0){throw 'simulated Win32 label read failure'}
 $level=[IO.File]::ReadAllText([IO.Path]::Combine($env:QA_TMP,'label.txt'))
 switch($level){
  'High' {return 'S:(ML;;NW;;;HI)'}
  'Medium' {return 'S:(ML;;NW;;;ME)'}
  'Low' {return 'S:(ML;;NW;;;LW)'}
  'DaclOnly' {return 'D:(A;;FA;;;HI)'}
  default {return 'D:(A;;FA;;;SY)'}
 }
}
function Get-Acl { throw 'Get-Acl must not be used to read the integrity label' }
function Set-RestrictedAcl { [CmdletBinding()] param($Path,$OwnerPermission,[switch]$IncludeAdministrators) }
function Stop-AgentTasks { $script:Events.Add('stop') }
function Start-AgentTasks { $script:Events.Add('start') }
function Stop-ScheduledTask { [CmdletBinding()] param($TaskName) $script:Events.Add('stop') }
function Get-ScheduledTask { [CmdletBinding()] param($TaskName) [PSCustomObject]@{TaskName=$TaskName} }
function Disable-ScheduledTask { [CmdletBinding()] param($TaskName) $script:Events.Add('disable:' + $TaskName) }
function Get-CimInstance { [CmdletBinding()] param([Parameter(Position=0)]$ClassName) }
function Stop-Process { [CmdletBinding()] param($Id,[switch]$Force) throw 'Unexpected process stop' }
$name='@SCRIPT@'
$marker=if($name -eq 'Install-AgentControl.ps1'){'/setintegritylevel High'}else{'if ($RotateToken) {'}
if ($name -eq 'Install-AgentControl.ps1') {
 $venvDir = [IO.Path]::Combine($env:QA_TMP, 'kit/agent-control/venv')
 foreach ($fn in @('Get-WinMacOSVenvEntryState','Test-WinMacOSExecutableInVenv','Get-WinMacOSInstallTasks','Disable-WinMacOSInstallTask','Get-WinMacOSVenvProcesses','Stop-WinMacOSVenvProcesses')) {
   $defs=@($pa.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn},$true))
   Check ($defs.Count -eq 1) ('Missing helper ' + $fn)
   . ([scriptblock]::Create($defs[0].Extent.Text))
 }
}
$code=Get-OuterStatement $name $marker
if ($name -eq 'Install-AgentControl.ps1') {
 # The installer now wraps all steps in one failure handler; test the inner token block.
 $tokens2=$null; $errors2=$null
 $ast2=[System.Management.Automation.Language.Parser]::ParseInput((Get-KitText $name),[ref]$tokens2,[ref]$errors2)
 Check (-not $errors2.Count) 'Parse error in installer'
 $tokenBlocks=@($ast2.FindAll({param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Extent.Text.Contains($marker)},$true) | Sort-Object { $_.Extent.Text.Length })
 Check ($tokenBlocks.Count -gt 0) 'Missing token security block'
 $code=$tokenBlocks[0].Extent.Text
}
# A successful rotation exits the script. Record that exit and continue to save results.
$code=$code.Replace('exit 0', '$script:Events.Add(''exit 0'')')
$failed=$false
try { . ([scriptblock]::Create($code)) } catch { $failed=$true; $script:Events.Add('error:' + $_.Exception.Message) }
Save-TestResult @{failed=$failed; events=@($script:Events.ToArray()); logs=@($script:Logs.ToArray())}
""".replace("@SCRIPT@", script)
    result = run(tmp_path, SAFE, body)
    assert "read-label" in result["events"] or case == "set-failed", result
    if case == "success" or (case == "cannot-start-rotation" and script == "Install-AgentControl.ps1"):
        assert not result["failed"], result
        assert token.exists()
        if script == "Toggle-AgentControl.ps1":
            assert len(token.read_text()) == 43 and token.read_text() != "N" * 43
            assert "start" in result["events"]
    elif case == "cannot-start-rotation":
        assert result["failed"], result
        assert token.read_text() == "original-token"
        assert (tmp_path / "label.txt").read_text() == "High"
        assert "start" not in result["events"]
        assert any("original token was not changed" in s for s in result["logs"])
    else:
        assert result["failed"], result
        assert not token.exists(), result
        assert "start" not in result["events"], result
        assert sum(s.startswith("disable:") for s in result["events"]) == 2, result
        assert any("unverified token was removed" in s for s in result["logs"]), result


@pytest.mark.parametrize("case", ["exact", "partial-subject", "different-subject", "case-change", "wrong-thumbprint", "invalid-signature"])
def test_files_requires_exact_publisher_and_certificate(tmp_path, case):
    p = pins()["files-community-fallback"]
    assert p["expectedSigner"] == SUBJECT
    assert p["expectedThumbprint"] == THUMBPRINT
    assert p["signaturePolicy"] == "require-valid"
    caller = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    assert any("Test-WinMacOSAuthenticodeSignature -Path $dlPath" in l and "-Pin $filesPin" in l
               for l in caller.splitlines())
    subject, thumb, status = SUBJECT, THUMBPRINT, "Valid"
    if case == "partial-subject":
        subject = "CN=Yair Aichenbaum, O=Yair Aichenbaum"
    elif case == "different-subject":
        subject = SUBJECT.replace("S=Maryland", "S=Virginia")
    elif case == "case-change":
        subject = SUBJECT.lower()
    elif case == "wrong-thumbprint":
        thumb = "0" * 40
    elif case == "invalid-signature":
        status = "HashMismatch"
    (tmp_path / "sig.json").write_text(json.dumps(dict(subject=subject, thumb=thumb, status=status)))
    (tmp_path / "package.msixbundle").write_text("test package")
    result = run(tmp_path, [
        ("lib/Common.psm1", "Get-WinMacOSTrustRecords"),
        ("lib/Common.psm1", "Test-WinMacOSAuthenticodeSignature"),
    ], r"""
$manifest=Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS,'download-pins.json')) -Raw | ConvertFrom-Json
$pin=@($manifest.downloads | Where-Object { $_.id -eq 'files-community-fallback' })[0]
$mock=Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_TMP,'sig.json')) -Raw | ConvertFrom-Json
function Get-AuthenticodeSignature {
 [CmdletBinding()] param($LiteralPath)
 [PSCustomObject]@{Status=$mock.status; SignerCertificate=[PSCustomObject]@{Subject=$mock.subject;Thumbprint=$mock.thumb}}
}
$failed=$false
try {
 $null=Test-WinMacOSAuthenticodeSignature -Path ([IO.Path]::Combine($env:QA_TMP,'package.msixbundle')) -SignaturePolicy 'require-valid' -ExpectedSigner $pin.expectedSigner -Pin $pin -FailClosed
} catch { $failed=$true }
Save-TestResult @{failed=$failed}
""")
    assert result["failed"] is (case != "exact")


CURSOR_REPORT = r"""
function Initialize-WinMacOSDirectories { }
function Get-WinMacOSStagingDirectory { return 'staging' }
function Clear-WinMacOSStagingDirectory { }
function Clear-WinMacOSCurrentTrustRecord {
    $records = [AppDomain]::CurrentDomain.GetData('Win11MacOS.TrustVerificationRecords')
    if ($null -ne $records) { $records.Remove('current') }
}
function Invoke-SafeHttpsDownload {
 [CmdletBinding()] param($Url,$Destination,$ExpectedSha256)
 throw 'simulated download failure'
}
$manifest=Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS,'download-pins.json')) -Raw | ConvertFrom-Json
$downloadPins=@{}
foreach($p in $manifest.downloads){$downloadPins[[string]$p.id]=$p}
$cursorAssetDir=[IO.Path]::Combine($assetsDir,'cursors')
$cursorZipName='macOS-Windows.zip'
$digest='@DIGEST@'
foreach($id in @('apple-cursor-dark','apple-cursor-light')) { $downloadPins[$id].sha256=$digest }
$cursorUrls=@{}
$cursorExpectedHashes=@{}
foreach($pair in @(@('macOS-Windows.zip','apple-cursor-dark'),@('macOS-White-Windows.zip','apple-cursor-light'))) {
 $cursorUrls[$pair[0]]=[string]$downloadPins[$pair[1]].url
 $cursorExpectedHashes[$pair[0]]=[string]$downloadPins[$pair[1]].sha256
}
$dark=[IO.Path]::Combine($cursorAssetDir,'macOS-Windows.zip')
$light=[IO.Path]::Combine($cursorAssetDir,'macOS-White-Windows.zip')
$case='@CASE@'
if($case -in @('pass','changed-later','removed-later','report-wrong-path','report-missing')) {
 [IO.File]::WriteAllText($dark,'good cursor')
}
if($case -eq 'mismatch') { [IO.File]::WriteAllText($dark,'bad cursor') }
if($case -eq 'pass') {[IO.File]::WriteAllText($light,'bad light cursor')}
Set-WinMacOSCursorVerification -Clear
if($case -notin @('no-record','tampered-file-no-record')) {
 . ([scriptblock]::Create((Get-KitSection 'Apply-MacOSTheme.ps1' '$cursorZip = Join-Path $cursorAssetDir $cursorZipName' ([string][char]10 + 'if ($cursorVerified) {'))))
}
if($case -eq 'changed-later') {[IO.File]::WriteAllText($dark,'changed after verification')}
if($case -eq 'removed-later') {[IO.File]::Delete($dark)}
$trustEntries=New-Object System.Collections.Generic.List[object]
$doneMarker=[IO.Path]::Combine($kitRoot,'first-logon.done')
if($case -eq 'report-wrong-path') {
 function Write-WinMacOSTrustReport { [CmdletBinding()] param($Entries) return [IO.Path]::Combine($kitRoot,'Desktop','Win11MacOS Trust Report.txt') }
}
if($case -eq 'report-missing') {
 function Write-WinMacOSTrustReport { [CmdletBinding()] param($Entries) return [IO.Path]::Combine($kitRoot,'logs','trust-report.txt') }
}
$recordPath=[IO.Path]::Combine($script:LogDir,'cursor-verification.json')
$before=Get-WinMacOSCursorVerification
if($case -like 'tampered-file*') {
 $fake=[PSCustomObject]@{
   Url=[string]$downloadPins['apple-cursor-dark'].url
   Sha256=$digest
   HashCheck='PASS'
   Result='PASS (forged file record)'
 }
 [IO.File]::WriteAllText($recordPath,(ConvertTo-Json -InputObject $fake))
}
. ([scriptblock]::Create((Get-KitSection 'FirstLogon-Setup.ps1' '# Record actual cursor verification results and write the Trust Report.' 'Write-WinMacOSAtomicText -Path $doneMarker')))
$report=[IO.Path]::Combine($script:LogDir,'trust-report.txt')
$content=if(Test-Path -LiteralPath $report){[IO.File]::ReadAllText($report)}else{''}
Save-TestResult @{
 recorded=$before
 entries=@($trustEntries.ToArray() | Select-Object Name,HashCheck,Result)
 report=$content
 logs=@($script:Logs.ToArray())
}
"""

REPORT_FUNCTIONS = [("lib/Common.psm1", n) for n in (
    "Get-WinMacOSAgentPathState",
    "Write-WinMacOSAtomicText", "Get-WinMacOSTrustRecords", "Test-FileSha256",
    "Set-WinMacOSCursorVerification", "Get-WinMacOSCursorVerification",
    "Assert-WinMacOSTrustReportPath", "Write-WinMacOSCheckedTrustFile", "Write-WinMacOSTrustReport",
)]


def cursor_run(tmp_path, case):
    digest = hashlib.sha256(b"good cursor").hexdigest()
    return run(tmp_path, REPORT_FUNCTIONS, CURSOR_REPORT.replace("@CASE@", case).replace("@DIGEST@", digest))


def report_entries(report):
    out = {}
    for block in report.split("Name            : ")[1:]:
        fields = {}
        for line in ("Name            : " + block).splitlines():
            if ":" in line:
                key, value = line.split(":", 1)
                fields[key.strip()] = value.strip()
        out[fields.get("Name", "")] = fields
    return out


@pytest.mark.parametrize("case", ["pass", "mismatch", "download-failed", "no-record", "changed-later", "removed-later"])
def test_cursor_trust_report_uses_actual_verification(tmp_path, case):
    result = cursor_run(tmp_path, case)
    entries = {e["Name"]: e for e in result["entries"]}
    dark = entries["Apple Cursor (Dark)"]
    report = report_entries(result["report"])
    assert "Apple Cursor (Dark)" in report, result
    actual = report["Apple Cursor (Dark)"]
    if case == "pass":
        assert result["recorded"]["HashCheck"] == "PASS"
        assert dark["HashCheck"] == "PASS"
        assert actual["Hash Check"] == "PASS"
        assert actual["Result"].startswith("PASS")
        assert report["Apple Cursor (Light)"]["Result"].startswith("FAIL")
    elif case in ("mismatch", "changed-later", "removed-later"):
        assert actual["Hash Check"].startswith("FAIL"), result
        assert actual["Result"].startswith("FAIL")
        if case == "mismatch":
            assert result["recorded"]["HashCheck"] == "FAIL"
            assert dark["HashCheck"] == "FAIL"
    elif case == "download-failed":
        assert result["recorded"]["HashCheck"] == "not performed"
        assert dark["Result"].startswith("FAIL")
        assert actual["Result"].startswith("FAIL")
        assert actual["Hash Check"] != "PASS"
    else:
        assert dark["HashCheck"] == "not performed"
        assert actual["Hash Check"] == "not performed"
        assert actual["Result"].startswith("NOT VERIFIED")
    assert "PASS (SHA-256 pinned)" not in result["report"]
    expected = "Wrote Trust Report to " + str(tmp_path / "kit/logs/trust-report.txt")
    assert expected in result["logs"], result


@pytest.mark.parametrize("case", ["report-wrong-path", "report-missing"])
def test_first_logon_rejects_wrong_or_missing_trust_report(tmp_path, case):
    result = cursor_run(tmp_path, case)
    assert any(s.startswith("Could not write Trust Report:") for s in result["logs"]), result
    assert not any(s.startswith("Wrote Trust Report to ") for s in result["logs"]), result


def test_uninstall_removes_primary_and_secondary_trust_reports(tmp_path):
    logs = tmp_path / "kit/logs"
    logs.mkdir(parents=True)
    (logs / "trust-report.txt").write_text("report")
    (logs / "cursor-verification.json").write_text("{}")
    (logs / "keep.log").write_text("keep")
    run(tmp_path, SAFE, r"""
. ([scriptblock]::Create((Get-OuterStatement 'Uninstall-MacOSTheme.ps1' 'foreach ($reportName in @(' + "'trust-report.txt'" + ', ' + "'cursor-verification.json'" + ')) {')))
""")
    assert not (logs / "trust-report.txt").exists()
    assert not (logs / "cursor-verification.json").exists()
    assert (logs / "keep.log").read_text() == "keep"
    text = (SCRIPTS / "Uninstall-MacOSTheme.ps1").read_text(encoding="utf-8")
    assert text.count("'Win11MacOS Trust Report.txt'") == 2


@pytest.mark.parametrize("mode", ["elevated", "standard", "unknown", "not-requested"])
def test_purge_browser_profile_respects_elevation(tmp_path, mode):
    if mode == "unknown" and os.name == "nt":
        pytest.skip("uses Linux to exercise failed Windows elevation detection")
    profile = tmp_path / "local/WinMacOS-Agent/browser-profile"
    profile.mkdir(parents=True)
    (profile / "data.txt").write_text("browser data")
    sibling = profile.parent / "keep.txt"
    sibling.write_text("keep")
    body = r"""
$PurgeBrowserProfile=$true
$script:agentRestoreFailures=0
$script:Deletes=New-Object System.Collections.Generic.List[string]
$script:RealDelete=(Get-Command Remove-WinMacOSSafeItem).ScriptBlock
function Remove-WinMacOSSafeItem {
 [CmdletBinding()] param([string]$Path,[string[]]$Root,[switch]$FileOnly,[string]$LogName)
 $script:Deletes.Add($Path+'|'+($Root -join ','))
 & $script:RealDelete -Path $Path -Root $Root -FileOnly:$FileOnly -LogName $LogName
}
"""
    funcs = list(SAFE)
    if mode == "unknown":
        funcs.append(("Uninstall-AgentControl.ps1", "Test-AgentUninstallElevated"))
    else:
        body += "function Test-AgentUninstallElevated { return $" + ("true" if mode in ("elevated", "not-requested") else "false") + " }\n"
    if mode == "not-requested":
        body += "$PurgeBrowserProfile=$false\n"
    body += r"""
$browserProfileLeft=$false
$purgeCode=Get-OuterStatement 'Uninstall-AgentControl.ps1' 'if ($PurgeBrowserProfile) {'
$printed=@(. ([scriptblock]::Create($purgeCode)) 6>&1 | ForEach-Object { [string]$_ })
$end=Get-KitText 'Uninstall-AgentControl.ps1'
$a=$end.IndexOf('if ($script:agentRestoreFailures -gt 0) {', [StringComparison]::Ordinal)
Check ($a -ge 0) 'Missing final status block'
$global:LASTEXITCODE=7
. ([scriptblock]::Create($end.Substring($a)))
Save-TestResult @{
 left=$browserProfileLeft
 failures=$script:agentRestoreFailures
 exitCode=$global:LASTEXITCODE
 deletes=@($script:Deletes.ToArray())
 logs=@($script:Logs.ToArray())
 printed=@($printed)
}
"""
    result = run(tmp_path, funcs, body)
    assert result["failures"] == 0, result
    assert result["exitCode"] == 0, result
    assert sibling.read_text() == "keep"
    if mode == "standard":
        assert not profile.exists()
        assert not result["left"]
        assert result["deletes"] == [str(profile) + "|" + str(profile.parent)]
    else:
        assert (profile / "data.txt").read_text() == "browser data"
        assert result["deletes"] == []
        if mode == "not-requested":
            assert not result["left"]
            assert result["printed"] == []
        else:
            assert result["left"]
            command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\\Win11MacOS\\scripts\\Reset-AgentBrowserProfile.ps1"'
            assert command in result["printed"], result
            assert any(command in s and "left in place" in s for s in result["logs"]), result


def test_elevation_detection_includes_administrators_system_and_unknown_state():
    text = (SCRIPTS / "Uninstall-AgentControl.ps1").read_text(encoding="utf-8")
    start = text.index("function Test-AgentUninstallElevated {")
    end = text.index("if (Test-AgentUninstallElevated) {\n", start)
    block = text[start:end]
    assert "WindowsBuiltInRole]::Administrator" in block
    assert "'S-1-5-18'" in block
    assert block.count("$purgeElevated = $true") == 2



@pytest.mark.parametrize("script", ["Install-AgentControl.ps1", "Toggle-AgentControl.ps1"])
def test_token_sddl_parser_requires_high_mandatory_label_with_no_write_up(tmp_path, script):
    cases = {
        "S:(ML;;NW;;;HI)": True,
        "S:(ML;;NW;;;S-1-16-12288)": True,
        "S:(ML;;0x1;;;HI)": True,
        "S:(ML;;0x00000003;;;S-1-16-12288)": True,
        "S:(ML;;NWNR;;;HI)": True,
        "S:(ML;;NRNW;;;HI)": True,
        "O:SYG:SYD:(A;;FA;;;SY)S:(ML;CI;NW;;;HI)": True,
        "S:(ML;;;;;HI)": False,
        "S:(ML;;NR;;;HI)": False,
        "S:(ML;;NX;;;HI)": False,
        "S:(ML;;NRNX;;;HI)": False,
        "S:(ML;;0x6;;;HI)": False,
        "S:(ML;;NW;;;ME)": False,
        "S:(ML;;NW;;;LW)": False,
        "S:(ML;;NW;;;S-1-16-8192)": False,
        "S:(ML;;NW;;;SY)": False,
        "D:(ML;;NW;;;HI)": False,
        "D:(ML;;NW;;;HI)S:(ML;;NW;;;ME)": False,
        "S:(A;;NW;;;HI)": False,
        "S:(ML;IO;NW;;;HI)": False,
        "S:(ML;;NW;;;HI)(ML;;NW;;;LW)": False,
        "S:(ML;;NW;;;HI": False,
        "S:(ML;;NWXX;;;HI)": False,
        "": False,
    }
    (tmp_path / "sddl-cases.json").write_text(json.dumps(list(cases)), encoding="utf-8")
    result = run(tmp_path, [(script, "Test-WinMacOSHighIntegritySddl"), (script, "Get-WinMacOSTokenLabelSddl")], r"""
$cases=Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_TMP,'sddl-cases.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
$values=New-Object System.Collections.Generic.List[bool]
foreach($s in @($cases)) {
 $values.Add([bool](Test-WinMacOSHighIntegritySddl -Sddl ([string]$s)))
}
Save-TestResult @{values=@($values.ToArray())}
""")
    assert dict(zip(cases, result["values"])) == cases


@pytest.mark.parametrize("case,expected", [
    ("tampered-file", "FAIL (cursor download failed:"),
    ("tampered-file-no-record", "NOT VERIFIED"),
])
def test_cursor_trust_report_ignores_tampered_log_file(tmp_path, case, expected):
    result = cursor_run(tmp_path, case)
    assert (tmp_path / "kit/logs/cursor-verification.json").exists()
    dark = report_entries(result["report"])["Apple Cursor (Dark)"]
    assert dark["Hash Check"] == "not performed", result
    assert dark["Result"].startswith(expected), result
    assert "forged file record" not in result["report"]


def test_cursor_memory_records_survive_module_reimport(tmp_path):
    common = str(SCRIPTS / "lib" / "Common.psm1")
    script = r"""
$ErrorActionPreference = 'Stop'
$source=[IO.File]::ReadAllText($env:QA_SCRIPTS + '/lib/Common.psm1')
$tokens=$null; $errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseInput($source,[ref]$tokens,[ref]$errors)
Check (-not $errors.Count) 'Common module does not parse'
$functions=@($ast.EndBlock.Statements | Where-Object {
 $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
 $_.Name -in @('Get-WinMacOSTrustRecords','Set-WinMacOSCursorVerification','Get-WinMacOSCursorVerification')
} | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine
$module=[IO.Path]::Combine($env:QA_TMP,'CursorMemory.psm1')
[IO.File]::WriteAllText($module,$functions + [Environment]::NewLine + 'Export-ModuleMember -Function Set-WinMacOSCursorVerification,Get-WinMacOSCursorVerification')
Import-Module $module -Force
Set-WinMacOSCursorVerification -Clear
$initial=Get-WinMacOSCursorVerification
$child={
 param($m)
 Import-Module $m -Force -Global
 Set-WinMacOSCursorVerification -Url 'https://example.invalid/cursor.zip' -Sha256 ('a'*64) -HashCheck 'FAIL' -Result 'FAIL (cursor SHA-256 mismatch)'
}
& $child $module
Import-Module $module -Force
$saved=Get-WinMacOSCursorVerification
Set-WinMacOSCursorVerification -Clear
$after=Get-WinMacOSCursorVerification
Save-TestResult @{initial=$initial; saved=$saved; after=$after}
"""
    result = run(tmp_path, REPORT_FUNCTIONS, script)
    assert result == {
        "initial": None,
        "saved": {
            "Url": "https://example.invalid/cursor.zip",
            "Sha256": "a" * 64,
            "HashCheck": "FAIL",
            "Result": "FAIL (cursor SHA-256 mismatch)",
        },
        "after": None,
    }
