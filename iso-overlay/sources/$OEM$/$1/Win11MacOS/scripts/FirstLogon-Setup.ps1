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
$failedMarker = Join-Path $stateDir 'first-logon.failed'
$inProgressMarker = Join-Path $stateDir 'first-logon.in-progress'
$stagedFlag = Join-Path $stateDir 'staged.flag'
$maxResumeAttempts = 3
$criticalFailures = New-Object System.Collections.Generic.List[string]

function Add-WinMacOSCriticalFailure {
    param([Parameter(Mandatory = $true)][string]$Reason)
    if (-not (Test-Path variable:criticalFailures)) { return }
    if (-not $criticalFailures.Contains($Reason)) { $criticalFailures.Add($Reason) }
}

function Test-WinMacOSWingetAtLeast110 {
    # $true / $false when the version parses; $null when it is unreadable.
    param([AllowNull()][object]$VersionText)
    if ($null -eq $VersionText) { return $null }
    $t = ([string]$VersionText).Trim().TrimStart('v', 'V')
    if ($t -notmatch '^(\d+)\.(\d+)') { return $null }
    $maj = [int]$Matches[1]
    $min = [int]$Matches[2]
    return [bool]($maj -gt 1 -or ($maj -eq 1 -and $min -ge 10))
}

function Register-WinMacOSDownloadFailure {
    # Verification failures (hash, signer, pin policy, staging trust) are critical.
    # Plain network/download/install failures are non-critical and stay FAIL in the Trust Report.
    param(
        [Parameter(Mandatory = $true)][string]$Step,
        [Parameter(Mandatory = $true)]$ErrorRecord
    )
    $msg = [string]$ErrorRecord.Exception.Message
    if (Test-WinMacOSVerificationFailure -ErrorRecord $ErrorRecord) {
        Write-WinMacOSLog -Message "Critical verification failure in ${Step}: $msg" -Level 'ERROR' -LogName 'first-logon.log'
        Add-WinMacOSCriticalFailure -Reason "${Step} verification failure: $msg"
        return $true
    }
    Write-WinMacOSLog -Message "${Step} failed (non-critical; recorded FAIL in the Trust Report): $msg" -Level 'WARN' -LogName 'first-logon.log'
    return $false
}


function Write-WinMacOSEarlyFailureMarker {
    # Runs before kit lockdown. Refuse reparse points on every component before
    # creating state, writing first-logon.failed, or deleting first-logon.done.
    param([Parameter(Mandatory = $true)][string]$Content)
    Assert-WinMacOSNoReparsePoint -Path $kitRoot -ErrorAction Stop
    Assert-WinMacOSNoReparsePoint -Path $stateDir -ErrorAction Stop
    Assert-WinMacOSNoReparsePoint -Path $failedMarker -ErrorAction Stop
    Assert-WinMacOSNoReparsePoint -Path $doneMarker -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force -ErrorAction Stop | Out-Null
    }
    Assert-WinMacOSNoReparsePoint -Path $stateDir -ErrorAction Stop
    $stateItem = Get-Item -LiteralPath $stateDir -Force -ErrorAction Stop
    if (-not $stateItem.PSIsContainer) { throw "Refusing early failure marker: $stateDir is not a directory" }
    foreach ($marker in @($failedMarker, $doneMarker)) {
        if (Test-Path -LiteralPath $marker) {
            $attrs = [IO.File]::GetAttributes($marker)
            if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing early failure marker: $marker is a reparse point"
            }
        }
    }
    Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'state' -FileName 'first-logon.failed' -Content $Content -ErrorAction Stop
    if (Test-Path -LiteralPath $doneMarker) {
        [void](Remove-WinMacOSSafeItem -Path $doneMarker -Root @($kitRoot) -FileOnly -LogName 'first-logon.log' -ErrorAction Stop)
    }
}

function Assert-WinMacOSFirstLogonCanContinue {
    param(
        [string]$Step = 'setup',
        [switch]$KeepLock
    )
    $canContinue = [bool](Test-WinMacOSFirstLogonContinue -KitRoot $kitRoot -KeepLock:$KeepLock -ErrorAction Stop)
    if (-not $canContinue) {
        Write-Host "FirstLogon-Setup stopped before: $Step"
        $stopCode = 0
        # Do not abandon an OpenSSH installer that has not yet been verified.
        if ((Test-Path variable:script:openSshProc) -and ($null -ne $script:openSshProc)) {
            $pendingSsh = $script:openSshProc
            $script:openSshProc = $null
            try {
                if (-not $pendingSsh.HasExited) {
                    $pendingSsh.Kill()
                    [void]$pendingSsh.WaitForExit(5000)
                }
                if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)) {
                    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'first-logon.log' -ErrorAction Stop
                }
            } catch {
                Write-Host "Could not safely stop background OpenSSH setup: $($_.Exception.Message)"
                $stopCode = 1
            } finally {
                try { $pendingSsh.Dispose() } catch {}
            }
        }
        Exit-WinMacOSFirstLogonMutex -All
        exit $stopCode
    }
}

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
# Remove temporary winget tasks left behind if an earlier first-logon run was interrupted.
try {
    $removedWingetTasks = [int](Remove-WinMacOSLeftoverWingetTasks -ErrorAction Stop)
    if ($removedWingetTasks -gt 0) {
        Write-Host "Removed $removedWingetTasks leftover limited winget installation task(s)."
    }
} catch {
    Write-Host "WARN: Could not remove leftover limited winget installation tasks: $($_.Exception.Message)"
}

# Do not reapply the kit after an uninstall. An explicit -Force run is the only way to reapply it.
if (-not (Test-WinMacOSFirstLogonContinue -KitRoot $kitRoot -ClearForForce:$Force -ErrorAction Stop)) {
    exit 0
}

if (-not (Initialize-WinMacOSFirstLogonDirectories -KitRoot $kitRoot -ErrorAction Stop)) { exit 0 }
try {
    Assert-WinMacOSFirstLogonCanContinue -Step 'securing kit scripts' -KeepLock
    Protect-WinMacOSScriptsDirectory -ErrorAction Stop
} catch {
    $aclError = $_
    if (Test-WinMacOSFirstLogonUninstalled -KitRoot $kitRoot) {
        Write-Host "FirstLogon-Setup stopped after the kit was uninstalled: $($aclError.Exception.Message)"
    } else {
        Write-WinMacOSLog -Message "Could not secure the kit scripts directory; stopping setup: $_" -Level 'ERROR' -LogName 'first-logon.log'
        try {
            Write-WinMacOSEarlyFailureMarker -Content "status=failed`nfailed-at=$((Get-Date).ToUniversalTime().ToString('o'))`nerror=ACL lock failed: $($_.Exception.Message)"
        } catch {
            Write-WinMacOSLog -Message "Could not record first-logon.failed safely: $($_.Exception.Message)" -Level 'ERROR' -LogName 'first-logon.log'
        }
    }
    throw $aclError
} finally {
    Exit-WinMacOSFirstLogonMutex -All
}
try {
    Assert-WinMacOSFirstLogonCanContinue -Step 'securing kit directories' -KeepLock
    Protect-WinMacOSKitAcl -LogName 'first-logon.log'
} catch {
    $aclError = $_
    if (Test-WinMacOSFirstLogonUninstalled -KitRoot $kitRoot) {
        Write-Host "FirstLogon-Setup stopped after the kit was uninstalled: $($aclError.Exception.Message)"
    } else {
        Write-WinMacOSLog -Message "Could not lock the kit directories; stopping setup: $_" -Level 'ERROR' -LogName 'first-logon.log'
        try {
            Write-WinMacOSEarlyFailureMarker -Content "status=failed`nfailed-at=$((Get-Date).ToUniversalTime().ToString('o'))`nerror=ACL lock failed: $($_.Exception.Message)"
        } catch {
            Write-WinMacOSLog -Message "Could not record first-logon.failed safely: $($_.Exception.Message)" -Level 'ERROR' -LogName 'first-logon.log'
        }
    }
    throw $aclError
} finally {
    Exit-WinMacOSFirstLogonMutex -All
}

Assert-WinMacOSFirstLogonCanContinue -Step 'starting first-logon' -KeepLock
if ((Test-Path -LiteralPath $doneMarker) -and -not $Force) {
    Write-WinMacOSLog -Message 'FirstLogon-Setup already completed (use -Force to re-run).' -LogName 'first-logon.log'
    Exit-WinMacOSFirstLogonMutex -All
    exit 0
}

$transcriptPath = Join-Path $kitRoot 'logs\first-logon-transcript.log'
try { Start-Transcript -Path $transcriptPath -Append | Out-Null } catch {}
Exit-WinMacOSFirstLogonMutex

try {
    Assert-WinMacOSFirstLogonCanContinue -Step 'recording first-logon state' -KeepLock
    if ((-not $Force) -and (Test-Path -LiteralPath $doneMarker)) {
        Write-WinMacOSLog -Message 'first-logon.done already exists; clearing resume state and exiting cleanly.' -LogName 'first-logon.log'
        if (Test-Path -LiteralPath $inProgressMarker) { Remove-Item -LiteralPath $inProgressMarker -Force -ErrorAction SilentlyContinue }
        Unregister-WinMacOSFirstLogonResumeTask -LogName 'first-logon.log'
        Exit-WinMacOSFirstLogonMutex
        return
    }

    $resumeAttempt = 1
    $resumeStartedUtc = (Get-Date).ToUniversalTime().ToString('o')
    if (Test-Path -LiteralPath $inProgressMarker) {
        try {
            $prevState = Get-Content -LiteralPath $inProgressMarker -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $prevState -and $prevState.PSObject.Properties['attempts'] -and $null -ne $prevState.attempts) {
                $resumeAttempt = ([int]$prevState.attempts) + 1
            }
            if ($null -ne $prevState -and $prevState.PSObject.Properties['startedUtc'] -and $prevState.startedUtc) {
                $resumeStartedUtc = [string]$prevState.startedUtc
            }
        } catch {
            $resumeAttempt = 2
        }
    }
    if ($resumeAttempt -gt $maxResumeAttempts) {
        $exceededMsg = "FirstLogon-Setup exceeded maximum resume attempts ($maxResumeAttempts) after unexpected reboots or interruptions"
        Write-WinMacOSLog -Message $exceededMsg -Level 'ERROR' -LogName 'first-logon.log'
        $failSummary = "status=failed`nfailed-at=$((Get-Date).ToUniversalTime().ToString('o'))`nreasons=$exceededMsg"
        Write-WinMacOSAtomicText -Path $failedMarker -Content $failSummary -ErrorAction Stop
        if (Test-Path -LiteralPath $inProgressMarker) { Remove-Item -LiteralPath $inProgressMarker -Force -ErrorAction SilentlyContinue }
        Unregister-WinMacOSFirstLogonResumeTask -LogName 'first-logon.log'
        throw $exceededMsg
    }
    $inProgressJson = [PSCustomObject]@{
        attempts       = $resumeAttempt
        maxAttempts    = $maxResumeAttempts
        startedUtc     = $resumeStartedUtc
        lastAttemptUtc = (Get-Date).ToUniversalTime().ToString('o')
        targetUser     = [string]$env:USERNAME
    } | ConvertTo-Json -Compress
    Write-WinMacOSAtomicText -Path $inProgressMarker -Content $inProgressJson -ErrorAction Stop
    Assert-WinMacOSFirstLogonCanContinue -Step 'registering the FirstLogon resume task'
    try {
        Register-WinMacOSFirstLogonResumeTask -KitRoot $kitRoot -TargetUser ([string]$env:USERNAME) -LogName 'first-logon.log' -ErrorAction Stop
    } catch {
        Write-WinMacOSLog -Message ("Could not register FirstLogon resume task (continuing): $($_.Exception.Message)") -Level 'WARN' -LogName 'first-logon.log'
    }
    Exit-WinMacOSFirstLogonMutex

    Write-WinMacOSLog -Message ("=== Win11 macOS-Edition FirstLogon-Setup starting (attempt $resumeAttempt/$maxResumeAttempts) ===") -LogName 'first-logon.log'
    $kitConfig = Get-KitConfig

    Assert-WinMacOSFirstLogonCanContinue -Step 'machine staging'
    # 1. OEM-key resilient staging fallback (SetupComplete.cmd may be skipped on OEM keys)
    if (-not (Test-Path -LiteralPath $stagedFlag)) {
        Write-WinMacOSLog -Message 'staged.flag absent; running machine-level safe debloat fallback.' -LogName 'first-logon.log'
        & (Join-Path $scriptsDir 'Invoke-LightDebloat.ps1') -Scope Machine
        Write-WinMacOSAtomicText -Path $stagedFlag -Content "staged-by-firstlogon=$((Get-Date).ToUniversalTime().ToString('o'))" -ErrorAction Stop
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'waiting for winget'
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
    foreach ($requiredPin in @('winget-app-installer', 'winget-app-installer-deps', 'files-community-fallback', 'alt-app-switcher')) {
        if (-not $downloadPins.ContainsKey($requiredPin) -or -not $downloadPins[$requiredPin]) {
            $pinMessage = "Missing $requiredPin entry in download-pins.json"
            Add-WinMacOSCriticalFailure -Reason $pinMessage
            throw (New-WinMacOSVerificationException -Kind policy -Message $pinMessage)
        }
    }

    if ($wingetReady) {
        Assert-WinMacOSFirstLogonCanContinue -Step 'App Installer upgrade'
        # Upgrade outdated inbox App Installer (< 1.10, e.g. v1.6.10121 on Win11 Eval ISO)
        # whose rotated CDN certificate pin fails every install with 0x8A15005E (APPINSTALLER_CLI_ERROR_PINNED_CERTIFICATE_MISMATCH).
        try {
            $wgVerRaw = ((& winget --version 2>&1) | Select-Object -First 1)
            $wgVerText = if ($wgVerRaw) { ([string]$wgVerRaw).Trim().TrimStart('v', 'V') } else { '' }
            $wgAtLeast = Test-WinMacOSWingetAtLeast110 -VersionText $wgVerText
            if ($null -eq $wgAtLeast) {
                Write-WinMacOSLog -Message "winget --version was unreadable ('$wgVerText'); treating App Installer as needing the pinned update." -Level 'WARN' -LogName 'first-logon.log'
            }
            $wgNeedsUpgrade = ($wgAtLeast -ne $true)
            $wgPin = $downloadPins['winget-app-installer']
            $wgDepsPin = $downloadPins['winget-app-installer-deps']
            if ($wgNeedsUpgrade -and $wgPin) {
                Write-WinMacOSLog -Message "Inbox winget ($wgVerRaw) is older than v1.10; updating App Installer to pinned $($wgPin.version)..." -LogName 'first-logon.log'
                $wgStage = $null
                $wgResult = 'FAIL'
                $wgHashCheck = 'FAIL'
                $wgSigner = 'not checked'
                try {
                    $wgStage = Initialize-WinMacOSStagingDirectory
                    if ($wgDepsPin) {
                        $depsZip = Join-Path $wgStage ('winget-deps-' + [guid]::NewGuid().ToString('N') + '.zip')
                        $depsExtract = Join-Path $wgStage ('winget-deps-' + [guid]::NewGuid().ToString('N'))
                        Invoke-SafeHttpsDownload -Url ([string]$wgDepsPin.url) -Destination $depsZip -ExpectedSha256 ([string]$wgDepsPin.sha256)
                        Clear-WinMacOSCurrentTrustRecord
                        Expand-Archive -LiteralPath $depsZip -DestinationPath $depsExtract -Force
                        $x64Deps = @(Get-ChildItem -LiteralPath (Join-Path $depsExtract 'x64') -Filter '*.appx' -File -ErrorAction SilentlyContinue)
                        $depFailures = New-Object System.Collections.Generic.List[string]
                        $depErrors = New-Object System.Collections.Generic.List[object]
                        foreach ($depPkg in $x64Deps) {
                            $depSatisfied = $false
                            if ($depPkg.Name -match '^(.+)_(\d+\.\d+\.\d+\.\d+)_([A-Za-z0-9]+)\.appx$' -and (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) {
                                $depName = $Matches[1]
                                $depVer = [version]$Matches[2]
                                $depArch = $Matches[3]
                                $allowedArchs = if ($depArch -ieq 'x64') { @('X64', 'Neutral', '') } elseif ($depArch -ieq 'neutral') { @('X64', 'X86', 'Arm64', 'Neutral', '') } else { @($depArch, 'Neutral', '') }
                                $installedDeps = @(Get-AppxPackage -Name $depName -ErrorAction SilentlyContinue)
                                foreach ($inst in $installedDeps) {
                                    # Get-AppxPackage -Name accepts wildcards; require an exact Name match plus
                                    # either System SignatureKind or the official Microsoft Corporation publisher.
                                    $instName = if ($inst.PSObject.Properties['Name'] -and $null -ne $inst.Name) { [string]$inst.Name } else { '' }
                                    if ($instName -ine $depName) { continue }
                                    $instSigKind = if ($inst.PSObject.Properties['SignatureKind'] -and $null -ne $inst.SignatureKind) { [string]$inst.SignatureKind } else { '' }
                                    $instPub = if ($inst.PSObject.Properties['Publisher'] -and $null -ne $inst.Publisher) { [string]$inst.Publisher } else { '' }
                                    $instPubId = if ($inst.PSObject.Properties['PublisherId'] -and $null -ne $inst.PublisherId) { [string]$inst.PublisherId } else { '' }
                                    $trustedDep = ($instSigKind -ieq 'System') -or (
                                        [string]::Equals($instPub, 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US', [System.StringComparison]::Ordinal) -and ($instPubId -ieq '8wekyb3d8bbwe')
                                    )
                                    if (-not $trustedDep) { continue }
                                    $instArch = if ($null -ne $inst.Architecture) { [string]$inst.Architecture } else { '' }
                                    if ($allowedArchs -notcontains $instArch) { continue }
                                    try {
                                        $instVer = [version]([string]$inst.Version)
                                        if ($instVer -ge $depVer) {
                                            $depSatisfied = $true
                                            Write-WinMacOSLog -Message "App Installer dependency $($depPkg.Name): SKIP (already satisfied by $depName $instVer [$instArch] >= $depVer)" -LogName 'first-logon.log'
                                            break
                                        }
                                    } catch {}
                                }
                            }
                            if ($depSatisfied) { continue }
                            try {
                                # -ForceApplicationShutdown is Microsoft's documented parameter to avoid
                                # 0x80073D02 when an inbox app (e.g. WebExperience) holds the framework open.
                                Add-AppxPackage -Path $depPkg.FullName -ForceApplicationShutdown -ErrorAction Stop
                            } catch {
                                $depFailures.Add("$($depPkg.Name): $($_.Exception.Message)")
                                $depErrors.Add($_)
                                Write-WinMacOSLog -Message "App Installer dependency $($depPkg.Name) failed to install: $($_.Exception.Message)" -Level 'ERROR' -LogName 'first-logon.log'
                            }
                        }
                        if ($depFailures.Count -gt 0) {
                            # Every dependency install failure is critical. Signature and trust
                            # rejections are not reliably distinguishable from other deployment
                            # errors after PowerShell wraps them, so this fails closed.
                            $depMessage = "App Installer dependency install failed: $($depFailures -join '; ')"
                            Add-WinMacOSCriticalFailure -Reason $depMessage
                            $depInner = $depErrors[0].Exception
                            $depEx = New-Object System.Security.SecurityException($depMessage, $depInner)
                            $depKind = 'dependency'
                            if (Test-WinMacOSVerificationFailure -ErrorRecord $depErrors[0]) {
                                $walk = $depInner
                                while ($null -ne $walk) {
                                    if ($null -ne $walk.Data -and $walk.Data.Contains('WinMacOSVerificationFailure')) {
                                        $depKind = [string]$walk.Data['WinMacOSVerificationFailure']
                                        break
                                    }
                                    $walk = $walk.InnerException
                                }
                            }
                            $depEx.Data['WinMacOSVerificationFailure'] = $depKind
                            throw $depEx
                        }
                    }
                    $bundlePath = Join-Path $wgStage ('Microsoft.DesktopAppInstaller-' + [guid]::NewGuid().ToString('N') + '.msixbundle')
                    Invoke-SafeHttpsDownload -Url ([string]$wgPin.url) -Destination $bundlePath -ExpectedSha256 ([string]$wgPin.sha256)
                    $wgHashCheck = 'PASS'
                    $sigCheck = Test-WinMacOSAuthenticodeSignature -Path $bundlePath -SignaturePolicy ([string]$wgPin.signaturePolicy) -ExpectedSigner ([string]$wgPin.expectedSigner) -Pin $wgPin -FailClosed
                    $wgTs = if ($sigCheck.PSObject.Properties['TimestampSigner']) { [string]$sigCheck.TimestampSigner } else { 'none' }
                    $wgSigner = "$($sigCheck.Status): $($sigCheck.Signer); timestamp signer: $wgTs"
                    Write-WinMacOSLog -Message "App Installer bundle Authenticode Status=$($sigCheck.Status); signer=$($sigCheck.Signer); timestamp signer=$wgTs" -LogName 'first-logon.log'
                    Add-AppxPackage -Path $bundlePath -ForceApplicationShutdown -ErrorAction Stop
                    Update-SessionPath | Out-Null
                    $newWgVer = ((& winget --version 2>&1) | Select-Object -First 1)
                    if ((Test-WinMacOSWingetAtLeast110 -VersionText $newWgVer) -eq $true) {
                        $wgResult = "PASS (updated to $newWgVer)"
                        Write-WinMacOSLog -Message "Updated App Installer: $wgVerRaw -> $newWgVer ($wgSigner)" -LogName 'first-logon.log'
                    } else {
                        $wgResult = "FAIL (winget version after update is '$newWgVer'; expected >= 1.10)"
                        Write-WinMacOSLog -Message "App Installer update did not reach winget >= 1.10 (got '$newWgVer'); recorded FAIL in the Trust Report." -Level 'ERROR' -LogName 'first-logon.log'
                    }
                } catch {
                    $wgResult = "FAIL ($($_.Exception.Message))"
                    [void](Register-WinMacOSDownloadFailure -Step 'App Installer update' -ErrorRecord $_)
                } finally {
                    try { Clear-WinMacOSStagingDirectory } catch {}
                }
                $trustEntries.Add([PSCustomObject]@{
                    Name      = [string]$wgPin.name
                    Source    = [string]$wgPin.url
                    Staging   = if ($wgStage) { $wgStage } else { Get-WinMacOSStagingDirectory }
                    Version   = [string]$wgPin.version
                    Sha256    = [string]$wgPin.sha256
                    HashCheck = $wgHashCheck
                    Policy    = [string]$wgPin.signaturePolicy
                    Signer    = $wgSigner
                    Result    = $wgResult
                })
            }
        } catch {
            Write-WinMacOSLog -Message "Could not check/update App Installer version: $_" -Level 'WARN' -LogName 'first-logon.log'
        }

        Assert-WinMacOSFirstLogonCanContinue -Step 'runtime installation'
        # Agent-ready runtimes first
        $runtimePackages = @(Get-WinMacOSPinnedPackages -Group Runtime)
        foreach ($pkg in $runtimePackages) {
            Assert-WinMacOSFirstLogonCanContinue -Step 'installing an application'
            try {
                $res = Install-PinnedWingetPackage -PackageId $pkg -LogName 'first-logon.log'
                if ($null -eq $res) { throw "Install-PinnedWingetPackage returned null for $pkg" }
                if ($res.InstalledNow) { $installedByKit.Add($pkg) }
                $wInfo = Get-WingetPackageTrustInfo -PackageId $pkg
                $trustEntries.Add([PSCustomObject]@{
                    Name    = $pkg
                    Source  = "winget:$pkg"
                    Version = if ($wInfo) { $wInfo.Version } else { 'Unknown' }
                    Sha256  = if ($wInfo) { $wInfo.Hash } else { 'not available (winget-managed)' }
                    Policy  = 'winget-pinned-id'
                    Signer  = if ($wInfo) { $wInfo.Signer } else { 'not checked (winget-managed)' }
                    Result  = if ($res.Success) { if ($res.InstalledNow) { 'PASS (installed)' } else { 'PASS (already installed)' } } else { 'FAIL' }
                })
                if ($res.PSObject.Properties['PythonMismatch'] -and $res.PythonMismatch) {
                    $trustEntries[$trustEntries.Count - 1].Result = 'WARN (' + [string]$res.PythonDetails + ')'
                }
            } catch {
                $errDetail = ($_ | Out-String).Trim()
                $errStack = [string]$_.ScriptStackTrace
                Write-WinMacOSLog -Message "Runtime package $pkg failed with exception: $errDetail | Stack: $errStack" -Level 'ERROR' -LogName 'first-logon.log'
                $trustEntries.Add([PSCustomObject]@{
                    Name    = $pkg
                    Source  = "winget:$pkg"
                    Version = 'Unknown'
                    Sha256  = 'not available (winget-managed)'
                    Policy  = 'winget-pinned-id'
                    Signer  = 'not checked (winget-managed)'
                    Result  = "FAIL (exception: $($_.Exception.Message))"
                })
            }
        }

        # Refresh PATH in the same PowerShell session right after runtimes
        Update-SessionPath | Out-Null
        Write-WinMacOSLog -Message 'Refreshed session PATH after runtime installs.' -LogName 'first-logon.log'

        Assert-WinMacOSFirstLogonCanContinue -Step 'desktop application installation'
        # Core macOS UX + final additions (all official pinned winget IDs)
        $uxPackages = @(Get-WinMacOSPinnedPackages -Group Desktop)
        foreach ($pkg in $uxPackages) {
            Assert-WinMacOSFirstLogonCanContinue -Step 'installing an application'
            try {
                $res = Install-PinnedWingetPackage -PackageId $pkg -LogName 'first-logon.log'
                if ($res.InstalledNow) { $installedByKit.Add($pkg) }
                if (-not $res.Success -and $pkg -eq 'FilesCommunity.Files') {
                    Write-WinMacOSLog -Message 'Files winget install failed; attempting pinned Files fallback package.' -Level 'WARN' -LogName 'first-logon.log'
                    $filesPin = $downloadPins['files-community-fallback']
                    $stagingDir = $null
                    $filesResult = 'FAIL'
                    $filesHashCheck = 'FAIL'
                    $filesSigner = 'Unverified'
                    try {
                        $stagingDir = Initialize-WinMacOSStagingDirectory
                        $dlPath = Join-Path $stagingDir ('files-' + [guid]::NewGuid().ToString('N') + '.msixbundle')
                        if (-not $filesPin) { throw (New-WinMacOSVerificationException -Kind policy -Message 'Missing files-community-fallback entry in download-pins.json') }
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
                        [void](Register-WinMacOSDownloadFailure -Step 'Files pinned fallback' -ErrorRecord $_)
                    } finally {
                        try { Clear-WinMacOSStagingDirectory } catch {
                            $filesResult = "FAIL ($($_.Exception.Message))"
                            [void](Register-WinMacOSDownloadFailure -Step 'Files pinned fallback cleanup' -ErrorRecord $_)
                        }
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
            } catch {
                $errDetail = ($_ | Out-String).Trim()
                $errStack = [string]$_.ScriptStackTrace
                Write-WinMacOSLog -Message "Desktop package $pkg failed with exception: $errDetail | Stack: $errStack" -Level 'ERROR' -LogName 'first-logon.log'
                [void](Register-WinMacOSDownloadFailure -Step 'Desktop package' -ErrorRecord $_)
                $trustEntries.Add([PSCustomObject]@{
                    Name    = $pkg
                    Source  = "winget:$pkg"
                    Version = 'Unknown'
                    Sha256  = 'not available (winget-managed)'
                    Policy  = 'winget-pinned-id'
                    Signer  = 'not checked (winget-managed)'
                    Result  = "FAIL (exception: $($_.Exception.Message))"
                })
            }
        }

        Update-SessionPath | Out-Null

        Assert-WinMacOSFirstLogonCanContinue -Step 'font installation'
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

    Assert-WinMacOSFirstLogonCanContinue -Step 'AltAppSwitcher installation'
    # 3. Install open-source AltAppSwitcher from pinned release (SHA-256 + Authenticode policy verified)
    $altAppDir = Join-Path $kitRoot 'tools\AltAppSwitcher'
    $altAppExe = Join-Path $altAppDir 'AltAppSwitcher.exe'
    $aasPin = $downloadPins['alt-app-switcher']
    $aasStagingDir = Get-WinMacOSStagingDirectory
    $aasResult = 'SKIPPED (already installed)'
    $aasHashCheck = 'SKIPPED'
    $aasSigner = 'Previously installed'
    if (-not (Test-Path -LiteralPath $altAppExe)) {
        $aasHashCheck = 'FAIL'
        try {
            $aasStagingDir = Initialize-WinMacOSStagingDirectory
            $aasZip = Join-Path $aasStagingDir ('aas-' + [guid]::NewGuid().ToString('N') + '.zip')
            $aasStageExtract = Join-Path $aasStagingDir ('aas-extract-' + [guid]::NewGuid().ToString('N'))
            if (-not $aasPin) { throw (New-WinMacOSVerificationException -Kind policy -Message 'Missing alt-app-switcher entry in download-pins.json') }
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
            [void](Register-WinMacOSDownloadFailure -Step 'AltAppSwitcher pinned install' -ErrorRecord $_)
        } finally {
            Clear-WinMacOSCurrentTrustRecord
            try { Clear-WinMacOSStagingDirectory } catch {}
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

    Assert-WinMacOSFirstLogonCanContinue -Step 'Everything setup'
    # 4. Enable Everything background service and startup
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $everythingExe = @(
        (Join-Path $env:ProgramFiles 'Everything\Everything.exe'),
        $(if ($pf86) { Join-Path $pf86 'Everything\Everything.exe' } else { $null })
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

    if ($everythingExe) {
        Write-WinMacOSLog -Message "Configuring Everything service: $everythingExe" -LogName 'first-logon.log'
        Start-Process -FilePath $everythingExe -ArgumentList '-install-service' -Wait -NoNewWindow -ErrorAction SilentlyContinue
        Start-Process -FilePath $everythingExe -ArgumentList '-startup' -NoNewWindow -ErrorAction SilentlyContinue
    } else {
        Write-WinMacOSLog -Message 'Everything.exe not found yet; skipping service setup.' -Level 'WARN' -LogName 'first-logon.log'
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'user debloat'
    # 5. User-scope light debloat
    & (Join-Path $scriptsDir 'Invoke-LightDebloat.ps1') -Scope User

    Assert-WinMacOSFirstLogonCanContinue -Step 'applying the theme'
    # 6. Apply macOS theme (critical step; snapshots state first, records installedByKit)
    try {
        $themeMode = if ($kitConfig.theme) { [string]$kitConfig.theme } else { 'dark' }
        Set-WinMacOSCursorVerification -Clear -ErrorAction Stop
        # Capture the theme script's error stream so non-terminating errors (ErrorActionPreference Continue) are counted.
        $themeErrors = New-Object System.Collections.Generic.List[string]
        $themeOut = @(& (Join-Path $scriptsDir 'Apply-MacOSTheme.ps1') -Theme $themeMode -InstalledByKit @($installedByKit) 2>&1)
        foreach ($item in $themeOut) {
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $themeErrors.Add([string]$item)
            } elseif ($null -ne $item) {
                Write-Host ([string]$item)
            }
        }
        if ($themeErrors.Count -gt 0) {
            throw "Apply-MacOSTheme reported $($themeErrors.Count) error(s): $($themeErrors -join ' | ')"
        }
    } catch {
        $errDetail = ($_ | Out-String).Trim()
        $errStack = [string]$_.ScriptStackTrace
        Write-WinMacOSLog -Message "Critical step Apply-MacOSTheme failed: $errDetail | Stack: $errStack" -Level 'ERROR' -LogName 'first-logon.log'
        $criticalFailures.Add("Apply-MacOSTheme: $($_.Exception.Message)")
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'Agent Control and OpenSSH'
    # 7. Agent OS Control + OpenSSH (opt-in via kit.json, default enabled)
    $agentEnabled = $true
    if ($null -ne $kitConfig.agentControl -and $null -ne $kitConfig.agentControl.enabled) {
        $agentEnabled = [bool]$kitConfig.agentControl.enabled
    }
    $openSshEnabled = $false
    $openSshConfigValid = $false
    if ($null -ne $kitConfig -and $kitConfig.PSObject.Properties['openSsh'] -and $null -ne $kitConfig.openSsh -and
        $kitConfig.openSsh.PSObject.Properties['enabled'] -and $null -ne $kitConfig.openSsh.enabled -and
        $kitConfig.openSsh.enabled -is [bool]) {
        $openSshEnabled = [bool]$kitConfig.openSsh.enabled
        $openSshConfigValid = $true
    }
    $agentInstallFailed = $false
    $openSshProc = $null
    $openSshTimeoutSec = 180
    if ($agentEnabled) {
        if (-not $openSshConfigValid) {
            Write-WinMacOSLog -Message 'FAIL: Could not read openSsh.enabled from kit.json; failing closed and not starting Enable-OpenSSH.ps1.' -Level 'ERROR' -LogName 'first-logon.log'
            if (Test-Path variable:trustEntries) {
                $trustEntries.Add([PSCustomObject]@{
                    Name      = 'OpenSSH.Server (Windows Capability)'
                    Source    = 'WindowsCapability:OpenSSH.Server~~~~0.0.1.0'
                    Version   = '0.0.1.0'
                    Sha256    = 'not applicable (Windows capability)'
                    HashCheck = 'not applicable'
                    Policy    = 'windows-capability'
                    Signer    = 'Microsoft Windows'
                    Result    = 'FAIL (could not read openSsh.enabled from kit.json)'
                })
            }
        } elseif (-not $openSshEnabled) {
            Write-WinMacOSLog -Message 'OpenSSH Server skipped (openSsh.enabled is false in kit.json).' -LogName 'first-logon.log'
            if (Test-Path variable:trustEntries) {
                $trustEntries.Add([PSCustomObject]@{
                    Name      = 'OpenSSH.Server (Windows Capability)'
                    Source    = 'WindowsCapability:OpenSSH.Server~~~~0.0.1.0'
                    Version   = '0.0.1.0'
                    Sha256    = 'not applicable (Windows capability)'
                    HashCheck = 'not applicable'
                    Policy    = 'windows-capability'
                    Signer    = 'Microsoft Windows'
                    Result    = 'SKIP (disabled in kit.json)'
                })
            }
        } else {
            Assert-WinMacOSFirstLogonCanContinue -Step 'OpenSSH setup'
            $reconcileRegistered = $false
            $reconcileRegError = ''
            Enter-WinMacOSFirstLogonMutex -ErrorAction Stop
            try {
                if (Test-WinMacOSFirstLogonUninstalled -KitRoot $kitRoot) {
                    throw 'The kit was uninstalled; OpenSSH reconcile task was not registered.'
                }
                Register-WinMacOSOpenSshReconcileTask -KitRoot $kitRoot -TargetUser ([string]$env:USERNAME) -LogName 'first-logon.log' -ErrorAction Stop
                $reconcileRegistered = $true
            } catch {
                $reconcileRegError = $_.Exception.Message
            } finally {
                Exit-WinMacOSFirstLogonMutex
            }
            Assert-WinMacOSFirstLogonCanContinue -Step 'starting OpenSSH'
            if (-not $reconcileRegistered) {
                # Never start an install that could finish in the background without a reconcile task.
                $exposed = $true
                try {
                    $exposed = [bool](Test-WinMacOSOpenSshExistingExposure -ErrorAction Stop)
                } catch {
                    $exposed = $true
                    $reconcileRegError += "; could not check existing OpenSSH state: $($_.Exception.Message)"
                }
                $regMessage = "OpenSSH reconcile task not registered; Enable-OpenSSH.ps1 was not started. $reconcileRegError"
                if ($exposed) {
                    $regMessage += ' An existing OpenSSH capability, service, or firewall rule may still be exposed.'
                    Write-WinMacOSLog -Message $regMessage -Level 'ERROR' -LogName 'first-logon.log'
                    Add-WinMacOSCriticalFailure -Reason $regMessage
                } else {
                    Write-WinMacOSLog -Message ($regMessage + ' No OpenSSH capability or firewall rule is present (non-critical).') -Level 'WARN' -LogName 'first-logon.log'
                }
                if (Test-Path variable:trustEntries) {
                    $trustEntries.Add([PSCustomObject]@{
                        Name      = 'OpenSSH.Server (Windows Capability)'
                        Source    = 'WindowsCapability:OpenSSH.Server~~~~0.0.1.0'
                        Version   = '0.0.1.0'
                        Sha256    = 'not applicable (Windows capability)'
                        HashCheck = 'not applicable'
                        Policy    = 'windows-capability'
                        Signer    = 'Microsoft Windows'
                        Result    = 'FAIL (reconcile task not registered)'
                    })
                }
            } else {
                try {
                    $openSshScript = Join-Path $scriptsDir 'Enable-OpenSSH.ps1'
                    if (Test-Path -LiteralPath $openSshScript) {
                        $psExe = Join-Path $PSHOME 'powershell.exe'
                        if (-not (Test-Path -LiteralPath $psExe)) {
                            $psExe = (Get-Process -Id $PID).Path
                        }
                        $sshArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $openSshScript)
                        if ($env:USERNAME) {
                            $sshArgs += @('-TargetUser', $env:USERNAME)
                        }
                        $openSshProc = Start-Process -FilePath $psExe -ArgumentList $sshArgs -PassThru -WindowStyle Hidden -ErrorAction Stop
                        Write-WinMacOSLog -Message ("Started Enable-OpenSSH.ps1 in background process (PID=$($openSshProc.Id), timeout=" + $openSshTimeoutSec + 's).') -LogName 'first-logon.log'
                    }
                } catch {
                    Write-WinMacOSLog -Message "Could not start Enable-OpenSSH.ps1 (non-critical): $($_.Exception.Message)" -Level 'WARN' -LogName 'first-logon.log'
                    $startResult = 'FAIL (containment not performed after launch error)'
                    $launchContained = $false
                    if (Get-Command Invoke-WinMacOSOpenSshContainment -ErrorAction SilentlyContinue) {
                        try {
                            Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'first-logon.log' -ErrorAction Stop
                            $launchContained = $true
                            $startResult = 'pending (contained)'
                            Register-WinMacOSOpenSshReconcileTask -KitRoot $kitRoot -TargetUser ([string]$env:USERNAME) -LogName 'first-logon.log' -ErrorAction Stop
                        } catch {
                            if ($launchContained) {
                                $containErr = "OpenSSH reconcile task registration failed after containment following launch error: $($_.Exception.Message)"
                            } else {
                                $containErr = "OpenSSH containment failed after launch error: $($_.Exception.Message)"
                            }
                            Write-WinMacOSLog -Message $containErr -Level 'ERROR' -LogName 'first-logon.log'
                            if (Get-Command Add-WinMacOSCriticalFailure -ErrorAction SilentlyContinue) {
                                Add-WinMacOSCriticalFailure -Reason $containErr
                            } elseif (Test-Path variable:criticalFailures) {
                                $criticalFailures.Add($containErr)
                            }
                            if ($launchContained) {
                                $startResult = "FAIL (contained; reconcile task registration failed: $($_.Exception.Message))"
                            } else {
                                $startResult = "FAIL (containment failed: $($_.Exception.Message))"
                            }
                        }
                    } else {
                        $containErr = 'OpenSSH containment failed after launch error: containment command is unavailable.'
                        Write-WinMacOSLog -Message $containErr -Level 'ERROR' -LogName 'first-logon.log'
                        if (Get-Command Add-WinMacOSCriticalFailure -ErrorAction SilentlyContinue) {
                            Add-WinMacOSCriticalFailure -Reason $containErr
                        } elseif (Test-Path variable:criticalFailures) {
                            $criticalFailures.Add($containErr)
                        }
                    }
                    if (Test-Path variable:trustEntries) {
                        $trustEntries.Add([PSCustomObject]@{
                            Name      = 'OpenSSH.Server (Windows Capability)'
                            Source    = 'WindowsCapability:OpenSSH.Server~~~~0.0.1.0'
                            Version   = '0.0.1.0'
                            Sha256    = 'not applicable (Windows capability)'
                            HashCheck = 'not applicable'
                            Policy    = 'windows-capability'
                            Signer    = 'Microsoft Windows'
                            Result    = $startResult
                        })
                    }
                }
            }
        }
        Assert-WinMacOSFirstLogonCanContinue -Step 'installing Agent Control'
        [AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', $null)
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

    Assert-WinMacOSFirstLogonCanContinue -Step 'hot corners initialization'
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

    Assert-WinMacOSFirstLogonCanContinue -Step 'securing scripts for shortcuts'
    # Secure scripts again immediately before creating the elevated uninstall shortcut.
    Protect-WinMacOSScriptsDirectory -ErrorAction Stop

    Assert-WinMacOSFirstLogonCanContinue -Step 'creating shortcuts'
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

    Assert-WinMacOSFirstLogonCanContinue -Step 'Python verification'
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
            if (-not $pythonSig.Passed) {
                $pythonFail = 'Python ' + [IO.Path]::GetFileName($pythonFile) + ' verification failure: ' + [string]$pythonSig.Reason
                Write-WinMacOSLog -Message "Critical verification failure for $pythonFail" -Level 'ERROR' -LogName 'first-logon.log'
                Add-WinMacOSCriticalFailure -Reason $pythonFail
            }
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
        [void](Register-WinMacOSDownloadFailure -Step 'Python Authenticode' -ErrorRecord $_)
        Add-WinMacOSCriticalFailure -Reason ('Python verification failure: ' + $_.Exception.Message)
    }

    # Wait up to the bounded timeout for the background Enable-OpenSSH.ps1 process (non-critical
    # for theming, but containment on timeout/failure IS critical so port 22 is never left exposed).
    if ((Test-Path variable:openSshProc) -and $null -ne $openSshProc) {
        $sshResult = 'pending (containment not yet performed)'
        $needsContainment = $true
        $sshFailureDetail = 'unknown'
        try {
            $finished = $openSshProc.WaitForExit($openSshTimeoutSec * 1000)
            if (-not $finished) {
                # Kill ONLY the script PID; never TrustedInstaller or DISM.
                try { $openSshProc.Kill() } catch {}
                try { [void]$openSshProc.WaitForExit(5000) } catch {}
                $sshFailureDetail = 'timed out after ' + $openSshTimeoutSec + 's'
                Write-WinMacOSLog -Message ('Enable-OpenSSH.ps1 did not finish within ' + $openSshTimeoutSec + 's; killed script PID ' + $openSshProc.Id + ' and running containment.') -Level 'WARN' -LogName 'first-logon.log'
            } elseif ($openSshProc.ExitCode -eq 0) {
                if (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) {
                    $needsContainment = $false
                    $sshResult = 'PASS (installed and hardened)'
                    Write-WinMacOSLog -Message 'Enable-OpenSSH.ps1 finished cleanly and hardening marker is confirmed.' -LogName 'first-logon.log'
                } else {
                    $sshFailureDetail = 'exited 0 without hardening marker'
                    Write-WinMacOSLog -Message 'Enable-OpenSSH.ps1 exited 0 without hardening-confirmed marker; running containment.' -Level 'WARN' -LogName 'first-logon.log'
                }
            } else {
                $sshFailureDetail = "exit code $($openSshProc.ExitCode)"
                Write-WinMacOSLog -Message "Enable-OpenSSH.ps1 exited with code $($openSshProc.ExitCode); running containment." -Level 'WARN' -LogName 'first-logon.log'
            }
        } catch {
            $sshFailureDetail = $_.Exception.Message
            Write-WinMacOSLog -Message "Enable-OpenSSH.ps1 wait failed ($sshFailureDetail); running containment." -Level 'WARN' -LogName 'first-logon.log'
        } finally {
            try { $openSshProc.Dispose() } catch {}
            $openSshProc = $null
        }

        if ($needsContainment) {
            try {
                # Serialize this containment with any Enable-OpenSSH or reconcile instance.
                $firstLogonSshMutex = New-WinMacOSSecureMutex -Name 'Global\Win11MacOS-OpenSSH' -ErrorAction Stop
                $firstLogonSshHeld = $false
                $firstLogonSshContained = $false
                $firstLogonSshObserved = 'unknown'
                try {
                    try {
                        $firstLogonSshHeld = $firstLogonSshMutex.WaitOne(5000)
                    } catch {
                        $sshCause = $_.Exception
                        while ($null -ne $sshCause) {
                            if ($sshCause -is [System.Threading.AbandonedMutexException]) { $firstLogonSshHeld = $true; break }
                            $sshCause = $sshCause.InnerException
                        }
                        if (-not $firstLogonSshHeld) { throw }
                    }
                    if ($firstLogonSshHeld) {
                        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName 'first-logon.log' -ErrorAction Stop
                        $firstLogonSshContained = $true
                    } else {
                        try {
                            $firstLogonSshObserved = [string](Get-WinMacOSOpenSshObservedState -KitRoot $kitRoot -ErrorAction Stop)
                        } catch {
                            $firstLogonSshObserved = 'unknown'
                        }
                        Write-WinMacOSLog -Message "Another OpenSSH instance owns the mutex; no containment was performed by FirstLogon. Observed OpenSSH state: $firstLogonSshObserved." -Level 'WARN' -LogName 'first-logon.log'
                    }
                } finally {
                    try {
                        if ($firstLogonSshHeld) { $firstLogonSshMutex.ReleaseMutex() }
                    } finally {
                        $firstLogonSshMutex.Dispose()
                    }
                }
                Assert-WinMacOSFirstLogonCanContinue -Step 'registering OpenSSH reconcile after containment' -KeepLock
                try {
                    Register-WinMacOSOpenSshReconcileTask -KitRoot $kitRoot -TargetUser $env:USERNAME -LogName 'first-logon.log' -ErrorAction Stop
                } finally {
                    Exit-WinMacOSFirstLogonMutex
                }
                if ($firstLogonSshContained) {
                    $sshResult = 'pending (contained)'
                    Write-WinMacOSLog -Message "OpenSSH contained ($sshFailureDetail); reconcile task scheduled for next elevated boot/logon." -Level 'WARN' -LogName 'first-logon.log'
                } elseif ($firstLogonSshObserved -eq 'hardened') {
                    $sshResult = 'PASS (already hardened by another instance; no containment performed)'
                    Write-WinMacOSLog -Message "OpenSSH is already hardened ($sshFailureDetail); no containment was performed by FirstLogon." -LogName 'first-logon.log'
                } elseif ($firstLogonSshObserved -in @('absent', 'disabled')) {
                    $sshResult = "pending ($firstLogonSshObserved; no containment performed)"
                    Write-WinMacOSLog -Message "OpenSSH observed state is $firstLogonSshObserved ($sshFailureDetail); no containment was performed by FirstLogon. Reconcile task scheduled for next elevated boot/logon." -Level 'WARN' -LogName 'first-logon.log'
                } else {
                    $sshFailure = "FAIL: OpenSSH state is $firstLogonSshObserved and is not hardened ($sshFailureDetail); another OpenSSH instance holds the mutex and no containment was performed. Reconcile task scheduled for next elevated boot/logon."
                    $sshResult = "FAIL (OpenSSH $firstLogonSshObserved; containment not performed)"
                    Write-WinMacOSLog -Message $sshFailure -Level 'ERROR' -LogName 'first-logon.log'
                    Add-WinMacOSCriticalFailure -Reason $sshFailure
                }
            } catch {
                $containErr = "OpenSSH containment failed ($sshFailureDetail): $($_.Exception.Message)"
                Write-WinMacOSLog -Message $containErr -Level 'ERROR' -LogName 'first-logon.log'
                Add-WinMacOSCriticalFailure -Reason $containErr
                $sshResult = "FAIL (containment failed: $($_.Exception.Message))"
            }
        }

        if (Test-Path variable:trustEntries) {
            $trustEntries.Add([PSCustomObject]@{
                Name      = 'OpenSSH.Server (Windows Capability)'
                Source    = 'WindowsCapability:OpenSSH.Server~~~~0.0.1.0'
                Version   = '0.0.1.0'
                Sha256    = 'not applicable (Windows capability)'
                HashCheck = 'not applicable'
                Policy    = 'windows-capability'
                Signer    = 'Microsoft Windows'
                Result    = $sshResult
            })
        }
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'writing the Trust Report'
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
    foreach ($entry in $trustEntries) {
        $entryHash = if ($entry.PSObject.Properties['HashCheck']) { [string]$entry.HashCheck } else { '' }
        $entryResult = if ($entry.PSObject.Properties['Result']) { [string]$entry.Result } else { '' }
        $entryName = if ($entry.PSObject.Properties['Name']) { [string]$entry.Name } else { 'unknown' }
        $cursorHashFailure = ($entryName -like '*Cursor*') -and ($entryHash -eq 'FAIL')
        $pythonFail = ($entryName -like 'Python *') -and $entryResult.StartsWith('FAIL')
        if ($pythonFail -or $cursorHashFailure -or ($entryHash -eq 'FAIL' -and ($entryResult -match 'SHA-256 mismatch|SHA-256 check failed|verification failed'))) {
            Write-WinMacOSLog -Message "Critical verification failure for ${entryName}: $entryResult" -Level 'ERROR' -LogName 'first-logon.log'
            if ((Test-Path variable:criticalFailures) -and -not $criticalFailures.Contains("${entryName}: $entryResult")) {
                $criticalFailures.Add("${entryName}: $entryResult")
            }
        }
    }

    # Agent Control installation is non-critical: a failure or timeout keeps first-logon.done
    # reachable, but the Trust Report must show it as FAIL.
    $agentReportFailed = $false
    $agentReportReason = ''
    if ((Test-Path variable:agentInstallFailed) -and $agentInstallFailed) {
        $agentReportFailed = $true
        $agentReportReason = 'Install-AgentControl.ps1 failed'
    }
    try {
        $agentMarkerPath = Join-Path (Join-Path $kitRoot 'agent-control') 'install-failed'
        if (Test-Path -LiteralPath $agentMarkerPath) {
            $agentReportFailed = $true
            if (-not $agentReportReason) { $agentReportReason = 'install-failed marker present' }
        }
    } catch {
        $agentReportFailed = $true
        $agentReportReason = 'could not inspect install-failed marker: ' + $_.Exception.Message
    }
    $agentPipEvidence = [AppDomain]::CurrentDomain.GetData('Win11MacOS.AgentPipHashVerification')
    $agentReportResult = 'NOT VERIFIED (no successful hash-locked pip installation recorded)'
    if (-not $agentReportFailed -and $agentPipEvidence -is [System.Collections.IDictionary] -and $agentPipEvidence['Result'] -eq 'FAIL') {
        $agentReportFailed = $true
        $agentReportReason = 'hash-locked pip installation failed'
    }
    if ($agentReportFailed) {
        $agentReportResult = 'FAIL (' + $agentReportReason + '; see logs\agent-install.log and logs\agent-control-pip.log)'
    } elseif ($agentPipEvidence -is [System.Collections.IDictionary] -and $agentPipEvidence['Result'] -eq 'PASS') {
        $agentReportResult = 'PASS (hash-locked installation completed)'
    }
    $trustEntries.Add([PSCustomObject]@{
        Name      = 'Agent Control (hash-locked pip installation)'
        Source    = 'https://pypi.org/simple (requirements.lock, pip.lock, build-requirements.lock)'
        Version   = 'hash-locked'
        Sha256    = 'see agent-integrity.sha256'
        HashCheck = 'required (--require-hashes)'
        Policy    = 'hash-locked'
        Signer    = 'not applicable'
        Result    = $agentReportResult
    })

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
        $errDetail = ($_ | Out-String).Trim()
        Write-WinMacOSLog -Message "Could not write Trust Report: $errDetail" -Level 'ERROR' -LogName 'first-logon.log'
        if (Test-Path variable:criticalFailures) {
            $criticalFailures.Add("TrustReport: $($_.Exception.Message)")
        }
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'recording Agent Control diagnostics'
    # Capture Agent Control task and listener state for offline VM log collection.
    $captureAgentDiagnostics = Microsoft.PowerShell.Utility\Get-Variable -Name agentEnabled -ValueOnly -ErrorAction SilentlyContinue
    if ($captureAgentDiagnostics) {
        try {
            $agentDiag = New-Object System.Collections.Generic.List[string]
            $agentDiag.Add("Captured UTC: $((Get-Date).ToUniversalTime().ToString('o'))")
            foreach ($agentTaskName in @('Win11MacOS Agent Control', 'Win11MacOS Agent HUD')) {
                try {
                    $agentTask = Get-ScheduledTask -TaskName $agentTaskName -ErrorAction Stop
                    $agentInfo = Get-ScheduledTaskInfo -TaskName $agentTaskName -ErrorAction Stop
                    $agentDiag.Add("Task '$agentTaskName': state=$($agentTask.State); lastResult=$($agentInfo.LastTaskResult)")
                } catch {
                    $agentDiag.Add("Task '$agentTaskName': query failed: $($_.Exception.Message)")
                }
            }
            try {
                $agentPort = 8765
                $agentConfigPath = [IO.Path]::Combine($kitRoot, 'agent-control', 'config.json')
                if ([IO.File]::Exists($agentConfigPath)) {
                    $agentConfig = [IO.File]::ReadAllText($agentConfigPath).TrimStart([char]0xFEFF) | ConvertFrom-Json -ErrorAction Stop
                    if ($agentConfig.PSObject.Properties['port']) { $agentPort = [int]$agentConfig.port }
                }
                $agentListeners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { [int]$_.LocalPort -eq $agentPort })
                if ($agentListeners.Count -eq 0) {
                    $agentDiag.Add("Listener on port $($agentPort): none")
                } else {
                    foreach ($agentListener in $agentListeners) {
                        $agentDiag.Add("Listener on port $($agentPort): $($agentListener.LocalAddress) pid=$($agentListener.OwningProcess)")
                    }
                }
                $agentProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and ($_.CommandLine -match 'agent_control' -or $_.CommandLine -match 'hud\.hud_app') })
                $agentDiag.Add("Agent Control runner: interactive scheduled task (not a Windows service); matching processes=$($agentProcesses.Count)")
            } catch {
                $agentDiag.Add("Listener or process query failed: $($_.Exception.Message)")
            }
            Assert-WinMacOSNoReparsePoint -Path ([IO.Path]::Combine($kitRoot, 'logs', 'agent-diagnostics.log')) -ErrorAction Stop
            Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'logs' -FileName 'agent-diagnostics.log' -Content (($agentDiag -join [Environment]::NewLine) + [Environment]::NewLine) -ErrorAction Stop | Out-Null
        } catch {
            Write-WinMacOSLog -Message "Could not write Agent Control diagnostics: $($_.Exception.Message)" -Level 'WARN' -LogName 'first-logon.log'
        }
    }

    Assert-WinMacOSFirstLogonCanContinue -Step 'recording completion' -KeepLock
    if ((Test-Path variable:criticalFailures) -and $criticalFailures.Count -gt 0) {
        $failSummary = "status=failed`nfailed-at=$((Get-Date).ToUniversalTime().ToString('o'))`nreasons=" + ($criticalFailures -join '; ')
        Write-WinMacOSAtomicText -Path $failedMarker -Content $failSummary -ErrorAction Stop
        if (Test-Path -LiteralPath $doneMarker) { Remove-Item -LiteralPath $doneMarker -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $inProgressMarker) { Remove-Item -LiteralPath $inProgressMarker -Force -ErrorAction SilentlyContinue }
        Unregister-WinMacOSFirstLogonResumeTask -LogName 'first-logon.log'
        Write-WinMacOSLog -Message "FirstLogon-Setup finished with $($criticalFailures.Count) critical failure(s); first-logon.done NOT written: $($criticalFailures -join '; ')" -Level 'ERROR' -LogName 'first-logon.log'
        throw "FirstLogon-Setup failed critical step(s): $($criticalFailures -join '; ')"
    }

    if ((Test-Path variable:failedMarker) -and (Test-Path -LiteralPath $failedMarker)) { Remove-Item -LiteralPath $failedMarker -Force -ErrorAction SilentlyContinue }
    Write-WinMacOSAtomicText -Path $doneMarker -Content "status=ok`ncompleted-at=$((Get-Date).ToUniversalTime().ToString('o'))" -ErrorAction Stop
    if (Test-Path -LiteralPath $inProgressMarker) { Remove-Item -LiteralPath $inProgressMarker -Force -ErrorAction SilentlyContinue }
    Unregister-WinMacOSFirstLogonResumeTask -LogName 'first-logon.log'
    Write-WinMacOSLog -Message '=== Win11 macOS-Edition FirstLogon-Setup completed ===' -LogName 'first-logon.log'
} catch {
    $failureRecord = $_
    $errDetail = ($_ | Out-String).Trim()
    $errStack = [string]$_.ScriptStackTrace
    $recordFailure = $false
    try {
        Enter-WinMacOSFirstLogonMutex -ErrorAction Stop
        $recordFailure = -not [bool](Test-WinMacOSFirstLogonUninstalled -KitRoot $kitRoot)
    } catch {
        $recordFailure = $false
    }
    if (-not $recordFailure) {
        Write-Host "FirstLogon-Setup stopped; failure state was not written: $errDetail"
        Exit-WinMacOSFirstLogonMutex -All
        throw $failureRecord
    }
    try {
        Write-WinMacOSLog -Message "FirstLogon-Setup terminated with unhandled exception: $errDetail | Stack: $errStack" -Level 'ERROR' -LogName 'first-logon.log'
    } catch {}
    try {
        if (-not (Test-Path -LiteralPath $failedMarker)) {
            Write-WinMacOSAtomicText -Path $failedMarker -Content "status=failed`nfailed-at=$((Get-Date).ToUniversalTime().ToString('o'))`nerror=$($_.Exception.Message)" -ErrorAction Stop
        }
        if (Test-Path -LiteralPath $inProgressMarker) { Remove-Item -LiteralPath $inProgressMarker -Force -ErrorAction SilentlyContinue }
        Unregister-WinMacOSFirstLogonResumeTask -LogName 'first-logon.log'
    } catch {}
    throw
} finally {
    try { Stop-Transcript | Out-Null } catch {}
    Exit-WinMacOSFirstLogonMutex -All
}
