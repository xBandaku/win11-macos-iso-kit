"""Round 12: App Installer dep pre-check, (Default) registry reads, honest UA, bounded OpenSSH, GPT offset parser."""

from __future__ import annotations

import re
import struct
import subprocess
import uuid
import zlib
from pathlib import Path

import pytest

from ps_harness import run_ps

ROOT = Path(__file__).resolve().parents[2]
KIT = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"
SCRIPTS = KIT / "scripts"
RUN_VM = ROOT / "tests" / "ci" / "run-vm-install.sh"

DEP_SETUP = r"""
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Save-TestResult([object]$Data) {
    $Data | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $env:QA_RESULT -Encoding UTF8
}
function Get-KitSection([string]$Name, [string]$Start, [string]$End) {
    $raw = Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS, $Name)) -Raw
    $a = $raw.IndexOf($Start)
    if ($a -lt 0) { throw "Missing start marker in $Name : $Start" }
    $b = $raw.IndexOf($End, $a)
    if ($b -le $a) { throw "Missing end marker in $Name : $End" }
    return $raw.Substring($a, $b - $a)
}
$kitRoot = [IO.Path]::Combine($env:QA_TMP, 'kit')
$scriptsDir = [IO.Path]::Combine($kitRoot, 'scripts')
[void][IO.Directory]::CreateDirectory($scriptsDir)
$script:Logs = New-Object System.Collections.Generic.List[string]
$script:Critical = New-Object System.Collections.Generic.List[string]
$criticalFailures = $script:Critical
$trustEntries = New-Object System.Collections.Generic.List[object]
$script:DepInstalls = New-Object System.Collections.Generic.List[string]
$script:DepForceFlags = New-Object System.Collections.Generic.List[bool]
$script:BundleInstalls = 0
$wingetReady = $true
$manifest = Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS, 'download-pins.json')) -Raw | ConvertFrom-Json
$downloadPins = @{}
foreach ($d in $manifest.downloads) { $downloadPins[[string]$d.id] = $d }

function Write-WinMacOSLog {
    param([string]$Message, [string]$Level = 'INFO', [string]$LogName = 'first-logon.log')
    $script:Logs.Add("[$Level] $Message")
}
function Get-WinMacOSStagingDirectory { return [IO.Path]::Combine($env:QA_TMP, 'staging') }
function Initialize-WinMacOSStagingDirectory {
    $d = Get-WinMacOSStagingDirectory
    [void][IO.Directory]::CreateDirectory($d)
    return $d
}
function Clear-WinMacOSStagingDirectory {}
function Clear-WinMacOSCurrentTrustRecord {
    $records = [AppDomain]::CurrentDomain.GetData('Win11MacOS.TrustVerificationRecords')
    if ($null -ne $records) { $records.Remove('current') }
}
function Update-SessionPath { return $true }
function winget {
    param([Parameter(ValueFromRemainingArguments = $true)]$Args)
    if ($script:BundleInstalls -gt 0) { return 'v1.30.320' }
    return 'v1.6.10121'
}
function Invoke-SafeHttpsDownload {
    [CmdletBinding()] param($Url, $Destination, $ExpectedSha256)
    [IO.File]::WriteAllText($Destination, 'payload')
}
function Expand-Archive {
    [CmdletBinding()] param($LiteralPath, $DestinationPath, [switch]$Force)
    $x64 = [IO.Path]::Combine($DestinationPath, 'x64')
    [void][IO.Directory]::CreateDirectory($x64)
    foreach ($fn in @(
        'Microsoft.VCLibs.140.00_14.0.33519.0_x64.appx',
        'Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x64.appx',
        'Microsoft.WindowsAppRuntime.1.8_8000.616.304.0_x64.appx'
    )) {
        [IO.File]::WriteAllText([IO.Path]::Combine($x64, $fn), 'dep')
    }
}
function Test-WinMacOSAuthenticodeSignature {
    [CmdletBinding()] param($Path, $SignaturePolicy, $ExpectedSigner, $Pin, [switch]$FailClosed)
    return [PSCustomObject]@{
        Passed = $true
        Status = 'Valid'
        Signer = 'CN=Microsoft Corporation'
        TimestampSigner = 'CN=Microsoft Time-Stamp Service'
    }
}
"""

UPGRADE_FUNCS = [
    ("lib/Common.psm1", "New-WinMacOSVerificationException"),
    ("lib/Common.psm1", "Test-WinMacOSVerificationFailure"),
    ("FirstLogon-Setup.ps1", "Add-WinMacOSCriticalFailure"),
    ("FirstLogon-Setup.ps1", "Test-WinMacOSWingetAtLeast110"),
    ("FirstLogon-Setup.ps1", "Register-WinMacOSDownloadFailure"),
]


def test_app_installer_deps_skip_satisfied_and_force_shutdown_needed(tmp_path):
    body = DEP_SETUP + r"""
function Get-AppxPackage {
    param([string]$Name)
    if ($Name -eq 'Microsoft.VCLibs.140.00') {
        return @([PSCustomObject]@{ Name = $Name; Version = '14.0.33519.0'; Architecture = 'X64'; SignatureKind = 'Store'; Publisher = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'; PublisherId = '8wekyb3d8bbwe' })
    }
    if ($Name -eq 'Microsoft.VCLibs.140.00.UWPDesktop') {
        # Older version installed -> must NOT be skipped
        return @([PSCustomObject]@{ Name = $Name; Version = '14.0.30000.0'; Architecture = 'X64' })
    }
    if ($Name -eq 'Microsoft.WindowsAppRuntime.1.8') {
        # Wrong arch (X86) -> must NOT satisfy x64 requirement
        return @([PSCustomObject]@{ Name = $Name; Version = '8000.700.0.0'; Architecture = 'X86' })
    }
    return @()
}
function Add-AppxPackage {
    [CmdletBinding()] param($Path, [switch]$ForceApplicationShutdown)
    if ([string]$Path -like '*.appx') {
        $script:DepInstalls.Add([IO.Path]::GetFileName([string]$Path))
        $script:DepForceFlags.Add([bool]$ForceApplicationShutdown)
        return
    }
    $script:BundleInstalls++
}
$section = Get-KitSection 'FirstLogon-Setup.ps1' '# Upgrade outdated inbox App Installer' '# Agent-ready runtimes first'
. ([scriptblock]::Create($section))
Save-TestResult @{
    depInstalls = @($script:DepInstalls)
    depForceFlags = @($script:DepForceFlags)
    bundleInstalls = $script:BundleInstalls
    critical = @($criticalFailures)
    logs = @($script:Logs)
}
"""
    res = run_ps(tmp_path, UPGRADE_FUNCS, body)
    assert res["bundleInstalls"] == 1
    assert res["critical"] == []
    assert "Microsoft.VCLibs.140.00_14.0.33519.0_x64.appx" not in res["depInstalls"]
    assert "Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x64.appx" in res["depInstalls"]
    assert "Microsoft.WindowsAppRuntime.1.8_8000.616.304.0_x64.appx" in res["depInstalls"]
    assert all(res["depForceFlags"]), res["depForceFlags"]
    assert any("SKIP (already satisfied" in line and "Microsoft.VCLibs.140.00" in line for line in res["logs"])


def test_app_installer_needed_dep_failure_stays_critical(tmp_path):
    body = DEP_SETUP + r"""
function Get-AppxPackage {
    param([string]$Name)
    if ($Name -eq 'Microsoft.VCLibs.140.00') {
        return @([PSCustomObject]@{ Name = $Name; Version = '14.0.34000.0'; Architecture = 'Neutral' })
    }
    return @()
}
function Add-AppxPackage {
    [CmdletBinding()] param($Path, [switch]$ForceApplicationShutdown)
    if ([string]$Path -like '*.appx') {
        throw 'Deployment failed with HRESULT: 0x80073CF0'
    }
    $script:BundleInstalls++
}
$section = Get-KitSection 'FirstLogon-Setup.ps1' '# Upgrade outdated inbox App Installer' '# Agent-ready runtimes first'
. ([scriptblock]::Create($section))
Save-TestResult @{
    bundleInstalls = $script:BundleInstalls
    critical = @($criticalFailures)
}
"""
    res = run_ps(tmp_path, UPGRADE_FUNCS, body)
    assert res["bundleInstalls"] == 0
    assert len(res["critical"]) >= 1


def test_registry_default_value_allows_empty_string_and_default_label(tmp_path):
    body = r"""
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Save-TestResult([object]$Data) {
    $Data | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $env:QA_RESULT -Encoding UTF8
}
function Get-KitSection([string]$Name, [string]$Start, [string]$End) {
    $raw = Get-Content -LiteralPath ([IO.Path]::Combine($env:QA_SCRIPTS, $Name)) -Raw
    $a = $raw.IndexOf($Start)
    if ($a -lt 0) { throw "Missing start marker in $Name : $Start" }
    $b = $raw.IndexOf($End, $a)
    if ($b -le $a) { throw "Missing end marker in $Name : $End" }
    return $raw.Substring($a, $b - $a)
}
$rEmpty = Get-RegistryValueOrAbsent -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name ''
$rLabel = Get-RegistryValueOrAbsent -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name '(Default)'
$absent = [PSCustomObject]@{ Exists = $false; Value = $null; Kind = $null }
Restore-RegistryValueFromSnapshot -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name '' -Entry $absent
Restore-RegistryValueFromSnapshot -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name '(Default)' -Entry $absent
Remove-WinMacOSRegistryValue -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name ''
Remove-WinMacOSRegistryValue -Path 'HKCU:\Software\Win11MacOS_NonExistent_R12' -Name '(Default)'
Save-TestResult @{
    emptyExists = [bool]$rEmpty.Exists
    labelExists = [bool]$rLabel.Exists
}
"""
    res = run_ps(
        tmp_path,
        [
            ("lib/Common.psm1", "Get-RegistryValueOrAbsent"),
            ("lib/Common.psm1", "Remove-WinMacOSRegistryValue"),
            ("lib/Common.psm1", "Restore-RegistryValueFromSnapshot"),
        ],
        body,
    )
    assert res["emptyExists"] is False
    assert res["labelExists"] is False


def test_no_kit_script_calls_itemproperty_with_empty_name():
    for ps in list((ROOT / "iso-overlay").rglob("*.ps1")) + list((ROOT / "iso-overlay").rglob("*.psm1")):
        text = ps.read_text(encoding="utf-8")
        assert not re.search(r"(Get|Set|Remove)-ItemProperty[^\n]*-Name\s+(''|\"\")", text), ps


def test_safe_download_uses_honest_user_agent():
    common = (SCRIPTS / "lib" / "Common.psm1").read_text(encoding="utf-8")
    assert "-UserAgent 'Win11MacOS-ISO-Kit/1.2 (+https://github.com/xBandaku/win11-macos-iso-kit)'" in common
    # Never spoof a browser UA
    start = common.index("function Invoke-SafeHttpsDownload")
    block = common[start:start + 3500]
    for spoof in ("Mozilla/", "Chrome/", "Firefox/", "Safari/", "Edg/"):
        assert spoof not in block


def test_openssh_is_bounded_and_non_critical():
    fl = (SCRIPTS / "FirstLogon-Setup.ps1").read_text(encoding="utf-8")
    assert "Start-Process -FilePath $psExe" in fl
    assert "$openSshProc.WaitForExit($openSshTimeoutSec * 1000)" in fl
    assert "$openSshProc.Kill()" in fl
    assert "OpenSSH.Server (Windows Capability)" in fl
    # Direct synchronous call must be gone
    assert "& (Join-Path $scriptsDir 'Enable-OpenSSH.ps1')" not in fl


def _build_windows_gpt(path: Path, sector_size: int) -> list[tuple[int, int]]:
    # Windows layout: ESP (2 MiB), MSR (1 MiB), Windows Data (4 MiB), WinRE (2 MiB)
    mib = 1024 * 1024
    total_bytes = 16 * mib
    total_lbas = total_bytes // sector_size
    first_usable = 34 if sector_size == 512 else 6
    specs = [
        ("C12A7328-F81F-11D2-BA4B-00A0C93EC93B", 1 * mib, 2 * mib, "EFI system partition"),
        ("E3C9E316-0B5C-4DB8-817D-F92DF00215AE", 3 * mib, 1 * mib, "Microsoft reserved partition"),
        ("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", 4 * mib, 4 * mib, "Basic data partition"),
        ("DE94BBA4-06D1-4D40-A16A-BFD50179D6AC", 8 * mib, 2 * mib, "Windows recovery environment"),
    ]
    expected: list[tuple[int, int]] = []
    with open(path, "wb") as f:
        f.truncate(total_bytes)
        mbr = bytearray(512)
        mbr[446 + 4] = 0xEE
        struct.pack_into("<I", mbr, 446 + 8, 1)
        struct.pack_into("<I", mbr, 446 + 12, min(total_lbas - 1, 0xFFFFFFFF))
        mbr[510:512] = b"\x55\xaa"
        f.seek(0)
        f.write(mbr)

        entries = bytearray(128 * 128)
        for idx, (tg, off_b, sz_b, name) in enumerate(specs):
            s_lba = off_b // sector_size
            e_lba = (off_b + sz_b) // sector_size - 1
            expected.append((off_b, sz_b))
            o = idx * 128
            entries[o:o + 16] = uuid.UUID(tg).bytes_le
            entries[o + 16:o + 32] = uuid.uuid4().bytes_le
            struct.pack_into("<Q", entries, o + 32, s_lba)
            struct.pack_into("<Q", entries, o + 40, e_lba)
            nm = name.encode("utf-16le")
            entries[o + 56:o + 56 + len(nm)] = nm
        f.seek(2 * sector_size)
        f.write(entries)

        hdr = bytearray(sector_size)
        hdr[0:8] = b"EFI PART"
        struct.pack_into("<I", hdr, 8, 0x00010000)
        struct.pack_into("<I", hdr, 12, 92)
        struct.pack_into("<Q", hdr, 24, 1)
        struct.pack_into("<Q", hdr, 32, total_lbas - 1)
        struct.pack_into("<Q", hdr, 40, first_usable)
        struct.pack_into("<Q", hdr, 48, total_lbas - first_usable)
        hdr[56:72] = uuid.uuid4().bytes_le
        struct.pack_into("<Q", hdr, 72, 2)
        struct.pack_into("<I", hdr, 80, 128)
        struct.pack_into("<I", hdr, 84, 128)
        struct.pack_into("<I", hdr, 88, zlib.crc32(entries) & 0xFFFFFFFF)
        struct.pack_into("<I", hdr, 16, zlib.crc32(hdr[:92]) & 0xFFFFFFFF)
        f.seek(sector_size)
        f.write(hdr)
    return expected


@pytest.mark.parametrize("sector_size", [512, 4096])
def test_live_nbd_gpt_offsets_parses_windows_layout(tmp_path, sector_size):
    img = tmp_path / f"win-{sector_size}.img"
    expected = _build_windows_gpt(img, sector_size)
    script_text = RUN_VM.read_text(encoding="utf-8")
    a = script_text.index("LIVE_NBD_BOUNDED_CAP_BYTES=")
    b = script_text.index("evidence_on_disk()")
    funcs = tmp_path / "funcs.sh"
    # Replace sudo dd with plain dd for unprivileged pytest run
    body = script_text[a:b].replace("sudo dd ", "dd ")
    funcs.write_text(
        f'WORK="{tmp_path}"\nlog_action() {{ printf "LOG:%s\\n" "$*" >&2; }}\n' + body,
        encoding="utf-8",
    )
    cmd = f'source "{funcs}" && live_nbd_gpt_offsets "{img}" && live_nbd_gpt_offsets "{img}" >/dev/null'
    p = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    got = [tuple(int(x) for x in line.split()) for line in p.stdout.strip().splitlines() if line.strip()]
    assert got == expected
    # Raw header probe must be logged exactly once even across two calls
    probes = [line for line in p.stderr.splitlines() if "Live NBD raw GPT header probe" in line]
    assert len(probes) == 1, probes
    assert "EFI PART" in probes[0]
