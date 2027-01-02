#Requires -Version 5.1
<#
.SYNOPSIS
    Idempotently stops and removes AI Agent OS Control tasks, firewall rule, secrets, venv, and shortcuts.
#>
[CmdletBinding()]
param(
    [switch]$PurgeBrowserProfile,
    [switch]$DisableOpenSSH,
    [switch]$PurgeLogs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$agentRoot = Join-Path $kitRoot 'agent-control'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
$logName = 'uninstall.log'
$script:agentRestoreFailures = 0
Write-WinMacOSLog -Message '=== Uninstall-AgentControl starting ===' -LogName $logName

# Cancel a pending FirstLogon resume before changing anything else.
function Test-AgentUninstallElevated {
  $purgeElevated = $true
  try {
      $purgeIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
      $purgePrincipal = New-Object System.Security.Principal.WindowsPrincipal($purgeIdentity)
      $purgeElevated = $purgePrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) -or
                       ($purgeIdentity.User.Value -eq 'S-1-5-18')
  } catch {
      # Unknown elevation state: do not delete inside the user's profile.
      $purgeElevated = $true
  }
  return $purgeElevated
}

if (Test-AgentUninstallElevated) {
    try {
        $script:agentRestoreFailures += [int](Stop-WinMacOSFirstLogonResumeForUninstall -KitRoot $kitRoot -LogName $logName -ErrorAction Stop)
    } catch {
        Write-WinMacOSLog -Message "Could not cancel FirstLogon resume: $($_.Exception.Message)" -Level 'ERROR' -LogName $logName
        exit 1
    }
} else {
    Write-Host 'Not elevated: skipping FirstLogon resume cleanup; continuing with per-user cleanup.'
}

foreach ($tn in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control')) {
    try { Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch {}
    try { Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue } catch {}
}

# Keep the OpenSSH reconcile task and the containment guard while a prefetch is unfinished,
# capability servicing is active, or OpenSSH is being disabled. They are removed at the end
# only after servicing has finished and OpenSSH is removed or contained.
$script:keepOpenSshReconcile = $false
try {
    if ($DisableOpenSSH -or (Test-WinMacOSOpenSshPrefetchMarker) -or (Test-WinMacOSOpenSshServicingActive) -or (Test-WinMacOSOpenSshContainmentGuardTask)) {
        $script:keepOpenSshReconcile = $true
    }
} catch {
    $script:keepOpenSshReconcile = $true
}
if (-not $script:keepOpenSshReconcile) {
    try { Stop-ScheduledTask -TaskName 'Win11MacOS OpenSSH Reconcile' -ErrorAction SilentlyContinue } catch {}
    try { Unregister-ScheduledTask -TaskName 'Win11MacOS OpenSSH Reconcile' -Confirm:$false -ErrorAction SilentlyContinue } catch {}
}

Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -and ($_.CommandLine -match 'agent_control' -or $_.CommandLine -match 'hud\.hud_app')
} | ForEach-Object {
    $exe = [string]$_.ExecutablePath
    $created = $_.CreationDate
    Stop-WinMacOSVerifiedProcess -ProcessId $_.ProcessId -ExpectedPath $exe -ExpectedStartTime $created
}

Remove-NetFirewallRule -Name 'Win11MacOS-AgentControl-LAN' -ErrorAction SilentlyContinue

$secretsDir = Join-Path $agentRoot 'secrets'
if (Test-Path -LiteralPath $secretsDir) {
    try {
        # Check the root and path before changing any permissions.
        [void](Assert-WinMacOSSafeDeletePath -Path $secretsDir -Root $agentRoot -ErrorAction Stop)
        $secretsAttrs = [System.IO.File]::GetAttributes($secretsDir)
        if (($secretsAttrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            $tokenPath = Join-Path $secretsDir 'token'
            if (Test-Path -LiteralPath $tokenPath) {
                $tokenAttrs = [System.IO.File]::GetAttributes($tokenPath)
                if (($tokenAttrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    try { & icacls.exe $tokenPath /setintegritylevel Medium 2>&1 | Out-Null } catch {}
                    try { & icacls.exe $tokenPath /grant:r "*S-1-5-32-544:(F)" 2>&1 | Out-Null } catch {}
                    try { & attrib.exe -R -S -H $tokenPath 2>&1 | Out-Null } catch {}
                }
            }
            try { & icacls.exe $secretsDir /reset /C 2>&1 | Out-Null } catch {}
        }
        if (-not (Remove-WinMacOSSafeItem -Path $secretsDir -Root $agentRoot -LogName $logName -ErrorAction Stop)) {
            throw "Path still exists after deletion: $secretsDir"
        }
    } catch {
        $script:agentRestoreFailures++
        Write-WinMacOSLog -Message "Could not safely remove $secretsDir : $_" -Level 'ERROR' -LogName $logName
    }
}
$venvDir = Join-Path $agentRoot 'venv'
# If only Agent Control is removed, keep hot corners running with system Python.
$extrasModule = Join-Path $scriptsDir 'lib\Extras.psm1'
if (Test-Path -LiteralPath $extrasModule) {
    try {
        Import-Module $extrasModule -Force
        $hotTask = Get-XHotTask
        if ($hotTask -and [bool](Get-XFlag 'HotCornersOwned' $false)) {
            $usesVenv = @($hotTask.Actions | Where-Object {
                [string]$_.Execute -like "$venvDir\*"
            }).Count -gt 0
            if ($usesVenv) {
                if ([string]$hotTask.State -eq 'Disabled') {
                    Remove-XHotCorners
                    Write-WinMacOSLog -Message 'Removed disabled hot corners task that depended on the agent Python environment.' -LogName $logName
                } else {
                    Enable-XHotCorners -SystemOnly
                    $after = Get-XHotTask
                    $stillVenv = $after -and (@($after.Actions | Where-Object { [string]$_.Execute -like "$venvDir\*" }).Count -gt 0)
                    if ($stillVenv) { Remove-XHotCorners }
                }
            }
        }
    } catch {
        Write-WinMacOSLog -Message "Could not move hot corners to system Python: $_" -Level 'WARN' -LogName $logName
    }
}
if (Test-Path -LiteralPath $venvDir) {
    try {
        if (-not (Remove-WinMacOSSafeItem -Path $venvDir -Root $agentRoot -LogName $logName -ErrorAction Stop)) {
            throw "Path still exists after deletion: $venvDir"
        }
    } catch {
        $script:agentRestoreFailures++
        Write-WinMacOSLog -Message "Could not safely remove $venvDir : $_" -Level 'ERROR' -LogName $logName
    }
}
$cfgFile = Join-Path $agentRoot 'config.json'
if (Test-Path -LiteralPath $cfgFile) {
    Remove-Item -LiteralPath $cfgFile -Force -ErrorAction SilentlyContinue
}

$browserProfileLeft = $false
if ($PurgeBrowserProfile) {
    $purgeElevated = Test-AgentUninstallElevated
    if ($purgeElevated) {
        $browserProfileLeft = $true
        $purgeMessage = 'Browser profile was left in place because uninstall is elevated. To remove and recreate it, run this command in a non-administrator PowerShell window:'
        $purgeCommand = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Win11MacOS\scripts\Reset-AgentBrowserProfile.ps1"'
        Write-WinMacOSLog -Message "$purgeMessage $purgeCommand" -Level 'WARN' -LogName $logName
        Write-Host $purgeMessage
        Write-Host $purgeCommand
    } else {
    $profileRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'
    $profileDir = Join-Path $profileRoot 'browser-profile'
    if (Test-Path -LiteralPath $profileDir) {
        try {
            if (-not (Remove-WinMacOSSafeItem -Path $profileDir -Root $profileRoot -LogName $logName -ErrorAction Stop)) {
                throw "Path still exists after deletion: $profileDir"
            }
        } catch {
            $script:agentRestoreFailures++
            Write-WinMacOSLog -Message "Could not safely remove $profileDir : $_" -Level 'ERROR' -LogName $logName
        }
    }
    }
}

$desktopPath = [Environment]::GetFolderPath('Desktop')
$programsPath = [Environment]::GetFolderPath('Programs')
$startDir = ''
$shortcutTargets = New-Object System.Collections.Generic.List[object]
$shortcutRoots = New-Object System.Collections.Generic.List[object]
if ($desktopPath) {
    $shortcutRoots.Add([PSCustomObject]@{ Directory = $desktopPath; Root = $desktopPath })
}
if ($programsPath) {
    $startDir = Join-Path $programsPath 'Win11 macOS'
    $shortcutRoots.Add([PSCustomObject]@{ Directory = $startDir; Root = $programsPath })
}
foreach ($lnk in @('Toggle Agent Control.lnk', 'Start Agent Browser Debug.lnk', 'Reset Agent Browser Profile.lnk')) {
    foreach ($shortcutRoot in $shortcutRoots) {
        $shortcutPath = Join-Path $shortcutRoot.Directory $lnk
        # GetAttributes also finds dangling links, which the safe deleter removes.
        $present = $false
        try {
            [void][System.IO.File]::GetAttributes($shortcutPath)
            $present = $true
        } catch {
            $inner = $_.Exception
            while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
            if (-not ($inner -is [System.IO.FileNotFoundException] -or $inner -is [System.IO.DirectoryNotFoundException])) {
                $present = $true
            }
        }
        if ($present) {
            $shortcutTargets.Add([PSCustomObject]@{ Path = $shortcutPath; Root = $shortcutRoot.Root })
        }
    }
}
if ($shortcutTargets.Count -gt 0) {
    if (Test-AgentUninstallElevated) {
        $shortcutMessage = 'Agent Control shortcuts were left in place because uninstall is elevated. Remove the following files yourself as your normal user:'
        Write-WinMacOSLog -Message $shortcutMessage -Level 'WARN' -LogName $logName
        Write-Host $shortcutMessage
        foreach ($shortcutTarget in $shortcutTargets) {
            $shortcutPath = [string]$shortcutTarget.Path
            Write-Host $shortcutPath
            Write-WinMacOSLog -Message $shortcutPath -Level 'WARN' -LogName $logName
        }
    } else {
        foreach ($shortcutTarget in $shortcutTargets) {
            $shortcutPath = [string]$shortcutTarget.Path
            $shortcutDeleteRoot = [string]$shortcutTarget.Root
            try {
                if (-not (Remove-WinMacOSSafeItem -Path $shortcutPath -Root $shortcutDeleteRoot -FileOnly -LogName $logName -ErrorAction Stop)) {
                    throw "Shortcut still exists after deletion: $shortcutPath"
                }
            } catch {
                $script:agentRestoreFailures++
                Write-WinMacOSLog -Message "Could not safely remove $shortcutPath : $_" -Level 'ERROR' -LogName $logName
            }
        }
    }
}

# Report the saved original firewall profile so the user can restore it by hand.
try {
    foreach ($sshProfileMessage in @(Get-WinMacOSOpenSshSavedProfileMessage -ErrorAction Stop)) {
        Write-Host ([string]$sshProfileMessage)
        Write-WinMacOSLog -Message ([string]$sshProfileMessage) -LogName $logName
    }
} catch {
    Write-WinMacOSLog -Message "Could not report the original saved OpenSSH firewall profile: $_" -Level 'WARN' -LogName $logName
}

$script:openSshServicingPending = $false
$script:openSshRemovalFailed = $false
if ($DisableOpenSSH) {
    # The guard keeps containing while uninstall runs, and does not decide the final state until uninstall records completion.
    try { Set-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress' } catch {
        Write-WinMacOSLog -Message "Could not record uninstall-in-progress: $($_.Exception.Message)" -Level 'WARN' -LogName $logName
    }
    try { Clear-WinMacOSOpenSshGuardState -Name 'openssh-containment-guard-stop' } catch {}
    $prefetchPath = Join-Path $scriptsDir 'Start-OpenSSHCapabilityPrefetch.ps1'
    foreach ($candidate in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -in @('powershell.exe', 'pwsh.exe') -and $_.CommandLine -and
        $_.CommandLine.IndexOf($prefetchPath, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
        $_.CommandLine.IndexOf('-ContainmentGuard', [StringComparison]::OrdinalIgnoreCase) -lt 0
    } | Sort-Object { if ($_.CommandLine -match '(?i)-Worker\b') { 1 } else { 0 } })) {
        [void](Stop-WinMacOSVerifiedProcess -ProcessId ([int]$candidate.ProcessId) -ExpectedPath ([string]$candidate.ExecutablePath) -ExpectedStartTime $candidate.CreationDate)
    }
    # Contain immediately. Stopping the prefetch script does not stop Windows servicing.
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    $servicingDone = Wait-WinMacOSOpenSshServicing -TimeoutSec 1200
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    if (-not $servicingDone -or (Test-WinMacOSOpenSshServicingActive)) {
        $script:openSshServicingPending = $true
        Write-WinMacOSLog -Message 'OpenSSH capability servicing is still active; OpenSSH stays contained and its startup type and firewall rule are not restored.' -Level 'WARN' -LogName $logName
    }
}

if ($DisableOpenSSH) {
    $sshdConfig = Join-Path $env:ProgramData 'ssh\sshd_config'
    $openSshMarker = Join-Path (Join-Path $kitRoot 'state') 'openssh-hardened.marker'
    if (Test-Path -LiteralPath $openSshMarker) {
        try {
            [void](Remove-WinMacOSSafeItem -Path $openSshMarker -Root $kitRoot -FileOnly -LogName $logName -ErrorAction Stop)
        } catch {
            $script:agentRestoreFailures++
            Write-WinMacOSLog -Message "Could not safely remove $openSshMarker : $_" -Level 'ERROR' -LogName $logName
        }
    }
    $backupSshd = Join-Path $kitRoot 'backup\sshd_config.orig'
    if (Test-Path -LiteralPath $backupSshd) {
        try {
            Assert-WinMacOSNoReparsePoint -Path $sshdConfig -ErrorAction Stop
            Copy-Item -LiteralPath $backupSshd -Destination $sshdConfig -Force -ErrorAction Stop
            Write-WinMacOSLog -Message 'Restored original sshd_config from backup\sshd_config.orig.' -LogName $logName
        } catch {
            $script:agentRestoreFailures++
            Write-WinMacOSLog -Message "Could not restore $sshdConfig : $_" -Level 'ERROR' -LogName $logName
        }
    }

    $state = Read-BackupState
    $sshSnap = $null
    if ($state -and $state.PSObject.Properties['openSsh']) {
        $sshSnap = $state.openSsh
    }

    # Remove the capability the kit installed before any restore, so a failed removal can keep OpenSSH contained.
    if ($script:openSshServicingPending) {
        if ($sshSnap -and $sshSnap.PSObject.Properties['capabilityWasInstalled'] -and -not [bool]$sshSnap.capabilityWasInstalled) {
            $script:openSshRemovalFailed = $true
            Write-WinMacOSLog -Message 'Skipped capability removal because servicing is still active; OpenSSH stays contained.' -Level 'WARN' -LogName $logName
        }
    } elseif ($sshSnap -and $sshSnap.PSObject.Properties['capabilityWasInstalled'] -and -not [bool]$sshSnap.capabilityWasInstalled) {
        try {
            Stop-Service -Name sshd -ErrorAction SilentlyContinue
            Remove-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop | Out-Null
            Write-WinMacOSLog -Message 'Removed OpenSSH Server capability that the kit installed.' -LogName $logName
        } catch {
            $script:openSshRemovalFailed = $true
            Write-WinMacOSLog -Message "Could not remove OpenSSH Server capability: $_" -Level 'WARN' -LogName $logName
        }
        if (Test-WinMacOSOpenSshServicingActive) {
            $script:openSshServicingPending = $true
        }
    }
    if ($script:openSshRemovalFailed) {
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    }

    if ($script:openSshServicingPending -or $script:openSshRemovalFailed) {
        Write-WinMacOSLog -Message 'Skipped restoring the sshd startup type and the OpenSSH firewall rule because capability servicing is still active or the capability removal failed.' -Level 'WARN' -LogName $logName
    } elseif ($sshSnap -and $sshSnap.PSObject.Properties['startupType'] -and $sshSnap.startupType) {
        try {
            Set-Service -Name sshd -StartupType $sshSnap.startupType -ErrorAction Stop
            Write-WinMacOSLog -Message "Restored sshd startup type to $($sshSnap.startupType)." -LogName $logName
        } catch {
            Write-WinMacOSLog -Message "Could not restore sshd startup type: $_" -Level 'WARN' -LogName $logName
        }
    }

    # An unknown previous state is treated as pre-existing, so the rule is never deleted.
    if ($script:openSshServicingPending -or $script:openSshRemovalFailed) {
        # Left contained. Do not change the firewall rule while servicing is pending or after a failed removal.
    } else {
    $ruleExistedBefore = $true
    if ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleExisted']) {
        $recorded = $sshSnap.firewallRuleExisted
        if ($recorded -is [bool] -and -not $recorded) {
            $ruleExistedBefore = $false
        }
    }
    if (-not $ruleExistedBefore) {
        Remove-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        Write-WinMacOSLog -Message 'Removed kit-created firewall rule OpenSSH-Server-In-TCP.' -LogName $logName
    } elseif ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleEnabled'] -and $sshSnap.firewallRuleEnabled) {
        $enabled = [string]$sshSnap.firewallRuleEnabled
        if ($enabled -eq 'False' -or $enabled -eq '0') {
            Disable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        } else {
            Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        }
        Write-WinMacOSLog -Message 'Restored pre-existing OpenSSH-Server-In-TCP enabled state.' -LogName $logName
    }
    }

}

try {
    Restore-WinMacOSAclSnapshot -Scope AgentControl -LogName $logName
} catch {
    $script:agentRestoreFailures++
    Write-WinMacOSLog -Message "Could not restore original kit ACLs: $_" -Level 'ERROR' -LogName $logName
}

if ($env:LOCALAPPDATA -and (Test-AgentUninstallElevated)) {
    $userDataMessage = 'Per-user Agent Control data under %LOCALAPPDATA%\WinMacOS-Agent was left in place because uninstall is elevated. To remove it, run this command in a non-administrator PowerShell window:'
    $userDataCommand = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Win11MacOS\scripts\Uninstall-AgentControl.ps1"'
    Write-WinMacOSLog -Message "$userDataMessage $userDataCommand" -Level 'WARN' -LogName $logName
    Write-Host $userDataMessage
    Write-Host $userDataCommand
} elseif ($env:LOCALAPPDATA) {
    $agentUserRoot = Join-Path $env:LOCALAPPDATA 'WinMacOS-Agent'
    $agentUserParent = $env:LOCALAPPDATA
    foreach ($childName in @('audit', 'hotcorners')) {
        $child = Join-Path $agentUserRoot $childName
        if ([System.IO.Directory]::Exists($child) -or [System.IO.File]::Exists($child)) {
            try {
                if (-not (Remove-WinMacOSSafeItem -Path $child -Root $agentUserParent -LogName $logName -ErrorAction Stop)) {
                    throw "Path still exists after deletion: $child"
                }
                Write-WinMacOSLog -Message "Removed per-user Agent Control data: $child" -LogName $logName
            } catch {
                $script:agentRestoreFailures++
                Write-WinMacOSLog -Message "Could not safely remove $child : $_" -Level 'ERROR' -LogName $logName
            }
        }
    }
    $profileDir = Join-Path $agentUserRoot 'browser-profile'
    $profilePresent = [System.IO.Directory]::Exists($profileDir) -or [System.IO.File]::Exists($profileDir)
    $otherEntries = @()
    if ([System.IO.Directory]::Exists($agentUserRoot)) {
        $otherEntries = @([System.IO.Directory]::GetFileSystemEntries($agentUserRoot))
    }
    if (-not $profilePresent -and $otherEntries.Count -eq 0 -and [System.IO.Directory]::Exists($agentUserRoot)) {
        try {
            if (-not (Remove-WinMacOSSafeItem -Path $agentUserRoot -Root $agentUserParent -LogName $logName -ErrorAction Stop)) {
                throw "Path still exists after deletion: $agentUserRoot"
            }
            Write-WinMacOSLog -Message "Removed $agentUserRoot" -LogName $logName
        } catch {
            $script:agentRestoreFailures++
            Write-WinMacOSLog -Message "Could not safely remove $agentUserRoot : $_" -Level 'ERROR' -LogName $logName
        }
    } elseif ($profilePresent) {
        Write-WinMacOSLog -Message "Left $agentUserRoot in place because the browser profile is still present." -LogName $logName
    }
}

if ($PurgeLogs) {
    $logDir = Join-Path $kitRoot 'logs'
    if (Test-Path -LiteralPath $logDir) {
        Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    Write-WinMacOSLog -Message 'Purged Win11MacOS log files.' -LogName $logName
}

if ($DisableOpenSSH) {
    $servicingStillActive = $script:openSshServicingPending
    try { if (Test-WinMacOSOpenSshServicingActive) { $servicingStillActive = $true } } catch { $servicingStillActive = $true }
    $capRemoved = $false
    try {
        $capEnd = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop
        $capRemoved = ($null -eq $capEnd) -or ([string]$capEnd.State -eq 'NotPresent')
    } catch { $capRemoved = $false }
    if ($servicingStillActive) {
        # Servicing can still finish and enable sshd after uninstall exits. Contain now and leave
        # the SYSTEM containment guard and the reconcile task in place. Clear uninstall-in-progress
        # so the guard removes itself once servicing is done and OpenSSH is contained.
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
        try {
            if (-not (Test-WinMacOSOpenSshContainmentGuardTask)) {
                Register-WinMacOSOpenSshContainmentGuardTask -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            }
        } catch {
            Write-WinMacOSLog -Message "Could not ensure the containment guard task: $($_.Exception.Message)" -Level 'WARN' -LogName $logName
        }
        try {
            if (-not (Test-WinMacOSOpenSshReconcileTask)) {
                Register-WinMacOSOpenSshReconcileTask -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            }
        } catch {
            Write-WinMacOSLog -Message "Could not ensure the reconcile task: $($_.Exception.Message)" -Level 'WARN' -LogName $logName
        }
        try { Clear-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress' } catch {}
        Write-WinMacOSLog -Message 'Capability servicing was still active at the end of uninstall; OpenSSH contained, reconcile task and containment guard kept.' -Level 'WARN' -LogName $logName
    } elseif ((-not $script:openSshRemovalFailed) -or (Test-WinMacOSOpenSshContained)) {
        # Servicing finished and OpenSSH is removed or contained. Record completion so the guard removes itself.
        try { Set-WinMacOSOpenSshGuardState -Name 'openssh-containment-guard-stop' } catch {}
        try { Clear-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress' } catch {}
        try { Unregister-WinMacOSOpenSshContainmentGuardTask -LogName $logName } catch {}
        try { Stop-ScheduledTask -TaskName 'Win11MacOS OpenSSH Reconcile' -ErrorAction SilentlyContinue } catch {}
        try { Unregister-ScheduledTask -TaskName 'Win11MacOS OpenSSH Reconcile' -Confirm:$false -ErrorAction SilentlyContinue } catch {}
        if (Test-WinMacOSOpenSshPrefetchMarker) {
            # Uninstall stopped the prefetch parent and worker earlier.
            [void](Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $kitRoot -PrefetchProcessesStopped)
        }
        Write-WinMacOSLog -Message 'OpenSSH servicing finished and OpenSSH is removed or contained; removed the reconcile task and containment guard.' -LogName $logName
    } else {
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
        try {
            if (-not (Test-WinMacOSOpenSshContainmentGuardTask)) {
                Register-WinMacOSOpenSshContainmentGuardTask -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            }
        } catch {}
        try { Clear-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress' } catch {}
        Write-WinMacOSLog -Message 'OpenSSH could not be confirmed removed or contained at the end of uninstall; containment guard and reconcile task kept.' -Level 'WARN' -LogName $logName
    }
} elseif ($script:keepOpenSshReconcile) {
    Write-WinMacOSLog -Message 'Kept the OpenSSH reconcile task because an unfinished prefetch or capability servicing is still pending.' -LogName $logName
}

if ($script:agentRestoreFailures -gt 0) {
    Write-WinMacOSLog -Message "=== Uninstall-AgentControl completed with $script:agentRestoreFailures restore failure(s) ===" -Level 'ERROR' -LogName $logName
    exit 1
}
if ($browserProfileLeft) {
    Write-WinMacOSLog -Message '=== Uninstall-AgentControl completed; browser profile left in place for non-elevated cleanup ===' -LogName $logName
} else {
    Write-WinMacOSLog -Message '=== Uninstall-AgentControl completed ===' -LogName $logName
}

$global:LASTEXITCODE = 0
