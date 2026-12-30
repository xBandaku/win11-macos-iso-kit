#Requires -Version 5.1
<#
.SYNOPSIS
    Enables, disables, or reports the Win11 macOS hot corners helper.
.DESCRIPTION
    Top-left opens Task View; bottom-right shows the desktop.
    With no switch, toggles the current state.
#>
[CmdletBinding(DefaultParameterSetName = 'Toggle')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Enable')]
    [switch]$Enable,
    [Parameter(Mandatory = $true, ParameterSetName = 'Disable')]
    [switch]$Disable,
    [Parameter(Mandatory = $true, ParameterSetName = 'Status')]
    [switch]$Status,
    [Parameter(Mandatory = $true, ParameterSetName = 'Initialize')]
    [switch]$Initialize
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Extras.psm1') -Force

if ($Status) {
    $task = Get-XHotTask
    $path = Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent') 'hotcorners') 'config.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'hotcorners\config.json'
    }
    Write-Output ("Hot corners task : " + $(if ($task) { [string]$task.State } else { 'NotInstalled' }))
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Output ("Hot corners config: " + $(if ($cfg.enabled) { 'Enabled' } else { 'Disabled' }))
    }
    if ($task) {
        foreach ($a in @($task.Actions)) {
            Write-Output "Program           : $($a.Execute) $($a.Arguments)"
        }
    }
    return
}


function Test-ToggleHotCornersBlocked {
    Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -ErrorAction Stop
    $root = Split-Path -Parent $PSScriptRoot
    $agent = Join-Path $root 'agent-control'
    $venv = Join-Path $agent 'venv'
    $usesVenv = $false
    foreach ($entry in @($venv, (Join-Path $agent 'install-failed'))) {
        try {
            [void][System.IO.File]::GetAttributes($entry)
            $usesVenv = $true
        } catch {
            $ex = $_.Exception
            while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
            if (-not ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException])) {
                $usesVenv = $true
            }
        }
    }
    $task = Get-XHotTask
    if ($task) {
        foreach ($action in @($task.Actions)) {
            if ($null -ne $action -and $null -ne $action.PSObject.Properties['Execute']) {
                try {
                    $execute = [System.IO.Path]::GetFullPath(([string]$action.Execute).Trim('"'))
                    if ($execute.StartsWith($venv + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $usesVenv = $true
                    }
                } catch { $usesVenv = $true }
            }
        }
    }
    if (-not $usesVenv) { return $false }
    $reason = Get-WinMacOSAgentEnableBlockReason -Root $root
    if (-not $reason) { return $false }
    $message = "Hot corners were not enabled: $reason"
    try { Write-XLog -Message $message -Level 'WARN' } catch {}
    Write-Host $message
    return $true
}

$requestedAction = $null
try {
    if ($Initialize) {
        if (Test-ToggleHotCornersBlocked) { return }
        Enable-XHotCorners -Initial
    } else {
        if ($Enable) {
            $requestedAction = 'Enable'
        } elseif ($Disable) {
            $requestedAction = 'Disable'
        } else {
            $task = Get-XHotTask
            if ($task -and [string]$task.State -ne 'Disabled') {
                $requestedAction = 'Disable'
            } else {
                $requestedAction = 'Enable'
            }
        }
        if ($requestedAction -eq 'Enable') {
            if (Test-ToggleHotCornersBlocked) { return }
            Enable-XHotCorners
        } else {
            Disable-XHotCorners
        }
    }
} catch {
    $failure = $_
    $accessDenied = $false
    $ex = $failure.Exception
    while ($null -ne $ex) {
        if ($ex -is [System.UnauthorizedAccessException] -or
            $ex.HResult -eq -2147024891 -or
            $ex.Message -match '(?i)access.*denied|access is denied|unauthorized|requested operation requires elevation') {
            $accessDenied = $true
            break
        }
        $ex = $ex.InnerException
    }

    $isAdmin = $false
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $isAdmin = (New-Object System.Security.Principal.WindowsPrincipal($identity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {}

    if ($accessDenied -and -not $isAdmin -and $requestedAction -and -not $Initialize) {
        try {
            Write-XLog -Message 'Changing hot corners requires administrator rights; requesting elevation.' -Level 'WARN'
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $argList = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -' + $requestedAction
            $elevated = Start-Process -FilePath $ps -ArgumentList $argList -Verb RunAs -Wait -PassThru -ErrorAction Stop
            if ([int]$elevated.ExitCode -ne 0) {
                throw "Elevated hot corners toggle exited with code $($elevated.ExitCode)."
            }
            exit 0
        } catch {
            $switchName = if ($requestedAction -eq 'Disable') { '-Disable' } else { '-Enable' }
            $friendly = 'Changing hot corners needs administrator rights. Run this command from an elevated PowerShell window: powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Win11MacOS\scripts\Toggle-HotCorners.ps1" ' + $switchName
            Write-Host $friendly
            try { Write-XLog -Message $friendly -Level 'WARN' } catch {}
            exit 1
        }
    }

    Write-XLog -Message "Could not change hot corners: $failure" -Level 'ERROR'
    if ($Initialize) { exit 0 }
    exit 1
}
