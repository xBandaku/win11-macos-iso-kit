#Requires -Version 5.1
<#
.SYNOPSIS
    Snapshots existing Windows state, then applies the Win11 macOS-Edition theme, configs, cursors, sounds, icons, lock screen, and clean Explorer/Desktop defaults.
#>
[CmdletBinding()]
param(
    [ValidateSet('dark', 'light')]
    [string]$Theme = 'dark',
    [string[]]$InstalledByKit = @(),
    [switch]$ForceSnapshot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$assetsDir = Join-Path $kitRoot 'assets'
$configsSrc = Join-Path $assetsDir 'configs'
$backupDir = Join-Path $kitRoot 'backup'
$backupCfgDir = Join-Path $backupDir 'configs'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories

$logName = 'apply-theme.log'
Write-WinMacOSLog -Message "=== Apply-MacOSTheme starting (Theme=$Theme) ===" -LogName $logName

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class WinMacOSNative {
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
}
"@ -ErrorAction SilentlyContinue

# Existing installations may apply the theme directly after upgrading.
if ($env:OS -eq 'Windows_NT') {
    try {
        Protect-WinMacOSScriptsDirectory -ErrorAction Stop
    } catch {
        throw "Could not secure the kit scripts directory; stopping theme setup: $_"
    }
}

# --- 1. Snapshot prior state BEFORE changing anything (idempotent) ---
$existingState = Read-BackupState
$previousExtras = $null
$extrasOnlyState = [bool]($existingState -and $existingState.PSObject.Properties['extrasOnly'] -and $existingState.extrasOnly)
if ($existingState -and $existingState.PSObject.Properties['extras']) {
    $previousExtras = $existingState.extras
}
if (-not $existingState -or $ForceSnapshot -or $extrasOnlyState) {
    Write-WinMacOSLog -Message 'Capturing baseline state snapshot before applying theme...' -LogName $logName
    Protect-WinMacOSBackupDirectory
    if (-not (Test-Path -LiteralPath $backupCfgDir)) {
        New-Item -ItemType Directory -Path $backupCfgDir -Force | Out-Null
    }

    Export-RegistryKeyBackup -RegPath 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StuckRects3' -FileName 'stuckrects3.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -FileName 'personalize.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\Control Panel\Desktop' -FileName 'desktop.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\Control Panel\Cursors' -FileName 'cursors.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\AppEvents\Schemes' -FileName 'sound-schemes.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel' -FileName 'desktop-icons.reg' | Out-Null
    Export-RegistryKeyBackup -RegPath 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID' -FileName 'explorer-clsid.reg' | Out-Null

    $advPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $persPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    $deskPath = 'HKCU:\Control Panel\Desktop'
    $curPath = 'HKCU:\Control Panel\Cursors'
    $kbPath = 'HKCU:\Control Panel\Keyboard'
    $hideDeskPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
    $soundPath = 'HKCU:\AppEvents\Schemes'
    $runPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $lockPolicyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'

    $cursorNames = @(
        '', 'Arrow', 'Help', 'AppStarting', 'Wait', 'Crosshair', 'IBeam', 'NWPen',
        'No', 'SizeNS', 'SizeWE', 'SizeNWSE', 'SizeNESW', 'SizeAll', 'UpArrow',
        'Hand', 'Pin', 'Person'
    )
    $cursorSnap = @{}
    foreach ($cn in $cursorNames) {
        $label = if ($cn -eq '') { '(Default)' } else { $cn }
        $cursorSnap[$label] = Get-RegistryValueOrAbsent -Path $curPath -Name $cn
    }

    $configTargets = Get-WinMacOSThemeConfigTargets
    $cmdActiveBeforeSnapshot = $false
    if ($null -ne $previousExtras) {
        $flagsBefore = $previousExtras.PSObject.Properties['flags']
        if ($flagsBefore -and $flagsBefore.Value -and $flagsBefore.Value.PSObject.Properties['CmdEnabled']) {
            $cmdActiveBeforeSnapshot = [bool]$flagsBefore.Value.CmdEnabled
        }
    }

    $configSnap = @{}
    foreach ($k in $configTargets.Keys) {
        $target = $configTargets[$k]

        # Never capture the state created by active Cmd-style shortcuts as a baseline.
        if ($cmdActiveBeforeSnapshot -and ($k -eq 'powerToys' -or
            ($target -and ([string]$target -like "*\Microsoft\PowerToys\Keyboard Manager\*")))) {
            $savedConfig = $null
            if ($existingState.PSObject.Properties['configs'] -and $existingState.configs -and
                $existingState.configs.PSObject.Properties[$k]) {
                $savedConfig = $existingState.configs.$k
            }
            if ($null -ne $savedConfig) {
                $configSnap[$k] = $savedConfig
                Write-WinMacOSLog -Message "Preserved existing $k snapshot because Cmd-style shortcuts are active." -LogName $logName
                continue
            }

            $previousFile = $null
            if ($previousExtras.PSObject.Properties['files']) {
                $previousFile = @($previousExtras.files | Where-Object {
                    $null -ne $_ -and [string]$_.Target -eq [string]$target
                }) | Select-Object -First 1
            }
            if ($null -ne $previousFile) {
                if ($previousFile.Existed) {
                    $bakFile = Join-Path $backupCfgDir "$k.bak"
                    Copy-Item -LiteralPath ([string]$previousFile.Backup) -Destination $bakFile -Force -ErrorAction Stop
                    $configSnap[$k] = [PSCustomObject]@{ Existed = $true; Target = $target; Backup = $bakFile }
                } else {
                    $configSnap[$k] = [PSCustomObject]@{ Existed = $false; Target = $target; Backup = $null }
                }
                Write-WinMacOSLog -Message "Used the original $k snapshot taken before Cmd-style shortcuts were enabled." -LogName $logName
            } else {
                Write-WinMacOSLog -Message "Skipped snapshot of $k because Cmd-style shortcuts are active and no original snapshot is available." -Level 'WARN' -LogName $logName
            }
            continue
        }

        if ($target -and (Test-Path -LiteralPath $target)) {
            $bakFile = Join-Path $backupCfgDir "$k.bak"
            Copy-Item -LiteralPath $target -Destination $bakFile -Force
            $configSnap[$k] = [PSCustomObject]@{ Existed = $true; Target = $target; Backup = $bakFile }
        } else {
            $configSnap[$k] = [PSCustomObject]@{ Existed = $false; Target = $target; Backup = $null }
        }
    }

    $sid = ([System.Security.Principal.WindowsIdentity]::GetCurrent()).User.Value
    $state = [PSCustomObject]@{
        schemaVersion  = 1
        timestamp      = (Get-Date).ToUniversalTime().ToString('o')
        userSid        = $sid
        username       = $env:USERNAME
        installedByKit = @($InstalledByKit)
        removedAppx    = @()
        taskbar        = [PSCustomObject]@{
            TaskbarAl            = Get-RegistryValueOrAbsent -Path $advPath -Name 'TaskbarAl'
            TaskbarDa            = Get-RegistryValueOrAbsent -Path $advPath -Name 'TaskbarDa'
            TaskbarMn            = Get-RegistryValueOrAbsent -Path $advPath -Name 'TaskbarMn'
            ShowTaskViewButton   = Get-RegistryValueOrAbsent -Path $advPath -Name 'ShowTaskViewButton'
            TaskbarSd            = Get-RegistryValueOrAbsent -Path $advPath -Name 'TaskbarSd'
            SearchboxTaskbarMode = Get-RegistryValueOrAbsent -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name 'SearchboxTaskbarMode'
        }
        explorer       = [PSCustomObject]@{
            HideFileExt                   = Get-RegistryValueOrAbsent -Path $advPath -Name 'HideFileExt'
            ShowSyncProviderNotifications = Get-RegistryValueOrAbsent -Path $advPath -Name 'ShowSyncProviderNotifications'
            LaunchTo                      = Get-RegistryValueOrAbsent -Path $advPath -Name 'LaunchTo'
        }
        theme          = [PSCustomObject]@{
            AppsUseLightTheme    = Get-RegistryValueOrAbsent -Path $persPath -Name 'AppsUseLightTheme'
            SystemUsesLightTheme = Get-RegistryValueOrAbsent -Path $persPath -Name 'SystemUsesLightTheme'
            ColorPrevalence      = Get-RegistryValueOrAbsent -Path $persPath -Name 'ColorPrevalence'
        }
        wallpaper      = [PSCustomObject]@{
            WallPaper      = Get-RegistryValueOrAbsent -Path $deskPath -Name 'WallPaper'
            WallpaperStyle = Get-RegistryValueOrAbsent -Path $deskPath -Name 'WallpaperStyle'
            TileWallpaper  = Get-RegistryValueOrAbsent -Path $deskPath -Name 'TileWallpaper'
        }
        cursors        = $cursorSnap
        desktopIcons   = [PSCustomObject]@{
            RecycleBin = Get-RegistryValueOrAbsent -Path $hideDeskPath -Name '{645FF040-5081-101B-9F08-00AA002F954E}'
        }
        shellIcons     = [PSCustomObject]@{
            FolderClosed = Get-RegistryValueOrAbsent -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons' -Name '3'
            FolderOpen   = Get-RegistryValueOrAbsent -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons' -Name '4'
        }
        screenshotKey  = [PSCustomObject]@{
            PrintScreenKeyForSnippingEnabled = Get-RegistryValueOrAbsent -Path $kbPath -Name 'PrintScreenKeyForSnippingEnabled'
        }
        sounds         = [PSCustomObject]@{
            SchemeDefault = Get-RegistryValueOrAbsent -Path $soundPath -Name ''
        }
        lockScreen     = [PSCustomObject]@{
            LockScreenImage  = Get-RegistryValueOrAbsent -Path $lockPolicyPath -Name 'LockScreenImage'
            NoLockScreenCamera = Get-RegistryValueOrAbsent -Path $lockPolicyPath -Name 'NoLockScreenCamera'
        }
        startupAdded   = @('FlowLauncher', 'Flameshot', 'AutoDarkMode', 'AltAppSwitcher', 'QuickLook', 'ModernFlyouts')
        startupBefore  = [PSCustomObject]@{
            FlowLauncher   = Get-RegistryValueOrAbsent -Path $runPath -Name 'FlowLauncher'
            Flameshot      = Get-RegistryValueOrAbsent -Path $runPath -Name 'Flameshot'
            AutoDarkMode   = Get-RegistryValueOrAbsent -Path $runPath -Name 'AutoDarkMode'
            AltAppSwitcher = Get-RegistryValueOrAbsent -Path $runPath -Name 'AltAppSwitcher'
        }
        configs        = $configSnap
    }
    if ($null -ne $previousExtras) {
        $state | Add-Member -MemberType NoteProperty -Name 'extras' -Value $previousExtras -Force
    }
    if ($existingState -and $existingState.PSObject.Properties['openSsh']) {
        $state | Add-Member -MemberType NoteProperty -Name 'openSsh' -Value $existingState.openSsh -Force
        Write-WinMacOSLog -Message 'Preserved existing OpenSSH snapshot.' -LogName $logName
    }
    if ($existingState -and $existingState.PSObject.Properties['openSshAdditionalFirewallRules']) {
        $state | Add-Member -MemberType NoteProperty -Name 'openSshAdditionalFirewallRules' -Value $existingState.openSshAdditionalFirewallRules -Force
    }
    Save-BackupState -State $state
    Write-WinMacOSLog -Message 'Baseline state snapshot written.' -LogName $logName
} else {
    if ($InstalledByKit.Count -gt 0) {
        $merged = @(@($existingState.installedByKit) + @($InstalledByKit) | Select-Object -Unique)
        $existingState.installedByKit = $merged
        Save-BackupState -State $existingState
    }
    Write-WinMacOSLog -Message 'Existing baseline snapshot preserved.' -LogName $logName
}

# --- 2. Stop UX apps before staging configs ---
$appsToStop = @('seelen-ui', 'Flow.Launcher', 'PowerToys', 'PowerToys.FancyZones', 'AutoDarkModeApp', 'AutoDarkModeSvc', 'flameshot', 'AltAppSwitcher')
foreach ($procName in $appsToStop) {
    Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# --- 3. Stage Frontend configs ---
function Copy-StagedConfig {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path -LiteralPath $Source)) {
        Write-WinMacOSLog -Message "Config source not found (skipping): $Source" -Level 'WARN' -LogName $logName
        return
    }
    $destDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    $tmp = Join-Path $destDir ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Copy-Item -LiteralPath $Source -Destination $tmp -Force -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $Destination -Force -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
    Write-WinMacOSLog -Message "Staged config: $Destination" -LogName $logName
}

Copy-StagedConfig -Source (Join-Path $configsSrc 'seelen\settings.json') -Destination (Join-Path $env:APPDATA 'com.seelen.seelen-ui\settings.json')
Copy-StagedConfig -Source (Join-Path $configsSrc 'launcher\Settings.json') -Destination (Join-Path $env:APPDATA 'FlowLauncher\Settings\Settings.json')
Copy-StagedConfig -Source (Join-Path $configsSrc 'launcher\explorer-plugin-Settings.json') -Destination (Join-Path $env:APPDATA 'FlowLauncher\Settings\Plugins\Flow.Launcher.Plugin.Explorer\Settings.json')
Copy-StagedConfig -Source (Join-Path $configsSrc 'powertoys\settings.json') -Destination (Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\settings.json')
Import-Module (Join-Path $scriptsDir 'lib\Extras.psm1') -Force
try { Initialize-XDesktopExtras } catch {
    Write-WinMacOSLog -Message "Could not preserve Keyboard Manager preference: $_" -Level 'WARN' -LogName $logName
}
Copy-StagedConfig -Source (Join-Path $configsSrc 'powertoys\fancyzones\settings.json') -Destination (Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\FancyZones\settings.json')
Copy-StagedConfig -Source (Join-Path $configsSrc 'powertoys\fancyzones\custom-layouts.json') -Destination (Join-Path $env:LOCALAPPDATA 'Microsoft\PowerToys\FancyZones\custom-layouts.json')
Copy-StagedConfig -Source (Join-Path $configsSrc 'autodarkmode\config.yaml') -Destination (Join-Path $env:APPDATA 'AutoDarkMode\config.yaml')

# Flameshot config (resolve Desktop savePath dynamically)
$flameshotSrc = Join-Path $configsSrc 'flameshot\flameshot.ini'
$flameshotDst = Join-Path $env:APPDATA 'flameshot\flameshot.ini'
if (Test-Path -LiteralPath $flameshotSrc) {
    $desktopDir = ([Environment]::GetFolderPath('Desktop')) -replace '\\', '/'
    $iniContent = (Get-Content -LiteralPath $flameshotSrc -Raw -Encoding UTF8) -replace '<USER_DESKTOP>', $desktopDir
    $fsDir = Split-Path -Parent $flameshotDst
    if (-not (Test-Path -LiteralPath $fsDir)) { New-Item -ItemType Directory -Path $fsDir -Force | Out-Null }
    Write-WinMacOSAtomicText -Path $flameshotDst -Content ((@($iniContent) -join [Environment]::NewLine) + [Environment]::NewLine)
    Write-WinMacOSLog -Message "Staged Flameshot config: $flameshotDst" -LogName $logName
}

$wtSrc = Join-Path $configsSrc 'terminal\settings.json'
if (Test-Path -LiteralPath $wtSrc) {
    Copy-StagedConfig -Source $wtSrc -Destination (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json')
}
$filesSrc = Join-Path $configsSrc 'files\settings.json'
if (Test-Path -LiteralPath $filesSrc) {
    Copy-StagedConfig -Source $filesSrc -Destination (Join-Path $env:LOCALAPPDATA 'Packages\Files_1y0xx7n9077q4\LocalState\settings\user_settings.json')
}
# Oh My Posh theme stays at the kit path referenced by the shipped profile.
$ompSrc = Join-Path $configsSrc 'terminal\oh-my-posh-macos.omp.json'
if (-not (Test-Path -LiteralPath $ompSrc)) {
    Write-WinMacOSLog -Message "Oh My Posh theme missing: $ompSrc" -Level 'WARN' -LogName $logName
}
Copy-StagedConfig -Source (Join-Path $configsSrc 'terminal\Microsoft.PowerShell_profile.ps1') -Destination $PROFILE

$modernFlyoutsSrc = Join-Path $configsSrc 'modernflyouts\config.json'
if (Test-Path -LiteralPath $modernFlyoutsSrc) {
    Copy-StagedConfig -Source $modernFlyoutsSrc -Destination (Join-Path $env:LOCALAPPDATA 'ModernFlyouts\config.json')
    $mfPackages = Join-Path $env:LOCALAPPDATA 'Packages'
    if (Test-Path -LiteralPath $mfPackages) {
        Get-ChildItem -LiteralPath $mfPackages -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like '*ModernFlyouts*' } |
            ForEach-Object {
                Copy-StagedConfig -Source $modernFlyoutsSrc -Destination (Join-Path $_.FullName 'LocalState\config.json')
            }
    }
}

$altAppExe = Join-Path $kitRoot 'tools\AltAppSwitcher\AltAppSwitcher.exe'
if (Test-Path -LiteralPath $altAppExe) {
    Set-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'AltAppSwitcher' -Value "`"$altAppExe`"" -Type String -Force
}

# --- 4. Per-user macOS cursors (SHA-256 verified) ---
$cursorAssetDir = Join-Path $assetsDir 'cursors'
$cursorInstallDir = Join-Path $env:LOCALAPPDATA 'Win11MacOS\Cursors'
$cursorZipName = if ($Theme -eq 'dark') { 'macOS-Windows.zip' } else { 'macOS-White-Windows.zip' }
$cursorExpectedHashes = @{
    'macOS-Windows.zip'       = '64a2c74780908954a2ec497f67919709280ebb8ebdf3e3b9336bac071589c9de'
    'macOS-White-Windows.zip' = '241585cf0f2476fc89b1fc6f6a773e06749ae35cff55f6a0daed5722a3b1c794'
}
$cursorUrls = @{
    'macOS-Windows.zip'       = 'https://github.com/ful1e5/apple_cursor/releases/download/v2.0.1/macOS-Windows.zip'
    'macOS-White-Windows.zip' = 'https://github.com/ful1e5/apple_cursor/releases/download/v2.0.1/macOS-White-Windows.zip'
}
$pinsFile = Join-Path $scriptsDir 'download-pins.json'
if (Test-Path -LiteralPath $pinsFile) {
    $dlPins = Get-WinMacOSDownloadPins -ManifestPath $pinsFile
    if ($dlPins.ContainsKey('apple-cursor-dark')) {
        $cursorUrls['macOS-Windows.zip'] = [string]$dlPins['apple-cursor-dark'].url
        $cursorExpectedHashes['macOS-Windows.zip'] = [string]$dlPins['apple-cursor-dark'].sha256
    }
    if ($dlPins.ContainsKey('apple-cursor-light')) {
        $cursorUrls['macOS-White-Windows.zip'] = [string]$dlPins['apple-cursor-light'].url
        $cursorExpectedHashes['macOS-White-Windows.zip'] = [string]$dlPins['apple-cursor-light'].sha256
    }
}
$cursorZip = Join-Path $cursorAssetDir $cursorZipName
Set-WinMacOSCursorVerification -Clear -ErrorAction Stop
$cursorHashCheck = 'not performed'
$cursorResult = 'NOT VERIFIED (cursor archive unavailable)'
if (-not (Test-Path -LiteralPath $cursorZip)) {
    try {
        Invoke-SafeHttpsDownload -Url $cursorUrls[$cursorZipName] -Destination $cursorZip -ExpectedSha256 $cursorExpectedHashes[$cursorZipName]
        Clear-WinMacOSCurrentTrustRecord
    } catch {
        $cursorResult = "FAIL (cursor download failed: $($_.Exception.Message))"
        if ((Get-Command -Name Test-WinMacOSVerificationFailure -ErrorAction SilentlyContinue) -and (Test-WinMacOSVerificationFailure -ErrorRecord $_)) {
            $cursorHashCheck = 'FAIL'
            Write-WinMacOSLog -Message "Critical cursor verification failure: $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
        } else {
            Write-WinMacOSLog -Message "Cursor download skipped/failed: $_" -Level 'WARN' -LogName $logName
        }
    } finally {
        Clear-WinMacOSStagingDirectory
    }
}
$cursorVerified = $false
if (Test-Path -LiteralPath $cursorZip) {
    try {
        $cursorVerified = [bool](Test-FileSha256 -Path $cursorZip -ExpectedSha256 $cursorExpectedHashes[$cursorZipName])
        if ($cursorVerified) {
            $cursorHashCheck = 'PASS'
            $cursorResult = 'PASS (SHA-256 verified; explicit hash-only policy)'
        } else {
            $cursorHashCheck = 'FAIL'
            $cursorResult = 'FAIL (cursor SHA-256 mismatch)'
        }
    } catch {
        $cursorHashCheck = 'FAIL'
        $cursorResult = "FAIL (cursor SHA-256 check failed: $($_.Exception.Message))"
    }
}
Set-WinMacOSCursorVerification -Url ([string]$cursorUrls[$cursorZipName]) -Sha256 ([string]$cursorExpectedHashes[$cursorZipName]) -HashCheck $cursorHashCheck -Result $cursorResult -ErrorAction Stop
if ($cursorVerified) {
    if (-not (Test-Path -LiteralPath $cursorInstallDir)) {
        New-Item -ItemType Directory -Path $cursorInstallDir -Force | Out-Null
    }
    Expand-Archive -LiteralPath $cursorZip -DestinationPath $cursorInstallDir -Force
    $regularDir = Get-ChildItem -Path $cursorInstallDir -Directory -Recurse | Where-Object { $_.Name -match 'Regular' } | Select-Object -First 1
    if ($regularDir) {
        $curReg = 'HKCU:\Control Panel\Cursors'
        Set-ItemProperty -LiteralPath $curReg -Name '(Default)' -Value 'Win11MacOS' -Force
        $curMap = @{
            Arrow       = 'pointer.cur'
            Help        = 'help.cur'
            AppStarting = 'work.ani'
            Wait        = 'busy.ani'
            Crosshair   = 'cross.cur'
            IBeam       = 'text.cur'
            NWPen       = 'handwriting.cur'
            No          = 'unavailable.cur'
            SizeNS      = 'vert.cur'
            SizeWE      = 'horz.cur'
            SizeNWSE    = 'dgn1.cur'
            SizeNESW    = 'dgn2.cur'
            SizeAll     = 'move.cur'
            UpArrow     = 'alternate.cur'
            Hand        = 'link.cur'
            Pin         = 'pin.cur'
            Person      = 'person.cur'
        }
        foreach ($role in $curMap.Keys) {
            $curFile = Join-Path $regularDir.FullName $curMap[$role]
            if (Test-Path -LiteralPath $curFile) {
                Set-ItemProperty -LiteralPath $curReg -Name $role -Value $curFile -Type ExpandString -Force
            }
        }
        [WinMacOSNative]::SystemParametersInfo(0x0057, 0, $null, 0x03) | Out-Null
        Write-WinMacOSLog -Message "Applied verified per-user macOS cursors from $cursorZipName." -LogName $logName
    }
}

# --- 5. Custom Win11MacOS Sound Scheme ---
$soundsDir = Join-Path $assetsDir 'sounds'
if (Test-Path -LiteralPath $soundsDir) {
    $schemeNameKey = 'HKCU:\AppEvents\Schemes\Names\Win11MacOS'
    if (-not (Test-Path -LiteralPath $schemeNameKey)) {
        New-Item -Path $schemeNameKey -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $schemeNameKey -Name '(Default)' -Value 'Win11 macOS' -Force

    $soundEvents = @{
        SystemNotification = 'chime.wav'
        SystemAsterisk     = 'chime.wav'
        SystemExclamation  = 'alert.wav'
        EmptyRecycleBin    = 'trash-empty.wav'
        SystemDefault      = 'chime.wav'
    }
    foreach ($evt in $soundEvents.Keys) {
        $wavPath = Join-Path $soundsDir $soundEvents[$evt]
        if (Test-Path -LiteralPath $wavPath) {
            foreach ($sub in @('Win11MacOS', '.Current')) {
                $evtKey = "HKCU:\AppEvents\Schemes\Apps\.Default\$evt\$sub"
                if (-not (Test-Path -LiteralPath $evtKey)) {
                    New-Item -Path $evtKey -Force | Out-Null
                }
                Set-ItemProperty -LiteralPath $evtKey -Name '(Default)' -Value $wavPath -Force
            }
        }
    }
    Set-ItemProperty -LiteralPath 'HKCU:\AppEvents\Schemes' -Name '(Default)' -Value 'Win11MacOS' -Force
    Write-WinMacOSLog -Message 'Registered Win11MacOS sound scheme.' -LogName $logName
}

# --- 6. Update-safe per-user .ico overrides (no system DLL patching) ---
$iconsDir = Join-Path $assetsDir 'icons'
if (Test-Path -LiteralPath $iconsDir) {
    # Known-folder CLSIDs. terminal.ico is referenced by the staged Windows Terminal profile.
    $iconOverrides = @{
        '{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}' = 'desktop.ico'
        '{FDD39AD0-238F-46AF-ADB4-6C85480369C7}' = 'documents.ico'
        '{374DE290-123F-4565-9164-39C4925E467B}' = 'downloads.ico'
        '{4BD8D571-6D19-48D3-BE97-422220080E43}' = 'music.ico'
        '{33E28130-4E1E-4676-835A-98395C3BC3BB}' = 'pictures.ico'
        '{18989B1D-99B5-455B-841C-AB7C74E4DDFC}' = 'videos.ico'
    }
    foreach ($clsid in $iconOverrides.Keys) {
        $icoFile = Join-Path $iconsDir $iconOverrides[$clsid]
        if (Test-Path -LiteralPath $icoFile) {
            $iconReg = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\CLSID\$clsid\DefaultIcon"
            if (-not (Test-Path -LiteralPath $iconReg)) {
                New-Item -Path $iconReg -Force | Out-Null
            }
            Set-ItemProperty -LiteralPath $iconReg -Name '(Default)' -Value $icoFile -Force
        }
    }
    $shellIconsReg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Icons'
    if (-not (Test-Path -LiteralPath $shellIconsReg)) {
        New-Item -Path $shellIconsReg -Force | Out-Null
    }
    $folderIco = Join-Path $iconsDir 'folder.ico'
    $folderOpenIco = Join-Path $iconsDir 'folder-open.ico'
    if (Test-Path -LiteralPath $folderIco) {
        Set-ItemProperty -LiteralPath $shellIconsReg -Name '3' -Value $folderIco -Type String -Force
    }
    if (Test-Path -LiteralPath $folderOpenIco) {
        Set-ItemProperty -LiteralPath $shellIconsReg -Name '4' -Value $folderOpenIco -Type String -Force
    }
    Write-WinMacOSLog -Message 'Applied per-user shell/folder .ico overrides.' -LogName $logName
}

# --- 7. Theme mode, wallpaper, lock screen, Print Screen key, clean Explorer & Desktop ---
$isLight = if ($Theme -eq 'light') { 1 } else { 0 }
$persReg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
Set-ItemProperty -LiteralPath $persReg -Name 'AppsUseLightTheme' -Value $isLight -Type DWord -Force
Set-ItemProperty -LiteralPath $persReg -Name 'SystemUsesLightTheme' -Value $isLight -Type DWord -Force

$wpFile = Join-Path $assetsDir ("wallpapers\macos-wave-$Theme.png")
if (Test-Path -LiteralPath $wpFile) {
    Set-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name 'WallPaper' -Value $wpFile -Force
    Set-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name 'WallpaperStyle' -Value '10' -Force
    Set-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name 'TileWallpaper' -Value '0' -Force
    [WinMacOSNative]::SystemParametersInfo(0x0014, 0, $wpFile, 0x03) | Out-Null

    $lockReg = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'
    if (-not (Test-Path -LiteralPath $lockReg)) {
        New-Item -Path $lockReg -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $lockReg -Name 'LockScreenImage' -Value $wpFile -Type String -Force
}

Set-ItemProperty -LiteralPath 'HKCU:\Control Panel\Keyboard' -Name 'PrintScreenKeyForSnippingEnabled' -Value 0 -Type DWord -Force

$expAdv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
Set-ItemProperty -LiteralPath $expAdv -Name 'HideFileExt' -Value 0 -Type DWord -Force
Set-ItemProperty -LiteralPath $expAdv -Name 'ShowSyncProviderNotifications' -Value 0 -Type DWord -Force

$hideDeskReg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
if (-not (Test-Path -LiteralPath $hideDeskReg)) {
    New-Item -Path $hideDeskReg -Force | Out-Null
}
Set-ItemProperty -LiteralPath $hideDeskReg -Name '{645FF040-5081-101B-9F08-00AA002F954E}' -Value 1 -Type DWord -Force

# --- Additional desktop features (each change is snapshotted before it happens) ---
try {
    Invoke-XDesktopExtras
} catch {
    Write-WinMacOSLog -Message "Additional desktop features failed; continuing setup: $_" -Level 'WARN' -LogName $logName
}

# --- 8. Restart Explorer and launch UX apps ---
try {
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-Process explorer.exe
} catch {}

$launchCandidates = @(
    (Join-Path $env:LOCALAPPDATA 'Programs\Seelen UI\seelen-ui.exe'),
    (Join-Path $env:LOCALAPPDATA 'FlowLauncher\Flow.Launcher.exe'),
    (Join-Path $env:ProgramFiles 'PowerToys\PowerToys.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\AutoDarkMode\AutoDarkModeApp.exe'),
    (Join-Path $env:ProgramFiles 'Flameshot\bin\flameshot.exe'),
    $altAppExe
)
foreach ($exe in $launchCandidates) {
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        Start-Process -FilePath $exe -ErrorAction SilentlyContinue
    }
}

Write-WinMacOSLog -Message "=== Apply-MacOSTheme completed (Theme=$Theme) ===" -LogName $logName
