#Requires -Version 5.1
<#
.SYNOPSIS
    Light consumer bloat cleanup only. Preserves all OS security, update, and firewall components.
#>
[CmdletBinding()]
param(
    [ValidateSet('Machine', 'User', 'All')]
    [string]$Scope = 'All'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories

$Allowlist = @(
    'Clipchamp.Clipchamp',
    'Microsoft.BingNews',
    'Microsoft.BingWeather',
    'Microsoft.MicrosoftSolitaireCollection',
    'MicrosoftTeams',
    'MSTeams',
    'Microsoft.GetHelp',
    'Microsoft.Getstarted',
    'Microsoft.MicrosoftOfficeHub',
    'Microsoft.People',
    'Microsoft.WindowsFeedbackHub',
    'Microsoft.WindowsMaps',
    'Microsoft.ZuneMusic',
    'Microsoft.ZuneVideo',
    'Microsoft.PowerAutomateDesktop',
    'Microsoft.Todos',
    'Microsoft.549981C3F5F10'
)

$DenylistPatterns = @(
    '^Microsoft\.WindowsStore$',
    '^Microsoft\.StorePurchaseApp$',
    '^Microsoft\.DesktopAppInstaller$',
    '^Microsoft\.WindowsTerminal$',
    '^Microsoft\.WindowsNotepad$',
    '^Microsoft\.ScreenSketch$',
    '^Microsoft\.SecHealthUI$',
    '^Microsoft\.Paint$',
    '^Microsoft\.WindowsCalculator$',
    '^Microsoft\.Windows\.Photos$',
    '^Microsoft\.MicrosoftEdge\.Stable$',
    'WebView2',
    'VCLibs',
    'UI\.Xaml',
    'WindowsAppRuntime',
    'NET\.Native'
)

function Test-PackageSafeToRemove {
    param([string]$Name)
    if ($Allowlist -notcontains $Name) {
        return $false
    }
    foreach ($pat in $DenylistPatterns) {
        if ($Name -match $pat) {
            return $false
        }
    }
    return $true
}

$removedPackages = New-Object System.Collections.Generic.List[string]

if ($Scope -in @('Machine', 'All')) {
    Write-WinMacOSLog -Message 'Running machine-scope consumer provisioned package cleanup.' -LogName 'debloat.log'
    try {
        $provisioned = Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue
        foreach ($pkg in $provisioned) {
            if (Test-PackageSafeToRemove -Name $pkg.DisplayName) {
                try {
                    Remove-AppxProvisionedPackage -Online -PackageName $pkg.PackageName -ErrorAction Stop | Out-Null
                    $removedPackages.Add("provisioned:$($pkg.DisplayName)")
                    Write-WinMacOSLog -Message "Removed provisioned package: $($pkg.DisplayName)" -LogName 'debloat.log'
                } catch {
                    Write-WinMacOSLog -Message "Could not remove provisioned $($pkg.DisplayName): $_" -Level 'WARN' -LogName 'debloat.log'
                }
            }
        }
    } catch {
        Write-WinMacOSLog -Message "Provisioned package enumeration failed: $_" -Level 'WARN' -LogName 'debloat.log'
    }
}

if ($Scope -in @('User', 'All')) {
    Write-WinMacOSLog -Message 'Running user-scope consumer package & tips cleanup.' -LogName 'debloat.log'
    try {
        $userApps = Get-AppxPackage -ErrorAction SilentlyContinue
        foreach ($app in $userApps) {
            if (Test-PackageSafeToRemove -Name $app.Name) {
                try {
                    Remove-AppxPackage -Package $app.PackageFullName -ErrorAction Stop
                    $removedPackages.Add("user:$($app.Name)")
                    Write-WinMacOSLog -Message "Removed user package: $($app.Name)" -LogName 'debloat.log'
                } catch {
                    Write-WinMacOSLog -Message "Could not remove user package $($app.Name): $_" -Level 'WARN' -LogName 'debloat.log'
                }
            }
        }
    } catch {
        Write-WinMacOSLog -Message "User Appx enumeration failed: $_" -Level 'WARN' -LogName 'debloat.log'
    }

    $cdmPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    if (-not (Test-Path -LiteralPath $cdmPath)) {
        New-Item -Path $cdmPath -Force | Out-Null
    }
    $cdmDisableKeys = @(
        'ContentDeliveryAllowed',
        'OemPreInstalledAppsEnabled',
        'PreInstalledAppsEnabled',
        'PreInstalledAppsEverEnabled',
        'SilentInstalledAppsEnabled',
        'SubscribedContent-338388Enabled',
        'SubscribedContent-338389Enabled',
        'SubscribedContent-338393Enabled',
        'SubscribedContent-353694Enabled',
        'SubscribedContent-353696Enabled',
        'SystemPaneSuggestionsEnabled',
        'RotatingLockScreenOverlayEnabled'
    )
    foreach ($k in $cdmDisableKeys) {
        Set-ItemProperty -LiteralPath $cdmPath -Name $k -Value 0 -Type DWord -Force
    }

    $explorerPolicy = 'HKCU:\Software\Policies\Microsoft\Windows\Explorer'
    if (-not (Test-Path -LiteralPath $explorerPolicy)) {
        New-Item -Path $explorerPolicy -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $explorerPolicy -Name 'DisableSearchBoxSuggestions' -Value 1 -Type DWord -Force

    $explorerAdv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    if (Test-Path -LiteralPath $explorerAdv) {
        Set-ItemProperty -LiteralPath $explorerAdv -Name 'ShowSyncProviderNotifications' -Value 0 -Type DWord -Force
        Set-ItemProperty -LiteralPath $explorerAdv -Name 'Start_IrisRecommendations' -Value 0 -Type DWord -Force
    }
}

$state = Read-BackupState
if ($state -and $removedPackages.Count -gt 0) {
    $existing = @()
    if ($state.PSObject.Properties['removedAppx'] -and $state.removedAppx) {
        $existing = @($state.removedAppx)
    }
    $merged = @($existing + @($removedPackages) | Select-Object -Unique)
    $state | Add-Member -NotePropertyName 'removedAppx' -NotePropertyValue $merged -Force
    Save-BackupState -State $state
}

Write-WinMacOSLog -Message "Light debloat ($Scope) complete. Removed $($removedPackages.Count) packages." -LogName 'debloat.log'
