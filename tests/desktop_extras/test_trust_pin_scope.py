"""Download pin inference must be scoped to the downloaded file."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "scripts"
COMMON = SCRIPTS / "lib" / "Common.psm1"
PWSH = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
PSF = "CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US"


PRELUDE = r"""
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = $env:PIN_TEST_ROOT
$script:KitRoot = Join-Path $root 'kit'
$staged = Join-Path $root 'staging'
$downloads = Join-Path $root 'downloads'
New-Item -ItemType Directory -Path $staged,$downloads -Force | Out-Null
$env:TEMP = Join-Path $root 'forbidden-temp'
$env:TMP = $env:TEMP
$env:LOCALAPPDATA = ''
$env:USERPROFILE = ''
$downloaded = Join-Path $downloads 'deps.zip'
$python = Join-Path $downloads 'python.exe'
[IO.File]::WriteAllText($python,'python')

function Initialize-WinMacOSStagingDirectory { return $staged }
function Invoke-WebRequest {
 [CmdletBinding()] param([switch]$UseBasicParsing,[string]$Uri,[string]$OutFile,[string]$UserAgent)
 if ($env:PIN_DOWNLOAD_FAIL -eq '1') { throw 'simulated download failure' }
 [IO.File]::WriteAllText($OutFile,'downloaded content')
}
function Get-AuthenticodeSignature {
 [CmdletBinding()] param([string]$LiteralPath)
 $status = if ($env:PIN_UNSIGNED -eq '1') { 'NotSigned' } else { 'Valid' }
 $cert = if ($status -eq 'Valid') { [PSCustomObject]@{ Subject=$env:PIN_PSF; Thumbprint=('A' * 40) } } else { $null }
 return [PSCustomObject]@{ Status=$status; SignerCertificate=$cert; TimeStamperCertificate=$null }
}
function Start-TestDownload {
 Invoke-SafeHttpsDownload -Url 'https://example.invalid/deps.zip' -Destination $downloaded -ExpectedSha256 $env:PIN_HASH
}
"""


def run(tmp_path: Path, body: str, policy="hash-only", **env_extra):
    assert PWSH
    kit = tmp_path / "kit"
    kit.mkdir()
    content = b"downloaded content"
    digest = hashlib.sha256(content).hexdigest()
    pin = {
        "id": "deps",
        "url": "https://example.invalid/deps.zip",
        "sha256": digest,
        "signaturePolicy": policy,
    }
    if policy == "require-valid":
        pin["expectedSigner"] = "CN=Another Publisher"
    data = json.dumps({"downloads": [pin]})
    (kit / "scripts").mkdir()
    (kit / "scripts" / "download-pins.json").write_text(data)

    src = COMMON.read_text(encoding="utf-8")
    names = [
        "Get-WinMacOSTrustRecords", "Test-FileSha256", "New-WinMacOSVerificationException",
        "Invoke-SafeHttpsDownload", "Get-WinMacOSDownloadPins", "Test-WinMacOSSameTrustPath",
        "Clear-WinMacOSCurrentTrustRecord", "Test-WinMacOSAuthenticodeSignature",
    ]
    funcs = []
    for n in names:
        m = re.search(r"(?ms)^function " + n + r" \{\n.*?^\}", src)
        assert m, n
        funcs.append(m.group(0))
    script = tmp_path / "test.ps1"
    script.write_text(PRELUDE + "\n".join(funcs) + "\n" + body, encoding="utf-8")
    env = dict(os.environ, PIN_TEST_ROOT=str(tmp_path), PIN_HASH=digest, PIN_PSF=PSF)
    env.update(env_extra)
    res = subprocess.run([PWSH, "-NoProfile", "-NonInteractive", "-File", str(script)],
                         env=env, capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stderr + "\n" + res.stdout
    return json.loads(res.stdout.strip().splitlines()[-1])


def test_python_require_valid_succeeds_after_hash_only_download(tmp_path):
    data = run(tmp_path, r"""
Start-TestDownload
$r = Test-WinMacOSAuthenticodeSignature -Path $python -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -FailClosed
$records = Get-WinMacOSTrustRecords
[PSCustomObject]@{
 passed=$r.Passed
 downloadSignature=$records['url:https://example.invalid/deps.zip'].SignatureCheck
 pendingPath=$records['current'].FilePath
 downloaded=$downloaded
} | ConvertTo-Json -Compress
""")
    assert data["passed"] is True
    assert data["downloadSignature"] == "not performed"
    assert data["pendingPath"] == data["downloaded"]


@pytest.mark.parametrize("mode", ["inferred", "explicit", "equivalent-path"])
def test_matching_file_with_different_policy_throws_typed_exception(tmp_path, mode):
    if mode == "explicit":
        call = """$pin = @((Get-WinMacOSDownloadPins).Values)[0]
        $null = Test-WinMacOSAuthenticodeSignature -Path $python -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -Pin $pin -FailClosed"""
    elif mode == "equivalent-path":
        call = """$equivalent = Join-Path (Join-Path $downloads '..') 'downloads/deps.zip'
        $null = Test-WinMacOSAuthenticodeSignature -Path $equivalent -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -FailClosed"""
    else:
        call = """$null = Test-WinMacOSAuthenticodeSignature -Path $downloaded -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -FailClosed"""
    body = """
Start-TestDownload
$kind = ''
$message = ''
try {
""" + call + r"""
} catch {
 $ex = $_.Exception
 while ($ex -and -not $ex.Data.Contains('WinMacOSVerificationFailure')) { $ex = $ex.InnerException }
 if ($ex) { $kind = [string]$ex.Data['WinMacOSVerificationFailure'] }
 $message = $_.Exception.Message
}
$records = Get-WinMacOSTrustRecords
[PSCustomObject]@{kind=$kind; message=$message; hasCurrent=$records.ContainsKey('current')} | ConvertTo-Json -Compress
"""
    data = run(tmp_path, body)
    assert data["kind"] == "policy", data
    assert "Signature policy does not match the download pin" in data["message"]
    if mode != "explicit":
        assert data["hasCurrent"] is False


@pytest.mark.parametrize("complete", [False, True])
def test_different_file_does_not_inherit_download_pin(tmp_path, complete):
    body = "Start-TestDownload\n"
    if complete:
        body += """$own = Test-WinMacOSAuthenticodeSignature -Path $downloaded -SignaturePolicy hash-only -FailClosed
if (-not $own.Passed) { throw 'download verification failed' }
"""
    body += r"""
$r = Test-WinMacOSAuthenticodeSignature -Path $python -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -FailClosed
$records = Get-WinMacOSTrustRecords
$downloadRecord = $records['url:https://example.invalid/deps.zip']
[PSCustomObject]@{
 passed=$r.Passed
 hasCurrent=$records.ContainsKey('current')
 recorded=$downloadRecord.SignatureCheck
 signer=$downloadRecord.Signer
} | ConvertTo-Json -Compress
"""
    data = run(tmp_path, body)
    assert data["passed"] is True
    if complete:
        assert data["hasCurrent"] is False
        assert str(data["recorded"]).startswith("not required")
    else:
        assert data["recorded"] == "not performed"


def test_unsigned_python_still_fails_after_hash_only_download(tmp_path):
    data = run(tmp_path, r"""
Start-TestDownload
Clear-WinMacOSCurrentTrustRecord
$failed = $false
try {
 $null = Test-WinMacOSAuthenticodeSignature -Path $python -SignaturePolicy require-valid -ExpectedSigner $env:PIN_PSF -FailClosed
} catch { $failed = $true }
$hashOnly = Test-WinMacOSAuthenticodeSignature -Path $downloaded -SignaturePolicy hash-only
[PSCustomObject]@{failed=$failed; hasCurrent=(Get-WinMacOSTrustRecords).ContainsKey('current')} | ConvertTo-Json -Compress
""", PIN_UNSIGNED="1")
    assert data == {"failed": True, "hasCurrent": False}


def test_extracted_file_with_explicit_pin_updates_and_clears_download_record(tmp_path):
    data = run(tmp_path, r"""
Start-TestDownload
$pin = @((Get-WinMacOSDownloadPins).Values)[0]
$r = Test-WinMacOSAuthenticodeSignature -Path $python -SignaturePolicy hash-only -Pin $pin -FailClosed
$records = Get-WinMacOSTrustRecords
[PSCustomObject]@{
 passed=$r.Passed
 hasCurrent=$records.ContainsKey('current')
 recorded=$records['url:https://example.invalid/deps.zip'].SignatureCheck
} | ConvertTo-Json -Compress
""")
    assert data["passed"] is True
    assert data["hasCurrent"] is False
    assert str(data["recorded"]).startswith("not required")


def test_failed_download_clears_previous_current_record(tmp_path):
    data = run(tmp_path, r"""
Start-TestDownload
$env:PIN_DOWNLOAD_FAIL = '1'
$failed = $false
try { Start-TestDownload } catch { $failed = $true }
[PSCustomObject]@{failed=$failed; hasCurrent=(Get-WinMacOSTrustRecords).ContainsKey('current')} | ConvertTo-Json -Compress
""")
    assert data == {"failed": True, "hasCurrent": False}
