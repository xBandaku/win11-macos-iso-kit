#Requires -Version 5.1
<#
.SYNOPSIS
    Clean one-click wipe and recreation of the isolated agent browser profile directory.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-AgentBrowserResetElevated {
    $resetElevated = $true
    try {
        $resetIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $resetPrincipal = New-Object System.Security.Principal.WindowsPrincipal($resetIdentity)
        $resetElevated = $resetPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) -or
                         ($resetIdentity.User.Value -eq 'S-1-5-18')
    } catch {
        # Unknown elevation state: do not delete inside the user's profile.
        $resetElevated = $true
    }
    return $resetElevated
}

if (Test-AgentBrowserResetElevated) {
    Write-Host 'The browser profile was not reset because this PowerShell window is elevated or its elevation could not be determined. No changes were made. Run Reset-AgentBrowserProfile.ps1 from a normal (non-admin) PowerShell window.'
    exit 1
}

$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force

$profileRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'
$profileDir = Join-Path $profileRoot 'browser-profile'
Write-WinMacOSLog -Message "Resetting isolated agent browser profile: $profileDir" -LogName 'browser-debug.log'

# Stop only browser processes using this isolated profile directory
Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -and $_.CommandLine -like "*WinMacOS-Agent\browser-profile*"
} | ForEach-Object {
    $exe = [string]$_.ExecutablePath
    $created = $_.CreationDate
    Stop-WinMacOSVerifiedProcess -ProcessId $_.ProcessId -ExpectedPath $exe -ExpectedStartTime $created
}

Start-Sleep -Milliseconds 500

if (Test-Path -LiteralPath $profileDir) {
    try {
        $removed = Remove-WinMacOSSafeItem -Path $profileDir -Root $profileRoot -LogName 'browser-debug.log' -ErrorAction Stop
    } catch {
        throw "Browser profile reset refused or failed; profile was not recreated: $_"
    }
    if (-not $removed) {
        throw "Browser profile still exists after deletion; profile was not recreated: $profileDir"
    }
}
New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

Write-WinMacOSLog -Message 'Isolated agent browser profile wiped and recreated cleanly.' -LogName 'browser-debug.log'
