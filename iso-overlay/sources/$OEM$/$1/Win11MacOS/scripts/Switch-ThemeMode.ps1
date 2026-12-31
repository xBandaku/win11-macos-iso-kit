#Requires -Version 5.1
<#
.SYNOPSIS
    Switches Win11 macOS-Edition between Dark, Light, Auto, or Toggle mode.
#>
[CmdletBinding()]
param(
    [ValidateSet('dark', 'light', 'auto', 'toggle')]
    [string]$Mode = 'toggle'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$assetsDir = Join-Path $kitRoot 'assets'
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class WinMacOSThemeSwitch {
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
}
"@ -ErrorAction SilentlyContinue

$persReg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
$admConfig = Join-Path $env:APPDATA 'AutoDarkMode\config.yaml'

if ($Mode -eq 'toggle') {
    $current = (Get-ItemProperty -LiteralPath $persReg -Name 'AppsUseLightTheme' -ErrorAction SilentlyContinue).AppsUseLightTheme
    $Mode = if ($current -eq 1) { 'dark' } else { 'light' }
}

if ($Mode -eq 'auto') {
    if (Test-Path -LiteralPath $admConfig) {
        $yaml = Get-Content -LiteralPath $admConfig -Raw -Encoding UTF8
        $yaml = [regex]::Replace($yaml, '(?m)^Enabled:\s*(true|false)', 'Enabled: true')
        Write-WinMacOSAtomicText -Path $admConfig -Content $yaml -ErrorAction Stop
    }
    Write-WinMacOSLog -Message 'Theme mode set to Auto (Auto Dark Mode enabled).' -LogName 'theme-switch.log'
    exit 0
}

$isLight = if ($Mode -eq 'light') { 1 } else { 0 }
Set-ItemProperty -LiteralPath $persReg -Name 'AppsUseLightTheme' -Value $isLight -Type DWord -Force
Set-ItemProperty -LiteralPath $persReg -Name 'SystemUsesLightTheme' -Value $isLight -Type DWord -Force

$wpPath = Join-Path $assetsDir ("wallpapers\macos-wave-$Mode.png")
if (Test-Path -LiteralPath $wpPath) {
    Set-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name 'WallPaper' -Value $wpPath -Force
    [WinMacOSThemeSwitch]::SystemParametersInfo(0x0014, 0, $wpPath, 0x03) | Out-Null
}

if (Test-Path -LiteralPath $admConfig) {
    $yaml = Get-Content -LiteralPath $admConfig -Raw -Encoding UTF8
    $yaml = [regex]::Replace($yaml, '(?m)^Enabled:\s*(true|false)', 'Enabled: false')
    Write-WinMacOSAtomicText -Path $admConfig -Content $yaml -ErrorAction Stop
}

$flowSettings = Join-Path $env:APPDATA 'FlowLauncher\Settings\Settings.json'
if (Test-Path -LiteralPath $flowSettings) {
    try {
        $cfg = Get-Content -LiteralPath $flowSettings -Raw -Encoding UTF8 | ConvertFrom-Json
        $cfg.Theme = if ($Mode -eq 'light') { 'Win11Light' } else { 'Win11Dark' }
        Write-WinMacOSAtomicText -Path $flowSettings -Content ($cfg | ConvertTo-Json -Depth 10) -ErrorAction Stop
    } catch {}
}

Write-WinMacOSLog -Message "Theme switched to $Mode." -LogName 'theme-switch.log'
