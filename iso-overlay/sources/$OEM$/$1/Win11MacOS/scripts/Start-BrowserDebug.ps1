#Requires -Version 5.1
<#
.SYNOPSIS
    Launches an isolated agent browser profile with CDP bound strictly to 127.0.0.1:9222.
    Never touches personal Chrome/Edge default profiles and never binds to all interfaces.
#>
[CmdletBinding()]
param(
    [ValidateSet('auto', 'playwright', 'chrome', 'edge')]
    [string]$Browser = 'auto',
    [ValidateRange(1024, 65535)]
    [int]$Port = 9222
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force

# Strictly isolated agent browser profile directory (never personal Chrome/Edge default profile)
$profileDir = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent\browser-profile'
if (-not (Test-Path -LiteralPath $profileDir)) {
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
}

function Find-PlaywrightChromium {
    $pwRoot = Join-Path $env:LOCALAPPDATA 'ms-playwright'
    if (Test-Path -LiteralPath $pwRoot) {
        $exe = Get-ChildItem -Path $pwRoot -Filter 'chrome.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    return $null
}

function Find-Chrome {
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        $(if ($pf86) { Join-Path $pf86 'Google\Chrome\Application\chrome.exe' } else { $null }),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    )
    return ($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1)
}

function Find-Edge {
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $candidates = @(
        $(if ($pf86) { Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe' } else { $null }),
        (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe')
    )
    return ($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1)
}

$exePath = $null
switch ($Browser) {
    'playwright' { $exePath = Find-PlaywrightChromium }
    'chrome'     { $exePath = Find-Chrome }
    'edge'       { $exePath = Find-Edge }
    'auto' {
        $exePath = Find-PlaywrightChromium
        if (-not $exePath) { $exePath = Find-Chrome }
        if (-not $exePath) { $exePath = Find-Edge }
    }
}

if (-not $exePath) {
    throw "No supported Chromium/Edge binary found for -Browser '$Browser'."
}

$args = @(
    "--user-data-dir=`"$profileDir`"",
    '--remote-debugging-address=127.0.0.1',
    "--remote-debugging-port=$Port",
    '--no-first-run',
    '--no-default-browser-check'
)

Write-WinMacOSLog -Message "Launching isolated agent browser ($exePath) on 127.0.0.1:$Port with profile $profileDir" -LogName 'browser-debug.log'
Start-Process -FilePath $exePath -ArgumentList $args
