#Requires -Version 5.1
<#
.SYNOPSIS
    Win11 macOS-Edition first logon setup script (elevated interactive user).
#>
[CmdletBinding()]
param(
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$stateDir = Join-Path $kitRoot 'state'
$doneMarker = Join-Path $stateDir 'first-logon.done'
$stagedFlag = Join-Path $stateDir 'staged.flag'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories
try {
    Protect-WinMacOSScriptsDirectory -ErrorAction Stop
} catch {
    Write-WinMacOSLog -Message "Could not secure the kit scripts directory; stopping setup: $_" -Level 'ERROR' -LogName 'first-logon.log'
    throw
}
try {
    Protect-WinMacOSKitAcl -LogName 'first-logon.log'
} catch {
    Write-WinMacOSLog -Message "Could not lock the kit directories; stopping setup: $_" -Level 'ERROR' -LogName 'first-logon.log'
    throw
}

if ((Test-Path -LiteralPath $doneMarker) -and -not $Force) {
    Write-WinMacOSLog -Message 'FirstLogon-Setup already completed (use -Force to re-run).' -LogName 'first-logon.log'
    exit 0
}

$transcriptPath = Join-Path $kitRoot 'logs\first-logon-transcript.log'
try { Start-Transcript -Path $transcriptPath -Append | Out-Null } catch {}

try {
    Write-WinMacOSLog -Message '=== Win11 macOS-Edition FirstLogon-Setup starting ===' -LogName 'first-logon.log'
    $kitConfig = Get-KitConfig

    # 1. OEM-key resilient staging fallback (SetupComplete.cmd may be skipped on OEM keys)
    if (-not (Test-Path -LiteralPath $stagedFlag)) {
        Write-WinMacOSLog -Message 'staged.flag absent; running machine-level safe debloat fallback.' -LogName 'first-logon.log'
        & (Join-Path $scriptsDir 'Invoke-LightDebloat.ps1') -Scope Machine
        Set-Content -LiteralPath $stagedFlag -Value "staged-by-firstlogon=$((Get-Date).ToUniversalTime().ToString('o'))" -Encoding UTF8
    }

    # 2. Wait for winget (up to 30 retries x 10s)
    $wingetReady = $false
    for ($i = 1; $i -le 30; $i++) {
        Update-SessionPath | Out-Null
        try {
            $ver = & winget --version 2>&1
            if ($LASTEXITCODE -eq 0 -and $ver) {
                Write-WinMacOSLog -Message "winget ready: $ver" -LogName 'first-logon.log'
                $wingetReady = $true
                break
            }
        } catch {}

        if ($i -eq 1 -or $i -eq 10) {
            try {
                Write-WinMacOSLog -Message 'Attempting App Installer registration...' -LogName 'first-logon.log'
                Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction SilentlyContinue
            } catch {}
        }
        Write-WinMacOSLog -Message "Waiting for winget ($i/30)..." -LogName 'first-logon.log'
        Start-Sleep -Seconds 10
    }

    $installedByKit = New-Object System.Collections.Generic.List[string]
    $trustEntries = New-Object System.Collections.Generic.List[object]
    $downloadPins = Get-WinMacOSDownloadPins -ManifestPath (Join-Path $scriptsDir 'download-pins.json')

    if ($wingetReady) {
        # Agent-ready runtimes first
        $runtimePackages = @(Get-WinMacOSPinnedPackages -Group Runtime)
        foreach ($pkg in $runtimePackages) {
            $res = Install-PinnedWingetPackage -PackageId $pkg -LogName 'first-logon.log'
            if ($res.InstalledNow) { $installedByKit.Add($pkg) }
            $wInfo = Get-WingetPackageTrustInfo -PackageId $pkg
            $trustEntries.Add([PSCustomObject]@{
                Name    = $pkg
                Source  = "winget:$pkg"
                Version = $wInfo.Version
                Sha256  = $wInfo.Hash
                Policy  = 'winget-pinned-id'
                Signer  = $wInfo.Signer
                Result  = if ($res.Success) { if ($res.InstalledNow) { 'PASS (installed)' } else { 'PASS (already installed)' } } else { 'FAIL' }
            })
            if ($res.PSObject.Properties['PythonMismatch'] -and $res.PythonMismatch) {
                $trustEntries[$trustEntries.Count - 1].Result = 'WARN (' + [string]$res.PythonDetails + ')'
            }
        }

        # Refresh PATH in the same PowerShell session right after runtimes
        Update-SessionPath | Out-Null
        Write-WinMacOSLog -Message 'Refreshed session PATH after runtime installs.' -LogName 'first-logon.log'

        # Core macOS UX + final additions (all official pinned winget IDs)
        $uxPackages = @(Get-WinMacOSPinnedPackages -Group Desktop)
        foreach ($pkg in $uxPackages) {
            $res = Install-PinnedWingetPackage -PackageId $pkg -LogName 'first-logon.log'
            if ($res.InstalledNow) { $installedByKit.Add($pkg) }
            if (-not $res.Success -and $pkg -eq 'FilesCommunity.Files') {
                Write-WinMacOSLog -Message 'Files winget install failed; attempting pinned Files fallback package.' -Level 'WARN' -LogName 'first-logon.log'
                $filesPin = $downloadPins['files-community-fallback']
                $stagingDir = Initialize-WinMacOSStagingDirectory
                $dlPath = Join-Path $stagingDir ('files-' + [guid]::NewGuid().ToString('N') + '.msixbundle')
                $filesResult = 'FAIL'
                $filesHashCheck = 'FAIL'
                $filesSigner = 'Unverified'
                try {
                    if (-not $filesPin) { throw 'Missing files-community-fallback entry in download-pins.json' }
                    Invoke-SafeHttpsDownload -Url ([string]$filesPin.url) -Destination $dlPath -ExpectedSha256 ([string]$filesPin.sha256)
                    $filesHashCheck = 'PASS'
                    $sigCheck = Test-WinMacOSAuthenticodeSignature -Path $dlPath -SignaturePolicy ([string]$filesPin.signaturePolicy) -ExpectedSigner ([string]$filesPin.expectedSigner) -Pin $filesPin -FailClosed
                    $filesSigner = "$($sigCheck.Status): $($sigCheck.Signer)"
                    Add-AppxPackage -Path $dlPath -ErrorAction Stop
                    $installedByKit.Add('FilesCommunity.Files')
                    $filesResult = 'PASS (pinned fallback)'
                    Write-WinMacOSLog -Message "Installed verified Files $($filesPin.version) directly from locked staging ($stagingDir)." -LogName 'first-logon.log'
                } catch {
                    $filesResult = "FAIL ($($_.Exception.Message))"
                    Write-WinMacOSLog -Message "Files pinned fallback failed (fail-closed): $_" -Level 'WARN' -LogName 'first-logon.log'
                } finally {
                    Clear-WinMacOSStagingDirectory
                }
                $trustEntries.Add([PSCustomObject]@{
                    Name      = if ($filesPin) { [string]$filesPin.name } else { 'Files (fallback)' }
                    Source    = if ($filesPin) { [string]$filesPin.url } else { 'unresolved' }
                    Staging   = $stagingDir
                    Version   = if ($filesPin) { [string]$filesPin.version } else { 'unknown' }
                    Sha256    = if ($filesPin) { [string]$filesPin.sha256 } else { 'none' }
                    HashCheck = $filesHashCheck
                    Policy    = if ($filesPin) { [string]$filesPin.signaturePolicy } else { 'require-valid' }
                    Signer    = $filesSigner
                    Result    = $filesResult
                })
            } else {
                $wInfo = Get-WingetPackageTrustInfo -PackageId $pkg
                $trustEntries.Add([PSCustomObject]@{
                    Name    = $pkg
                    Source  = "winget:$pkg"
                    Version = $wInfo.Version
                    Sha256  = $wInfo.Hash
                    Policy  = 'winget-pinned-id'
                    Signer  = $wInfo.Signer
                    Result  = if ($res.Success) { if ($res.InstalledNow) { 'PASS (installed)' } else { 'PASS (already installed)' } } else { 'FAIL' }
                })
            }
        }

        Update-SessionPath | Out-Null

        # Oh My Posh JetBrainsMono Nerd Font (clean fallback if offline)
        try {
            $ompCmd = Get-Command oh-my-posh -ErrorAction SilentlyContinue
            if ($ompCmd) {
                Write-WinMacOSLog -Message 'Installing JetBrainsMono Nerd Font via oh-my-posh...' -LogName 'first-logon.log'
                & oh-my-posh font install JetBrainsMono 2>&1 | Out-Null
            }
        } catch {
            Write-WinMacOSLog -Message "oh-my-posh font install skipped/failed (fallback to Cascadia Mono): $_" -Level 'WARN' -LogName 'first-logon.log'
        }
    } else {
        Write-WinMacOSLog -Message 'winget unavailable after retries; continuing with local assets.' -Level 'WARN' -LogName 'first-logon.log'
    }

    # 3. Install open-source AltAppSwitcher from pinned release (SHA-256 + Authenticode policy verified)
    $altAppDir = Join-Path $kitRoot 'tools\AltAppSwitcher'
    $altAppExe = Join-Path $altAppDir 'AltAppSwitcher.exe'
    $aasPin = $downloadPins['alt-app-switcher']
    $aasStagingDir = Get-WinMacOSStagingDirectory
    $aasResult = 'SKIPPED (already installed)'
    $aasHashCheck = 'SKIPPED'
    $aasSigner = 'Previously installed'
    if (-not (Test-Path -LiteralPath $altAppExe)) {
        $aasStagingDir = Initialize-WinMacOSStagingDirectory
        $aasZip = Join-Path $aasStagingDir ('aas-' + [guid]::NewGuid().ToString('N') + '.zip')
        $aasStageExtract = Join-Path $aasStagingDir ('aas-extract-' + [guid]::NewGuid().ToString('N'))
        $aasHashCheck = 'FAIL'
        try {
            if (-not $aasPin) { throw 'Missing alt-app-switcher entry in download-pins.json' }
            Write-WinMacOSLog -Message "Downloading pinned AltAppSwitcher $($aasPin.version) into locked staging ($aasStagingDir)..." -LogName 'first-logon.log'
            Invoke-SafeHttpsDownload -Url ([string]$aasPin.url) -Destination $aasZip -ExpectedSha256 ([string]$aasPin.sha256)
            $aasHashCheck = 'PASS'
            Expand-Archive -LiteralPath $aasZip -DestinationPath $aasStageExtract -Force
            $stagedExe = Join-Path $aasStageExtract 'AltAppSwitcher.exe'
            $sigCheck = Test-WinMacOSAuthenticodeSignature -Path $stagedExe -SignaturePolicy ([string]$aasPin.signaturePolicy) -ExpectedSigner ([string]$aasPin.expectedSigner) -Pin $aasPin -FailClosed
            $aasSigner = "$($sigCheck.Status): $($sigCheck.Signer)"
            if (-not (Test-Path -LiteralPath $altAppDir)) {
                New-Item -ItemType Directory -Path $altAppDir -Force | Out-Null
            }
            Copy-Item -Path (Join-Path $aasStageExtract '*') -Destination $altAppDir -Recurse -Force
            $aasResult = 'PASS (SHA-256 verified; explicit hash-only policy)'
            Write-WinMacOSLog -Message "Installed verified AltAppSwitcher $($aasPin.version) from locked staging into $altAppDir ($aasSigner)" -LogName 'first-logon.log'
        } catch {
            $aasResult = "FAIL ($($_.Exception.Message))"
            Write-WinMacOSLog -Message "AltAppSwitcher pinned install failed (fail-closed): $_" -Level 'WARN' -LogName 'first-logon.log'
        } finally {
            Clear-WinMacOSStagingDirectory
        }
    }
    if (Test-Path -LiteralPath (Join-Path $kitRoot 'tools')) {
        Protect-WinMacOSToolsDirectory -ErrorAction Stop
    }
    if ($aasPin) {
        $trustEntries.Add([PSCustomObject]@{
            Name      = [string]$aasPin.name
            Source    = [string]$aasPin.url
            Staging   = $aasStagingDir
            Version   = [string]$aasPin.version
            Sha256    = [string]$aasPin.sha256
            HashCheck = $aasHashCheck
            Policy    = [string]$aasPin.signaturePolicy
            Signer    = $aasSigner
            Result    = $aasResult
        })
    }

    # 4. Enable Everything background service and startup
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $everythingExe = @(
        (Join-Path $env:ProgramFiles 'Everything\Everything.exe'),
        (if ($pf86) { Join-Path $pf86 'Everything\Everything.exe' } else { $null })
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

    if ($everythingExe) {
        Write-WinMacOSLog -Message "Configuring Everything service: $everythingExe" -LogName 'first-logon.log'
        Start-Process -FilePath $everythingExe -ArgumentList '-install-service' -Wait -NoNewWindow -ErrorAction SilentlyContinue
        Start-Process -FilePath $everythingExe -ArgumentList '-startup' -NoNewWindow -ErrorAction SilentlyContinue
    } else {
        Write-WinMacOSLog -Message 'Everything.exe not found yet; skipping service setup.' -Level 'WARN' -LogName 'first-logon.log'
    }

    # 5. User-scope light debloat
    & (Join-Path $scriptsDir 'Invoke-LightDebloat.ps1') -Scope User

    # 6. Apply macOS theme (snapshots state first, records installedByKit)
    $themeMode = if ($kitConfig.theme) { [string]$kitConfig.theme } else { 'dark' }
    Set-WinMacOSCursorVerification -Clear -ErrorAction Stop
    & (Join-Path $scriptsDir 'Apply-MacOSTheme.ps1') -Theme $themeMode -InstalledByKit @($installedByKit)

    # 7. Agent OS Control + OpenSSH (opt-in via kit.json, default enabled)
    $agentEnabled = $true
    if ($null -ne $kitConfig.agentControl -and $null -ne $kitConfig.agentControl.enabled) {
        $agentEnabled = [bool]$kitConfig.agentControl.enabled
    }
    $agentInstallFailed = $false
    if ($agentEnabled) {
        & (Join-Path $scriptsDir 'Enable-OpenSSH.ps1')
        try {
            & (Join-Path $scriptsDir 'Install-AgentControl.ps1')
        } catch {
            $agentInstallFailed = $true
            Write-WinMacOSLog -Message "Install-AgentControl failed: $_" -Level 'ERROR' -LogName 'first-logon.log'
        }
    }

    # Detect dangling links and inaccessible markers as well as regular marker files.
    $agentFailureMarker = Join-Path (Join-Path $kitRoot 'agent-control') 'install-failed'
    $agentMarkerExists = $false
    try {
        if ((Get-Item -LiteralPath (Join-Path $kitRoot 'agent-control') -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $agentMarkerExists = $true
        }
    } catch {
        if (Test-Path -LiteralPath (Join-Path $kitRoot 'agent-control')) { $agentMarkerExists = $true }
    }
    try {
        [void][System.IO.File]::GetAttributes($agentFailureMarker)
        $agentMarkerExists = $true
    } catch {
        $markerError = $_.Exception
        while ($null -ne $markerError.InnerException) { $markerError = $markerError.InnerException }
        if (-not ($markerError -is [System.IO.FileNotFoundException] -or $markerError -is [System.IO.DirectoryNotFoundException])) {
            $agentMarkerExists = $true
        }
    }

    # Prefer the agent virtual environment for hot corners when it now exists.
    # This preserves a user's decision to disable hot corners.
    if ($agentInstallFailed -or $agentMarkerExists) {
        Write-WinMacOSLog -Message "Hot corners initialization skipped: Agent Control installation failed or the install-failed marker exists ($agentFailureMarker). Rerun Install-AgentControl.ps1 as administrator." -Level 'WARN' -LogName 'first-logon.log'
    } else {
        try {
            $hotToggle = Join-Path $scriptsDir 'Toggle-HotCorners.ps1'
            if (Test-Path -LiteralPath $hotToggle) {
                & $hotToggle -Initialize
            }
        } catch {
            Write-WinMacOSLog -Message "Hot corners initialization skipped: $_" -Level 'WARN' -LogName 'first-logon.log'
        }
    }

    # Secure scripts again immediately before creating the elevated uninstall shortcut.
    Protect-WinMacOSScriptsDirectory -ErrorAction Stop

    # 8. Desktop & Start Menu shortcuts
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    New-DesktopShortcut -Name 'Switch Theme Mode' -TargetPath $psExe `
        -Arguments "-NoProfile -ExecutionPolicy Bypass -File `"$scriptsDir\Switch-ThemeMode.ps1`" -Mode toggle" `
        -Description 'Toggle Win11 macOS light/dark theme' -StartMenuAlso
    New-DesktopShortcut -Name 'Toggle Agent Control' -TargetPath $psExe `
        -Arguments "-NoProfile -ExecutionPolicy Bypass -NoExit -File `"$scriptsDir\Toggle-AgentControl.ps1`"" `
        -Description 'Check status or toggle AI Agent OS Control' -StartMenuAlso
    New-DesktopShortcut -Name 'Uninstall macOS Theme' -TargetPath $psExe `
        -Arguments "-NoProfile -ExecutionPolicy Bypass -File `"$scriptsDir\Uninstall-MacOSTheme.ps1`"" `
        -Description 'Revert Windows 11 to stock appearance' -StartMenuAlso -RunAsAdministrator
    New-DesktopShortcut -Name 'Start Agent Browser Debug' -TargetPath $psExe `
        -Arguments "-NoProfile -ExecutionPolicy Bypass -File `"$scriptsDir\Start-BrowserDebug.ps1`"" `
        -Description 'Launch isolated agent browser on 127.0.0.1:9222' -StartMenuAlso
    New-DesktopShortcut -Name 'Reset Agent Browser Profile' -TargetPath $psExe `
        -Arguments "-NoProfile -ExecutionPolicy Bypass -File `"$scriptsDir\Reset-AgentBrowserProfile.ps1`"" `
        -Description 'Wipe and recreate isolated agent browser profile' -StartMenuAlso

    # Record the Authenticode result for the machine-wide Python selected from HKLM.
    try {
        $pythonTrust = Get-WinMacOSMachinePython -LogName 'first-logon.log'
        $pythonDir = Split-Path -Parent ([string]$pythonTrust.Executable)
        foreach ($pythonFile in @([string]$pythonTrust.Executable, (Join-Path $pythonDir 'pythonw.exe'))) {
            $pythonSig = Test-WinMacOSAuthenticodeSignature -Path $pythonFile -SignaturePolicy 'require-valid' -ExpectedSigner 'CN=Python Software Foundation, O=Python Software Foundation, L=Beaverton, S=Oregon, C=US' -FailClosed
            $trustEntries.Add([PSCustomObject]@{
                Name      = ('Python ' + [IO.Path]::GetFileName($pythonFile))
                Source    = 'HKLM:\\SOFTWARE\\Python\\PythonCore\\3.12\\InstallPath'
                Version   = '3.12'
                Sha256    = (Get-FileHash -LiteralPath $pythonFile -Algorithm SHA256).Hash.ToLowerInvariant()
                HashCheck = 'not applicable'
                Policy    = 'require-valid'
                Signer    = [string]$pythonSig.Signer
                Result    = if ($pythonSig.Passed) { 'PASS (Authenticode valid, Python Software Foundation)' } else { 'FAIL (' + [string]$pythonSig.Reason + ')' }
                FilePath  = $pythonFile
            })
        }
    } catch {
        $trustEntries.Add([PSCustomObject]@{
            Name      = 'Python python.exe'
            Source    = 'HKLM:\\SOFTWARE\\Python\\PythonCore\\3.12\\InstallPath'
            Version   = '3.12'
            Sha256    = ''
            HashCheck = 'not applicable'
            Policy    = 'require-valid'
            Signer    = 'not verified'
            Result    = 'FAIL (' + $_.Exception.Message + ')'
        })
    }

    # Record actual cursor verification results and write the Trust Report.
    # Apply-MacOSTheme.ps1 runs in this same PowerShell process.
    $cursorRecords = @()
    $cursorInMemory = Get-WinMacOSCursorVerification -ErrorAction Stop
    if ($null -ne $cursorInMemory) {
        $cursorRecords = @($cursorInMemory)
    }
    foreach ($cid in @('apple-cursor-dark', 'apple-cursor-light')) {
        if ($downloadPins.ContainsKey($cid)) {
            $cp = $downloadPins[$cid]
            $cursorHash = 'not performed'
            $cursorResult = 'NOT VERIFIED (no cursor verification recorded)'
            $cursorFile = ''
            $matchesCursor = @($cursorRecords | Where-Object {
                [string]$_.Url -ceq [string]$cp.url -and [string]$_.Sha256 -eq [string]$cp.sha256
            })
            if ($matchesCursor.Count -eq 1) {
                $recordedCursor = $matchesCursor[0]
                $cursorHash = [string]$recordedCursor.HashCheck
                $cursorResult = [string]$recordedCursor.Result
                $cursorName = [IO.Path]::GetFileName(([Uri][string]$cp.url).AbsolutePath)
                $candidateCursor = Join-Path (Join-Path $kitRoot 'assets\cursors') $cursorName
                if ($cursorHash -eq 'PASS' -or (Test-Path -LiteralPath $candidateCursor)) {
                    $cursorFile = $candidateCursor
                }
            }
            $cursorEntry = [PSCustomObject]@{
                Name      = [string]$cp.name
                Source    = [string]$cp.url
                Staging   = (Get-WinMacOSStagingDirectory)
                Version   = [string]$cp.version
                Sha256    = [string]$cp.sha256
                HashCheck = $cursorHash
                Policy    = [string]$cp.signaturePolicy
                Signer    = 'not checked (explicit hash-only policy)'
                Result    = $cursorResult
            }
            if ($matchesCursor.Count -ne 1) {
                $cursorName = [IO.Path]::GetFileName(([Uri][string]$cp.url).AbsolutePath)
                $candidateCursor = Join-Path (Join-Path $kitRoot 'assets\cursors') $cursorName
                if (Test-Path -LiteralPath $candidateCursor) {
                    $cursorFile = $candidateCursor
                    try {
                        if (Test-FileSha256 -Path $candidateCursor -ExpectedSha256 ([string]$cp.sha256)) {
                            $cursorEntry.HashCheck = 'PASS'
                            $cursorEntry.Result = 'PASS (SHA-256 verified; explicit hash-only policy)'
                        } else {
                            $cursorEntry.HashCheck = 'FAIL'
                            $cursorEntry.Result = 'FAIL (cursor SHA-256 mismatch)'
                        }
                    } catch {
                        $cursorEntry.HashCheck = 'FAIL'
                        $cursorEntry.Result = "FAIL (cursor SHA-256 check failed: $($_.Exception.Message))"
                    }
                }
            }
            if ($cursorFile) {
                $cursorEntry | Add-Member -NotePropertyName FilePath -NotePropertyValue $cursorFile
            }
            $trustEntries.Add($cursorEntry)
        }
    }
    try {
        $expectedReportPath = Join-Path $kitRoot 'logs\trust-report.txt'
        $reportPath = Write-WinMacOSTrustReport -Entries $trustEntries.ToArray() -ErrorAction Stop
        if (-not $reportPath -or
            -not [string]::Equals([string]$reportPath, $expectedReportPath, [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath $expectedReportPath -PathType Leaf)) {
            throw "Trust Report writer did not create the expected primary report: $expectedReportPath"
        }
        Write-WinMacOSLog -Message "Wrote Trust Report to $reportPath" -LogName 'first-logon.log'
    } catch {
        Write-WinMacOSLog -Message "Could not write Trust Report: $_" -Level 'WARN' -LogName 'first-logon.log'
    }

    Set-Content -LiteralPath $doneMarker -Value "completed-at=$((Get-Date).ToUniversalTime().ToString('o'))" -Encoding UTF8
    Write-WinMacOSLog -Message '=== Win11 macOS-Edition FirstLogon-Setup completed ===' -LogName 'first-logon.log'
} finally {
    try { Stop-Transcript | Out-Null } catch {}
}
