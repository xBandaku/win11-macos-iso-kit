#Requires -Version 5.1
<#
.SYNOPSIS
    Enables, disables, or reports optional Cmd-style shortcuts through PowerToys Keyboard Manager.
.DESCRIPTION
    Off by default. With no switch (as launched from the Start Menu), toggles the current state.
    Registry and file snapshots are stored under C:\Win11MacOS\backup.
#>
[CmdletBinding(DefaultParameterSetName = 'Toggle')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Enable')]
    [switch]$Enable,
    [Parameter(Mandatory = $true, ParameterSetName = 'Disable')]
    [switch]$Disable,
    [Parameter(Mandatory = $true, ParameterSetName = 'Status')]
    [switch]$Status
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Extras.psm1') -Force

if ($Status) {
    $on = [bool](Get-XFlag 'CmdEnabled' $false)
    $path = Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\Keyboard Manager\default.json'
    Write-Output ("Cmd-style shortcuts : " + $(if ($on) { 'Enabled' } else { 'Disabled' }))
    Write-Output "Keyboard Manager    : $path"
    return
}

try {
    if ($Enable) {
        Enable-XCmdShortcuts
    } elseif ($Disable) {
        Disable-XCmdShortcuts
    } elseif ([bool](Get-XFlag 'CmdEnabled' $false)) {
        Disable-XCmdShortcuts
    } else {
        Enable-XCmdShortcuts
    }
} catch {
    Write-XLog -Message "Could not change Cmd-style shortcuts: $_" -Level 'ERROR'
    exit 1
}
