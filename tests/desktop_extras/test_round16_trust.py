"""Trust Report rechecks for installed Python and files without download pins."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path

import pytest
from ps_harness import SCRIPTS, run_ps

PSF = "CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US"
PYTHON_SOURCE = r"HKLM:\\SOFTWARE\\Python\\PythonCore\\3.12\\InstallPath"

FUNCS = [("lib/Common.psm1", n) for n in (
    "Get-WinMacOSAgentPathState",
    "Get-WinMacOSTrustRecords", "Get-WinMacOSDownloadPins", "Test-WinMacOSSameTrustPath",
    "New-WinMacOSVerificationException", "Test-WinMacOSAuthenticodeSignature",
    "Assert-WinMacOSTrustReportPath", "Write-WinMacOSCheckedTrustFile", "Write-WinMacOSTrustReport",
)]


def make_report(tmp_path: Path, case: str, source: str = "python", filename: str = "python.exe", policy: str = "require-valid"):
    kit = tmp_path / "kit"
    logs = kit / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    file = kit / filename
    file.write_bytes(b"installed executable")
    digest = hashlib.sha256(file.read_bytes()).hexdigest()
    url = "https://example.invalid/tool.exe"
    pin = {"id": "tool", "url": url, "sha256": digest, "signaturePolicy": "require-valid", "expectedSigner": PSF}
    pins = [pin]
    if case == "duplicate-pins":
        pins.append(dict(pin, id="other"))
    manifest = kit / "pins.json"
    manifest.write_text(json.dumps({"downloads": pins}))
    actual_source = PYTHON_SOURCE if source == "python" else url if source == "pinned" else "local:installed-file"
    entry = {
        "Name": filename, "Source": actual_source, "Version": "3.12",
        "Sha256": digest, "Policy": policy, "Result": "PASS", "FilePath": str(file),
    }
    if case == "different-signature-file":
        other = kit / "other" / filename
        other.parent.mkdir()
        other.write_bytes(file.read_bytes())
        entry["SignaturePath"] = str(other)
    if case == "explicit-signature":
        entry["SignaturePath"] = str(file)
    if case == "hash-mismatch":
        file.write_bytes(b"tampered executable")
    (tmp_path / "entry.json").write_text(json.dumps(entry))
    status = "HashMismatch" if case == "invalid-signature" else "NotSigned" if case == "unsigned" else "Valid"
    signer = "CN=Other Publisher" if case == "wrong-signer" else PSF
    body = r"""
$script:KitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$script:LogDir = [IO.Path]::Combine($script:KitRoot, 'logs')
$script:WinMacOSPsfSubject = '__PSF__'
function Initialize-WinMacOSDirectories {}
function Get-WinMacOSOpenSshSavedProfileMessage { [CmdletBinding()] param() }
function Write-WinMacOSLog { [CmdletBinding()] param($Message, $Level, $LogName) }
$script:ActualPins = (Get-Command Get-WinMacOSDownloadPins).ScriptBlock
function Get-WinMacOSDownloadPins {
 [CmdletBinding()] param([string]$ManifestPath)
 & $script:ActualPins -ManifestPath ([IO.Path]::Combine($env:QA_TMP, 'kit', 'pins.json'))
}
$script:Entry = [IO.File]::ReadAllText([IO.Path]::Combine($env:QA_TMP, 'entry.json')) | ConvertFrom-Json
function Get-AuthenticodeSignature {
 [CmdletBinding()] param([string]$LiteralPath)
 if ('__STATUS__' -eq 'NotSigned') { return [PSCustomObject]@{Status='NotSigned';SignerCertificate=$null} }
 [PSCustomObject]@{
   Status='__STATUS__'
   SignerCertificate=[PSCustomObject]@{Subject='__SIGNER__';Thumbprint='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'}
 }
}
$path = Write-WinMacOSTrustReport -Entries @($script:Entry) -LogsOnly
[IO.File]::WriteAllText($env:QA_RESULT, (ConvertTo-Json -InputObject @{report=[IO.File]::ReadAllText([string]$path)}))
"""
    body = body.replace("__PSF__", PSF).replace("__STATUS__", status).replace("__SIGNER__", signer)
    report = run_ps(tmp_path, FUNCS, body)["report"]
    fields = {}
    for line in report.splitlines():
        if " : " in line:
            k, v = line.split(" : ", 1)
            fields.setdefault(k.strip(), v.strip())
    return fields


@pytest.mark.parametrize("filename", ["python.exe", "pythonw.exe"])
@pytest.mark.parametrize("case", ["valid", "wrong-signer", "invalid-signature", "unsigned", "hash-mismatch", "different-signature-file"])
def test_python_trust_recheck_uses_psf_policy(tmp_path, filename, case):
    r = make_report(tmp_path, case, filename=filename)
    if case == "valid":
        assert r["Hash Check"] == "PASS", r
        assert r["Signature Check"] == "PASS", r
        assert PSF in r["Signer"], r
        assert r["Result"] == "PASS", r
    else:
        assert r["Result"].startswith("FAIL"), r
        if case == "hash-mismatch":
            assert r["Hash Check"].startswith("FAIL"), r
        else:
            assert r["Signature Check"].startswith("FAIL"), r
    assert "No unique download pin" not in json.dumps(r)


@pytest.mark.parametrize("policy", ["hash-only", "unknown"])
def test_python_cannot_downgrade_policy(tmp_path, policy):
    r = make_report(tmp_path, "explicit-signature", policy=policy)
    assert r["Signature Check"].startswith("FAIL"), r
    assert r["Result"].startswith("FAIL"), r


def test_python_source_rejects_other_executable(tmp_path):
    r = make_report(tmp_path, "valid", filename="other.exe")
    assert r["Signature Check"].startswith("FAIL"), r
    assert r["Result"].startswith("FAIL"), r


def test_python_source_matches_first_logon():
    src = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8-sig")
    assert src.count("Source    = '" + PYTHON_SOURCE + "'") == 2


@pytest.mark.parametrize("case", ["valid", "unsigned", "hash-mismatch"])
def test_other_unpinned_files_do_not_fail_for_missing_pin(tmp_path, case):
    r = make_report(tmp_path, case, source="local", filename="tool.exe")
    assert "download pin" not in json.dumps(r), r
    if case == "valid":
        assert r["Signature Check"].startswith("NOT VERIFIED"), r
        assert r["Result"].startswith("NOT VERIFIED"), r
    elif case == "unsigned":
        assert r["Signature Check"].startswith("FAIL"), r
        assert r["Result"].startswith("FAIL"), r
    else:
        assert r["Hash Check"].startswith("FAIL"), r
        assert r["Result"].startswith("FAIL"), r


def test_unpinned_hash_only(tmp_path):
    r = make_report(tmp_path, "valid", source="local", filename="tool.zip", policy="hash-only")
    assert r["Result"] == "PASS", r


@pytest.mark.parametrize("case", ["valid", "wrong-signer", "hash-mismatch", "duplicate-pins"])
def test_pinned_download_recheck_remains_strict(tmp_path, case):
    r = make_report(tmp_path, case, source="pinned", filename="tool.exe")
    if case == "valid":
        assert r["Result"] == "PASS", r
    else:
        assert r["Result"].startswith("FAIL"), r
