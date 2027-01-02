#Requires -Version 5.1
<#
.SYNOPSIS
    Installs and hardens Windows OpenSSH Server (key-only authentication, Private-only TCP 22 rule).
    Ordered so every interruption point leaves sshd Disabled and OpenSSH-Server-In-TCP off until
    hardening and sshd -t validation succeed. Supports -Reconcile for elevated boot/logon recovery.
#>
[CmdletBinding()]
param(
    [switch]$Reconcile,
    [switch]$ReconcileInstanceChild,
    [string]$TargetUser = '',
    [int]$TimeoutSec = 180
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories

$logName = 'openssh.log'
$capName = 'OpenSSH.Server~~~~0.0.1.0'

# BEGIN OpenSSH instance mutex
$script:OpenSshInstanceMutex = $null

function Exit-OpenSshInstanceMutex {
    $held = $script:OpenSshInstanceMutex
    $script:OpenSshInstanceMutex = $null
    if ($null -ne $held) {
        try { $held.ReleaseMutex() } finally { $held.Dispose() }
    }
}

function Enter-OpenSshInstanceMutex {
    param([int]$WaitMilliseconds = 0)
    $candidate = $null
    try {
        $candidate = New-WinMacOSSecureMutex -Name 'Global\Win11MacOS-OpenSSH' -ErrorAction Stop
        $abandoned = $false
        try {
            $acquired = $candidate.WaitOne($WaitMilliseconds)
        } catch {
            $cause = $_.Exception
            while ($null -ne $cause) {
                if ($cause -is [System.Threading.AbandonedMutexException]) { $abandoned = $true; break }
                $cause = $cause.InnerException
            }
            if (-not $abandoned) { throw }
            $acquired = $true
        }
        if (-not $acquired) {
            $candidate.Dispose()
            return $false
        }
        $script:OpenSshInstanceMutex = $candidate
        if ($abandoned) {
            Write-WinMacOSLog -Message 'Previous OpenSSH instance ended without releasing its mutex; checking containment before continuing.' -Level 'WARN' -LogName $logName | Out-Null
            if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) -and (Test-WinMacOSOpenSshExistingExposure -ErrorAction Stop)) {
                Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop | Out-Null
            }
        }
        return $true
    } catch {
        if ($null -ne $candidate -and $null -eq $script:OpenSshInstanceMutex) { $candidate.Dispose() }
        Exit-OpenSshInstanceMutex
        throw
    }
}

function Stop-OpenSshInstanceForBusyMutex {
    param([switch]$FailClosed, [string]$Detail = '')
    if ($FailClosed) {
        Write-Host "Could not acquire the OpenSSH mutex; OpenSSH setup will not run. $Detail"
        try {
            Write-WinMacOSLog -Message "FAIL: Could not acquire the OpenSSH mutex: $Detail" -Level 'ERROR' -LogName $logName | Out-Null
            if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) -and (Test-WinMacOSOpenSshExistingExposure -ErrorAction Stop)) {
                Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop | Out-Null
            }
        } catch {
            Write-Host "OpenSSH containment failed: $($_.Exception.Message)"
        }
        exit 1
    }
    $observed = 'unknown'
    try {
        $observed = [string](Get-WinMacOSOpenSshObservedState -KitRoot $kitRoot -ErrorAction Stop)
    } catch {
        $observed = 'unknown'
    }

    if ($observed -in @('exposed', 'unknown')) {
        # Give the active instance a bounded chance to finish, then contain under the mutex.
        try {
            $late = [bool](Enter-OpenSshInstanceMutex -WaitMilliseconds 5000)
            if ($late) {
                try {
                    $observed = [string](Get-WinMacOSOpenSshObservedState -KitRoot $kitRoot -ErrorAction Stop)
                    if ($observed -ne 'hardened' -and $observed -ne 'absent' -and $observed -ne 'disabled') {
                        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop | Out-Null
                        Write-Host 'OpenSSH contained after waiting for another instance to release its mutex.'
                        Write-WinMacOSLog -Message 'OpenSSH contained after waiting for another instance to release its mutex.' -Level 'WARN' -LogName $logName | Out-Null
                    } else {
                        Write-Host "Other OpenSSH instance released the mutex; observed OpenSSH state: $observed. No containment was performed by this instance."
                        Write-WinMacOSLog -Message "Other OpenSSH instance released the mutex; observed OpenSSH state: $observed. No containment was performed by this instance." -LogName $logName | Out-Null
                    }
                } finally {
                    Exit-OpenSshInstanceMutex
                }
                if ($ReconcileInstanceChild) { exit 75 }
                exit 0
            }
            $observed = [string](Get-WinMacOSOpenSshObservedState -KitRoot $kitRoot -ErrorAction Stop)
        } catch {
            $failure = "FAIL: OpenSSH containment could not be completed while another instance held or released the mutex. $($_.Exception.Message)"
            Write-Host $failure
            try { Write-WinMacOSLog -Message $failure -Level 'ERROR' -LogName $logName | Out-Null } catch {}
            exit 1
        }
    }

    if ($observed -in @('hardened', 'absent', 'disabled')) {
        $message = "Another Enable-OpenSSH or reconcile instance is running; exiting without changing OpenSSH. Observed OpenSSH state: $observed. No containment was performed by this instance."
        Write-Host $message
        try { Write-WinMacOSLog -Message $message -LogName $logName | Out-Null } catch {}
        if ($ReconcileInstanceChild) { exit 75 }
        exit 0
    }

    $message = "FAIL: OpenSSH state is $observed and is not hardened; another Enable-OpenSSH or reconcile instance still holds the mutex. No containment was performed by this instance."
    Write-Host $message
    try { Write-WinMacOSLog -Message $message -Level 'ERROR' -LogName $logName | Out-Null } catch {}
    exit 1
}

try {
    $openSshMutexAcquired = [bool](Enter-OpenSshInstanceMutex)
} catch {
    Stop-OpenSshInstanceForBusyMutex -FailClosed -Detail $_.Exception.Message
}
if (-not $openSshMutexAcquired) { Stop-OpenSshInstanceForBusyMutex }
# END OpenSSH instance mutex

try {
$openSshEnabled = $false
$openSshConfigValid = $false
$openSshConfigErr = ''
try {
    $kitCfg = Get-KitConfig
    if ($null -ne $kitCfg -and $kitCfg.PSObject.Properties['openSsh'] -and $null -ne $kitCfg.openSsh -and
        $kitCfg.openSsh.PSObject.Properties['enabled'] -and $null -ne $kitCfg.openSsh.enabled) {
        $rawVal = $kitCfg.openSsh.enabled
        if ($rawVal -is [bool]) {
            $openSshEnabled = [bool]$rawVal
            $openSshConfigValid = $true
        } else {
            $openSshConfigErr = "openSsh.enabled is not a boolean ('$rawVal')"
        }
    } else {
        $openSshConfigErr = 'openSsh.enabled is missing from kit.json'
    }
} catch {
    $openSshConfigErr = $_.Exception.Message
}
if (-not $openSshConfigValid) {
    Write-WinMacOSLog -Message ("FAIL: Could not read openSsh.enabled from kit.json ($openSshConfigErr); failing closed and refusing to enable OpenSSH.") -Level 'ERROR' -LogName $logName
    try {
        if (Test-WinMacOSOpenSshExistingExposure -ErrorAction Stop) {
            Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
        }
    } catch {
        Write-WinMacOSLog -Message ("OpenSSH fail-closed containment check failed: $($_.Exception.Message)") -Level 'ERROR' -LogName $logName
    }
    exit 1
}
if (-not $openSshEnabled) {
    Write-WinMacOSLog -Message 'OpenSSH Server skipped (openSsh.enabled is false in kit.json).' -LogName $logName
    if ($Reconcile) {
        Unregister-WinMacOSOpenSshReconcileTask -LogName $logName
    }
    exit 0
}

function Resolve-OpenSshTargetUser {
    param([string]$Requested)
    if ($Requested -and ($Requested -ine 'SYSTEM') -and ($Requested -notlike '*$') -and ($Requested -match '^[A-Za-z0-9._\-\\]+$')) {
        return $Requested
    }
    try {
        $snap = Read-BackupState
        if ($snap -and $snap.PSObject.Properties['openSsh'] -and $snap.openSsh -and
            $snap.openSsh.PSObject.Properties['targetUser'] -and $snap.openSsh.targetUser) {
            $saved = [string]$snap.openSsh.targetUser
            if (($saved -ine 'SYSTEM') -and ($saved -notlike '*$') -and ($saved -match '^[A-Za-z0-9._\-\\]+$')) {
                return $saved
            }
        }
    } catch {}
    if ($env:USERNAME -and ($env:USERNAME -ine 'SYSTEM') -and ($env:USERNAME -notlike '*$')) {
        return $env:USERNAME
    }
    return ''
}

if ($Reconcile) {
    Write-WinMacOSLog -Message '=== Enable-OpenSSH -Reconcile starting ===' -LogName $logName
    if (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) {
        Write-WinMacOSLog -Message 'OpenSSH hardening marker already confirmed; removing reconcile task.' -LogName $logName
        Unregister-WinMacOSOpenSshReconcileTask -LogName $logName
        exit 0
    }

    # Contain immediately whenever hardening is not confirmed, before any servicing wait.
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop

    $capNow = Get-WindowsCapability -Online -Name $capName -ErrorAction SilentlyContinue
    if (Test-WinMacOSOpenSshPrefetchMarker) {
        # Contain an interrupted prefetch. Do not start hardening while servicing is still active.
        [void](Invoke-WinMacOSOpenSshPrefetchRecovery -KitRoot $kitRoot -LogName $logName -WaitSec 180)
        if ((Test-WinMacOSOpenSshPrefetchMarker) -or (Test-WinMacOSOpenSshServicingActive)) {
            Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            Write-WinMacOSLog -Message 'Prefetch state or capability servicing is still active; OpenSSH left contained and the reconcile task kept.' -Level 'WARN' -LogName $logName
            exit 1
        }
    }
    $svcNow = Get-Service -Name sshd -ErrorAction SilentlyContinue
    $fwNow = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    $additionalNow = @(Get-WinMacOSOpenSshAdditionalFirewallRules -ErrorAction Stop)
    $presentUnhardened = (($null -ne $capNow) -and ($capNow.State -eq 'Installed')) -or ($null -ne $svcNow) -or ($null -ne $fwNow) -or ($additionalNow.Count -gt 0)
    if ($presentUnhardened) {
        Write-WinMacOSLog -Message 'OpenSSH capability/service/rule present without hardening marker; enforcing containment before re-running hardening.' -Level 'WARN' -LogName $logName
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    }

    $resolvedUser = Resolve-OpenSshTargetUser -Requested $TargetUser
    $psExe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) {
        $psExe = (Get-Process -Id $PID).Path
    }
    $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $MyInvocation.MyCommand.Path)
    if ($resolvedUser) {
        $childArgs += @('-TargetUser', $resolvedUser)
    }

    # The child takes the same mutex before doing any work.
    $childArgs += '-ReconcileInstanceChild'
    Exit-OpenSshInstanceMutex
    $reconcileProc = Start-Process -FilePath $psExe -ArgumentList $childArgs -PassThru -WindowStyle Hidden -ErrorAction Stop
    try {
        $finished = $reconcileProc.WaitForExit($TimeoutSec * 1000)
        if (-not $finished) {
            try { $reconcileProc.Kill() } catch {}
            try { [void]$reconcileProc.WaitForExit(5000) } catch {}
        }
        if ($finished -and $reconcileProc.ExitCode -eq 75) {
            Stop-OpenSshInstanceForBusyMutex
        }
        try {
            $openSshMutexAcquired = [bool](Enter-OpenSshInstanceMutex)
        } catch {
            Stop-OpenSshInstanceForBusyMutex -FailClosed -Detail $_.Exception.Message
        }
        if (-not $openSshMutexAcquired) { Stop-OpenSshInstanceForBusyMutex }

        if (-not $finished) {
            # Kill ONLY the script PID; never TrustedInstaller or DISM.
            try { $reconcileProc.Kill() } catch {}
            Write-WinMacOSLog -Message ("Reconcile run timed out after " + $TimeoutSec + "s; killed script PID " + $reconcileProc.Id + ' and re-applying containment.') -Level 'WARN' -LogName $logName
            Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            exit 1
        }
        if ($reconcileProc.ExitCode -ne 0) {
            Write-WinMacOSLog -Message ("Reconcile run exited with code " + $reconcileProc.ExitCode + '; re-applying containment.') -Level 'WARN' -LogName $logName
            Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
            exit $reconcileProc.ExitCode
        }
    } finally {
        try { $reconcileProc.Dispose() } catch {}
    }

    if (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot) {
        Unregister-WinMacOSOpenSshReconcileTask -LogName $logName
        Write-WinMacOSLog -Message '=== Enable-OpenSSH -Reconcile completed (hardening confirmed) ===' -LogName $logName
        exit 0
    } else {
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
        Write-WinMacOSLog -Message 'Reconcile child exited 0 without hardening marker; kept contained.' -Level 'ERROR' -LogName $logName
        exit 1
    }
}

Write-WinMacOSLog -Message '=== Enable-OpenSSH starting ===' -LogName $logName

$currentUser = Resolve-OpenSshTargetUser -Requested $TargetUser
if (-not $currentUser) {
    throw 'Could not determine a non-SYSTEM target user for OpenSSH AllowUsers.'
}

# Step 1: Snapshot prior OpenSSH capability, service, and firewall state BEFORE changing anything.
$cap = Get-WindowsCapability -Online -Name $capName -ErrorAction SilentlyContinue
$wasInstalled = ($cap -and $cap.State -eq 'Installed')

$priorStartup = $null
$priorServicePresent = $false
$svcBefore = Get-Service -Name sshd -ErrorAction SilentlyContinue
if ($svcBefore) {
    $priorServicePresent = $true
    $priorStartup = [string]$svcBefore.StartType
}

$fwBefore = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
$fwExisted = [bool]$fwBefore
$fwEnabledBefore = $null
$fwProfileBefore = $null
if ($fwBefore) {
    $fwEnabledBefore = [string]$fwBefore.Enabled
    $fwProfileBefore = [string]$fwBefore.Profile
}

$state = Read-BackupState
if (-not $state) {
    $state = [PSCustomObject]@{
        schemaVersion = 1
        timestamp     = (Get-Date).ToUniversalTime().ToString('o')
    }
}
$alreadySnapshotted = $state.PSObject.Properties['openSsh'] -and $null -ne $state.openSsh
if (-not $alreadySnapshotted) {
    $sshSnap = [PSCustomObject]@{
        capabilityWasInstalled = [bool]$wasInstalled
        servicePresent         = $priorServicePresent
        startupType            = $priorStartup
        firewallRuleExisted    = $fwExisted
        firewallRuleEnabled    = $fwEnabledBefore
        firewallRuleProfile    = $fwProfileBefore
        sshdConfigBackup       = 'C:\Win11MacOS\backup\sshd_config.orig'
        targetUser             = $currentUser
    }
    $state | Add-Member -NotePropertyName 'openSsh' -NotePropertyValue $sshSnap -Force
    Save-BackupState -State $state
    Write-WinMacOSLog -Message 'Saved prior OpenSSH service and firewall state into backup\state.json.' -LogName $logName
} else {
    if (-not $state.openSsh.PSObject.Properties['targetUser'] -or -not $state.openSsh.targetUser) {
        $state.openSsh | Add-Member -NotePropertyName 'targetUser' -NotePropertyValue $currentUser -Force
        Save-BackupState -State $state
    }
    Write-WinMacOSLog -Message 'Existing OpenSSH snapshot preserved.' -LogName $logName
}

# Step 2: Install the OpenSSH Server capability if absent.
if (-not $wasInstalled) {
    try {
        $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
        $wuInfo = if ($wuSvc) { "$($wuSvc.Status)/$($wuSvc.StartType)" } else { 'missing' }
        Write-WinMacOSLog -Message "Installing Windows capability $capName (wuauserv=$wuInfo)..." -LogName $logName
    } catch {
        Write-WinMacOSLog -Message "Installing Windows capability $capName..." -LogName $logName
    }
    $prefetchPending = $false
    try {
        $prefetchPending = (Test-WinMacOSOpenSshPrefetchMarker) -or (Test-WinMacOSOpenSshServicingActive)
    } catch { $prefetchPending = $true }
    if ($prefetchPending) {
        Write-WinMacOSLog -Message 'OpenSSH capability prefetch from SetupComplete left servicing or an unfinished prefetch; waiting for servicing instead of starting a second capability install.' -LogName $logName
        [void](Wait-WinMacOSOpenSshServicing -TimeoutSec 1200)
    }
    $capNow = Get-WindowsCapability -Online -Name $capName -ErrorAction SilentlyContinue
    $capState = ''
    if ($capNow) { $capState = [string]$capNow.State }
    if ($capState -eq 'Installed') {
        Write-WinMacOSLog -Message "$capName is installed; skipping a second capability install." -LogName $logName
    } elseif ($capState -eq 'InstallPending' -or $capState -eq 'UninstallPending' -or (Test-WinMacOSOpenSshServicingActive)) {
        Write-WinMacOSLog -Message "$capName servicing is still in progress (state=$capState); not starting a second capability install." -Level 'WARN' -LogName $logName
        Invoke-WinMacOSOpenSshPrefetchRecovery -KitRoot $kitRoot -LogName $logName -WaitSec 0 -ForceContain | Out-Null
        throw 'OpenSSH capability servicing is still in progress; contained and did not start a second install.'
    } else {
        Add-WindowsCapability -Online -Name $capName | Out-Null
    }
} else {
    Write-WinMacOSLog -Message "$capName is already installed." -LogName $logName
}

# Step 3: IMMEDIATELY disable OpenSSH-Server-In-TCP (Private-only if kit-added) and set sshd to Disabled and stop it.
Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop

# Step 4: Prepare %ProgramData%\ssh, generate host keys offline if absent, write hardened sshd_config, and run sshd -t.
$sshDir = Join-Path $env:ProgramData 'ssh'
$sshdConfig = Join-Path $sshDir 'sshd_config'
$backupSshd = 'C:\Win11MacOS\backup\sshd_config.orig'
$defaultSshdConfig = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd_config_default'

if (-not (Test-Path -LiteralPath $sshDir)) {
    New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
}

if ((Test-Path -LiteralPath $sshdConfig) -and -not (Test-Path -LiteralPath $backupSshd)) {
    Copy-Item -LiteralPath $sshdConfig -Destination $backupSshd -Force
    Write-WinMacOSLog -Message "Backed up original sshd_config to $backupSshd" -LogName $logName
} elseif ((Test-Path -LiteralPath $defaultSshdConfig) -and -not (Test-Path -LiteralPath $backupSshd)) {
    Copy-Item -LiteralPath $defaultSshdConfig -Destination $backupSshd -Force
    Write-WinMacOSLog -Message "Backed up default sshd_config to $backupSshd" -LogName $logName
}

# Generate host keys offline (without starting sshd or opening port 22).
$existingHostKeys = @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue)
$sshKeygenExe = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
if (($existingHostKeys.Count -eq 0) -and (Test-Path -LiteralPath $sshKeygenExe)) {
    $kgProc = Start-Process -FilePath $sshKeygenExe -ArgumentList '-A' -NoNewWindow -Wait -PassThru
    if ($kgProc.ExitCode -ne 0) {
        Write-WinMacOSLog -Message "ssh-keygen -A exited with code $($kgProc.ExitCode)." -Level 'WARN' -LogName $logName
    }
}
# Windows OpenSSH refuses its configuration when a host private key is readable by
# anyone other than SYSTEM and Administrators. Restrict each private host key before validation.
foreach ($hostKey in @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue)) {
    try {
        Assert-WinMacOSNoReparsePoint -Path $hostKey.FullName -ErrorAction Stop
        $keyAcl = New-Object System.Security.AccessControl.FileSecurity
        $keyAcl.SetAccessRuleProtection($true, $false)
        $keyAdminSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        $keySystemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $keyAcl.SetOwner($keyAdminSid)
        $keyAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($keyAdminSid, 'FullControl', 'Allow')))
        $keyAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($keySystemSid, 'FullControl', 'Allow')))
        Set-Acl -LiteralPath $hostKey.FullName -AclObject $keyAcl -ErrorAction Stop
    } catch {
        Write-WinMacOSLog -Message ("Could not restrict host key ACL on " + $hostKey.Name + ': ' + $_.Exception.Message) -Level 'WARN' -LogName $logName
    }
}
$existingHostKeys = @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue)
if ($existingHostKeys.Count -eq 0) {
    Write-WinMacOSLog -Message 'No SSH host private keys are present after ssh-keygen -A; sshd -t is expected to fail closed.' -Level 'WARN' -LogName $logName
}

$hardenedConfig = @"
# Hardened OpenSSH Server configuration (Win11 macOS-Edition)
# Admin users: place your public key in %ProgramData%\ssh\administrators_authorized_keys
# with ACL restricted to Administrators and SYSTEM.
Port 22
PubkeyAuthentication yes
PasswordAuthentication no
PermitEmptyPasswords no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowUsers $currentUser
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp sftp-server.exe

Match Group administrators
       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
"@

Write-WinMacOSAtomicText -Path $sshdConfig -Content $hardenedConfig -ErrorAction Stop

# Validate hardened config with sshd -t BEFORE enabling service or firewall rule.
$sshdExe = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
if (-not (Test-Path -LiteralPath $sshdExe)) {
    Write-WinMacOSLog -Message "sshd.exe not found at $sshdExe; keeping sshd Disabled and firewall rule off." -Level 'ERROR' -LogName $logName
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    throw 'sshd.exe not found; cannot validate sshd_config'
}
$sshdTestTemp = [System.IO.Path]::GetTempPath()
if (-not (Test-Path -LiteralPath $sshdTestTemp)) { New-Item -ItemType Directory -Path $sshdTestTemp -Force | Out-Null }
$sshdTestOut = Join-Path $sshdTestTemp ('winmacos-sshd-t-' + [guid]::NewGuid().ToString('N') + '.out')
$sshdTestErr = $sshdTestOut + '.err'
$sshdTestText = ''
$sshdTestFinished = $false
try {
    try {
        $testProc = Start-Process -FilePath $sshdExe -ArgumentList @('-t', '-f', $sshdConfig) -NoNewWindow -PassThru -RedirectStandardOutput $sshdTestOut -RedirectStandardError $sshdTestErr
        # Cache the handle so Windows PowerShell 5.1 can report the exit code after the process ends.
        if ($testProc -is [System.Diagnostics.Process]) { try { $null = $testProc.Handle } catch {} }
        $sshdTestFinished = $true
        if ($testProc.PSObject.Methods['WaitForExit']) { $sshdTestFinished = $testProc.WaitForExit(60000) }
        if (-not $sshdTestFinished) {
            try { $testProc.Kill() } catch {}
            Write-WinMacOSLog -Message 'sshd -t did not finish within 60s; keeping sshd Disabled and firewall rule off.' -Level 'ERROR' -LogName $logName
        }
        if ($testProc.PSObject.Methods['WaitForExit']) {
            $sshdTestExited = $false
            try { $sshdTestExited = [bool]$testProc.WaitForExit(10000) } catch {}
            if (-not $sshdTestExited) {
                $sshdTestFinished = $false
                try { Write-WinMacOSLog -Message 'sshd -t did not exit within 10s after stopping or waiting; keeping sshd Disabled and firewall rule off.' -Level 'ERROR' -LogName $logName } catch {}
            }
        }
    } finally {
        foreach ($f in @($sshdTestOut, $sshdTestErr)) {
            try { if (Test-Path -LiteralPath $f) { $sshdTestText += [System.IO.File]::ReadAllText($f) } } catch {}
            finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
    }
} catch {
    $sshdStartError = $_.Exception.Message
    try { Write-WinMacOSLog -Message ("Could not run sshd -t validation: $sshdStartError; keeping sshd Disabled and firewall rule off.") -Level 'ERROR' -LogName $logName } catch {}
    try {
        if (Test-Path -LiteralPath $backupSshd) {
            Copy-Item -LiteralPath $backupSshd -Destination $sshdConfig -Force -ErrorAction Stop
        }
    } finally {
        Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    }
    throw "sshd_config validation failed: $sshdStartError"
}
$sshdTestText = (($sshdTestText -split "`r?`n") | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() }) -join ' | '
if ($sshdTestText.Length -gt 600) { $sshdTestText = $sshdTestText.Substring(0, 600) }
$hostKeyCount = @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue).Count
if (-not $sshdTestFinished -or $null -eq $testProc.ExitCode -or $testProc.ExitCode -ne 0) {
    Write-WinMacOSLog -Message ("sshd -t validation failed (exit " + $testProc.ExitCode + ", host private keys present: " + $hostKeyCount + "); sshd output: " + $(if ($sshdTestText) { $sshdTestText } else { '(none)' }) + '; keeping sshd Disabled and firewall rule off.') -Level 'ERROR' -LogName $logName
    if (Test-Path -LiteralPath $backupSshd) {
        Copy-Item -LiteralPath $backupSshd -Destination $sshdConfig -Force
    }
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    throw 'sshd_config validation failed'
}

# Step 5: Set administrators_authorized_keys ACL per Microsoft documentation (Administrators and SYSTEM only).
$adminAuthKeys = Join-Path $sshDir 'administrators_authorized_keys'
Assert-WinMacOSNoReparsePoint -Path $sshDir -ErrorAction Stop
if (-not (Test-Path -LiteralPath $adminAuthKeys)) {
    Write-WinMacOSAtomicText -Path $adminAuthKeys -Content '' -ErrorAction Stop
} else {
    Assert-WinMacOSNoReparsePoint -Path $adminAuthKeys -ErrorAction Stop
}
$authAcl = New-Object System.Security.AccessControl.FileSecurity
$authAcl.SetAccessRuleProtection($true, $false)
$adminSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
$systemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
$authAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, 'FullControl', 'Allow')))
$authAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, 'FullControl', 'Allow')))
Set-Acl -LiteralPath $adminAuthKeys -AclObject $authAcl -ErrorAction Stop
Write-WinMacOSLog -Message 'Set administrators_authorized_keys ACL to Administrators and SYSTEM only (inheritance disabled).' -LogName $logName

# Step 6: Only after hardening and ACLs succeed, enable the Private-only rule, set sshd to Automatic, and start it.
$fwRule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
if (-not $fwRule) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' `
        -DisplayName 'OpenSSH SSH Server (sshd)' `
        -Enabled True `
        -Direction Inbound `
        -Protocol TCP `
        -Action Allow `
        -LocalPort 22 `
        -Profile Private | Out-Null
    Write-WinMacOSLog -Message 'Created narrow firewall rule OpenSSH-Server-In-TCP (TCP 22, Private only).' -LogName $logName
} else {
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private -Enabled True -ErrorAction Stop
    Write-WinMacOSLog -Message 'Enabled firewall rule OpenSSH-Server-In-TCP with Private-only scope.' -LogName $logName
}

Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
Start-Service -Name sshd -ErrorAction Stop

# Step 7: Write hardening-confirmed marker through safe handle-based write and remove any reconcile task.
$markerContent = "status=hardened`nconfirmed-at=" + (Get-Date).ToUniversalTime().ToString('o') + "`nuser=" + $currentUser + "`n"
Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'state' -FileName 'openssh-hardened.marker' -Content $markerContent -ErrorAction Stop
if (-not (Test-WinMacOSOpenSshHardened -KitRoot $kitRoot)) {
    Invoke-WinMacOSOpenSshContainment -KitRoot $kitRoot -LogName $logName -ErrorAction Stop
    throw 'OpenSSH hardening could not be confirmed; contained and kept the reconcile task.'
}
Unregister-WinMacOSOpenSshReconcileTask -LogName $logName

Write-WinMacOSLog -Message '=== Enable-OpenSSH completed ===' -LogName $logName
if (Test-WinMacOSOpenSshPrefetchMarker) {
    [void](Clear-WinMacOSOpenSshPrefetchMarkerIfSafe -KitRoot $kitRoot)
}
} finally {
    Exit-OpenSshInstanceMutex
}
