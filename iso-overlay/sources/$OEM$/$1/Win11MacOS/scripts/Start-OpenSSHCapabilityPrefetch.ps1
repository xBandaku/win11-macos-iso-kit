#Requires -Version 5.1
<#
.SYNOPSIS
    Starts a bounded OpenSSH Server capability download early, from SetupComplete.
    Saves the original state first and contains OpenSSH afterwards.
    Enable-OpenSSH.ps1 performs the later keys-only, private-network hardening.
    The OpenSSH mutex stays held until containment finishes. A durable
    prefetch-started-not-contained state is written before the worker starts,
    and the reconcile task is registered before that, so a killed parent,
    reboot, or servicing that outlives the worker is contained later.
#>
[CmdletBinding()]
param(
    [switch]$Worker,
    [switch]$ContainmentGuard
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($ContainmentGuard) {
    $kitRoot = 'C:\Win11MacOS'
    $scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
    Initialize-WinMacOSDirectories
    try {
        [void](Invoke-WinMacOSOpenSshContainmentGuard -KitRoot $kitRoot -LogName 'openssh.log')
    } catch {
        try { Write-WinMacOSLog -Message ("Containment guard stopped: " + $_.Exception.Message) -Level 'WARN' -LogName 'openssh.log' } catch {}
    }
    exit 0
}

if ($Worker) {
    try {
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop | Out-Null
        exit 0
    } catch {
        Write-Error $_ -ErrorAction Continue
        exit 1
    }
}

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories
$logName = 'openssh.log'
$capName = 'OpenSSH.Server~~~~0.0.1.0'

function Write-PrefetchLog {
    param([string]$Message, [string]$Level = 'INFO')
    try { Write-WinMacOSLog -Message $Message -Level $Level -LogName $logName | Out-Null } catch {}
}

function Enter-PrefetchMutex {
    param([int]$Milliseconds = 0)
    $m = New-WinMacOSSecureMutex -Name 'Global\Win11MacOS-OpenSSH' -ErrorAction Stop
    try {
        $got = $m.WaitOne($Milliseconds)
    } catch [System.Threading.AbandonedMutexException] {
        $got = $true
    } catch {
        if ($_.Exception.InnerException -is [System.Threading.AbandonedMutexException]) { $got = $true }
        else { $m.Dispose(); throw }
    }
    if ($got) { return $m }
    $m.Dispose()
    return $null
}

function Exit-PrefetchMutex {
    param($Mutex)
    if ($null -ne $Mutex) {
        try { $Mutex.ReleaseMutex() } catch {}
        try { $Mutex.Dispose() } catch {}
    }
}

$mutex = $null
$proc = $null
$markerWritten = $false
try {
    $kit = Get-Content -LiteralPath (Join-Path $kitRoot 'kit.json') -Raw -ErrorAction Stop | ConvertFrom-Json
    if ($null -eq $kit.openSsh -or -not $kit.openSsh.PSObject.Properties['enabled'] -or
        -not ($kit.openSsh.enabled -is [bool]) -or -not $kit.openSsh.enabled) {
        Write-PrefetchLog 'OpenSSH capability prefetch skipped because kit.json does not explicitly enable OpenSSH.'
        exit 0
    }

    $mutex = Enter-PrefetchMutex
    if ($null -eq $mutex) {
        Write-PrefetchLog 'OpenSSH capability prefetch skipped because another OpenSSH instance is running.' 'WARN'
        exit 0
    }

    $cap = Get-WindowsCapability -Online -Name $capName -ErrorAction Stop
    if ($cap -and [string]$cap.State -eq 'Installed') {
        Write-PrefetchLog ('OpenSSH capability prefetch: ' + $capName + ' is already installed; no changes made.')
        exit 0
    }

    $state = Read-BackupState
    if (-not $state) {
        $state = [PSCustomObject]@{
            schemaVersion = 1
            timestamp = (Get-Date).ToUniversalTime().ToString('o')
        }
    }
    $saved = $state.PSObject.Properties['openSsh']
    if (-not $saved -or $null -eq $saved.Value) {
        $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
        $startup = $null
        if ($svc) { $startup = [string]$svc.StartType }
        $fw = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
        $fwEnabled = $null
        $fwProfile = $null
        if ($fw) {
            $fwEnabled = [string]$fw.Enabled
            $fwProfile = [string]$fw.Profile
        }
        $snap = [PSCustomObject]@{
            capabilityWasInstalled = $false
            servicePresent = [bool]$svc
            startupType = $startup
            firewallRuleExisted = [bool]$fw
            firewallRuleEnabled = $fwEnabled
            firewallRuleProfile = $fwProfile
            sshdConfigBackup = 'C:\Win11MacOS\backup\sshd_config.orig'
            targetUser = ''
        }
        $state | Add-Member -NotePropertyName 'openSsh' -NotePropertyValue $snap -Force
        Save-BackupState -State $state
        Write-PrefetchLog 'OpenSSH capability prefetch saved the original OpenSSH state into backup\state.json.'
    }

    # Register boot/logon containment and the independent SYSTEM containment guard
    # before any capability install starts. The guard does not depend on this process.
    Register-WinMacOSOpenSshReconcileTask -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    Clear-WinMacOSOpenSshGuardState -Name 'openssh-containment-guard-stop'
    Clear-WinMacOSOpenSshGuardState -Name 'openssh-uninstall-in-progress'
    Register-WinMacOSOpenSshContainmentGuardTask -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    Set-WinMacOSOpenSshPrefetchMarker
    $markerWritten = $true
    Write-PrefetchLog 'OpenSSH capability prefetch recorded prefetch-started-not-contained and registered the reconcile task before starting the worker.'

    $wuInfo = 'missing'
    $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
    if ($wuSvc) { $wuInfo = "$($wuSvc.Status)/$($wuSvc.StartType)" }
    Write-PrefetchLog ("OpenSSH capability prefetch starting $capName from SetupComplete (wuauserv=$wuInfo). Windows Update settings are not changed.")

    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = (Get-Process -Id $PID).Path }
    $self = $MyInvocation.MyCommand.Path
    $proc = Start-Process -FilePath $psExe -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $self + '"'), '-Worker') -PassThru -WindowStyle Hidden -ErrorAction Stop
    $null = $proc.Handle

    # Bound this background download. The later first-logon and reconcile limits are unchanged.
    # The mutex stays held until containment below.
    $finished = $proc.WaitForExit(1200000)
    if (-not $finished) {
        try { $proc.Kill() } catch {}
        try { [void]$proc.WaitForExit(5000) } catch {}
        Write-PrefetchLog 'OpenSSH capability prefetch did not finish within 1200s; stopped its worker. Windows servicing is checked separately before containment.' 'WARN'
    } else {
        Write-PrefetchLog ("OpenSSH capability prefetch worker exited with code " + $proc.ExitCode + '.')
    }
} catch {
    Write-PrefetchLog ("OpenSSH capability prefetch failed: " + $_.Exception.Message) 'WARN'
} finally {
    if ($null -ne $proc) {
        try {
            if (-not $proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(5000) }
        } catch {}
    }
    if ($markerWritten -and $null -ne $mutex) {
        try {
            # Contain immediately, then wait for servicing, then contain again.
            if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)) {
                Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            }
            $settled = Wait-WinMacOSOpenSshServicing -TimeoutSec 1200
            if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)) {
                Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            }
            # This parent stopped its own worker above; clear only if servicing is idle and OpenSSH is contained.
            if ($settled -and (Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $kitRoot -PrefetchProcessesStopped)) {
                Write-PrefetchLog 'OpenSSH capability prefetch contained OpenSSH and cleared prefetch-started-not-contained.'
            } else {
                Write-PrefetchLog 'OpenSSH capability prefetch contained OpenSSH, but capability servicing is still active; prefetch-started-not-contained kept for boot or reconcile containment.' 'WARN'
            }
        } catch {
            Write-PrefetchLog ("OpenSSH capability prefetch containment failed: " + $_.Exception.Message) 'WARN'
        }
    }
    Exit-PrefetchMutex $mutex
    if ($null -ne $proc) {
        try { $proc.Dispose() } catch {}
    }
}
exit 0
