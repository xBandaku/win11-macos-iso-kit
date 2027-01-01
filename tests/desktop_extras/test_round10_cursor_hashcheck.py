"""Cursor HashCheck: network failure stays non-critical; typed verification failure is critical."""

from __future__ import annotations

import hashlib

from ps_harness import run_ps
from test_conditional_security import CURSOR_REPORT, REPORT_FUNCTIONS, SETUP


FUNCS = REPORT_FUNCTIONS + [
    ("lib/Common.psm1", "New-WinMacOSVerificationException"),
    ("lib/Common.psm1", "Test-WinMacOSVerificationFailure"),
]


def run_case(tmp_path, case, throw_stmt):
    digest = hashlib.sha256(b"good cursor").hexdigest()
    body = CURSOR_REPORT.replace("@CASE@", case).replace("@DIGEST@", digest)
    body = body.replace("throw 'simulated download failure'", throw_stmt)
    prefix = (
        "$criticalFailures=New-Object System.Collections.Generic.List[string]\n"
        "$failedMarker=[IO.Path]::Combine($kitRoot,'state','first-logon.failed')\n"
        "[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($failedMarker))\n"
        "$trustEntries=New-Object System.Collections.Generic.List[object]"
    )
    body = body.replace("$trustEntries=New-Object System.Collections.Generic.List[object]", prefix, 1)
    body = body.replace("Save-TestResult @{", "Save-TestResult @{\n critical=@($criticalFailures.ToArray())\n", 1)
    call = ". ([scriptblock]::Create((Get-KitSection 'FirstLogon-Setup.ps1' '# Record actual cursor verification results and write the Trust Report.' 'Write-WinMacOSAtomicText -Path $doneMarker')))"
    body = body.replace(call, "try { " + call + " } catch { $script:Logs.Add([string]$_.Exception.Message) }", 1)
    return run_ps(tmp_path, FUNCS, SETUP + "\n" + body)


def test_cursor_network_failure_is_not_performed_and_not_critical(tmp_path):
    result = run_case(tmp_path, "download-failed", "throw 'simulated network failure'")
    assert result["recorded"]["HashCheck"] == "not performed", result
    assert result["critical"] == [], result
    dark = next(e for e in result["entries"] if e["Name"] == "Apple Cursor (Dark)")
    assert dark["HashCheck"] == "not performed", result


def test_cursor_typed_verification_failure_is_hashcheck_fail_and_critical(tmp_path):
    result = run_case(
        tmp_path,
        "download-failed",
        "throw (New-WinMacOSVerificationException -Kind hash -Message 'simulated cursor SHA-256 mismatch')",
    )
    assert result["recorded"]["HashCheck"] == "FAIL", result
    assert any("Cursor" in str(c) for c in result["critical"]), result
    dark = next(e for e in result["entries"] if e["Name"] == "Apple Cursor (Dark)")
    assert dark["HashCheck"] == "FAIL", result
