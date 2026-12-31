#Requires -Version 5.1
<#
.SYNOPSIS
    Installs and hardens Windows OpenSSH Server (key-only authentication, narrow TCP 22 firewall rule).
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories

$logName = 'openssh.log'
Write-WinMacOSLog -Message '=== Enable-OpenSSH starting ===' -LogName $logName

$capName = 'OpenSSH.Server~~~~0.0.1.0'
$cap = Get-WindowsCapability -Online -Name $capName -ErrorAction SilentlyContinue
$wasInstalled = ($cap -and $cap.State -eq 'Installed')

# Capture prior sshd startup type and firewall rule state BEFORE changing anything.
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
if ($fwBefore) {
    $fwEnabledBefore = [string]$fwBefore.Enabled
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
        sshdConfigBackup       = 'C:\Win11MacOS\backup\sshd_config.orig'
    }
    $state | Add-Member -NotePropertyName 'openSsh' -NotePropertyValue $sshSnap -Force
    Save-BackupState -State $state
    Write-WinMacOSLog -Message 'Saved prior OpenSSH service and firewall state into backup\state.json.' -LogName $logName
} else {
    Write-WinMacOSLog -Message 'Existing OpenSSH snapshot preserved.' -LogName $logName
}

if (-not $wasInstalled) {
    Write-WinMacOSLog -Message "Installing Windows capability $capName..." -LogName $logName
    Add-WindowsCapability -Online -Name $capName | Out-Null
} else {
    Write-WinMacOSLog -Message "$capName is already installed." -LogName $logName
}

$sshDir = Join-Path $env:ProgramData 'ssh'
$sshdConfig = Join-Path $sshDir 'sshd_config'
$backupSshd = 'C:\Win11MacOS\backup\sshd_config.orig'

# Start once so Windows generates default sshd_config and host keys if absent
Set-Service -Name sshd -StartupType Automatic
if ((Get-Service -Name sshd).Status -ne 'Running') {
    Start-Service -Name sshd
}

if ((Test-Path -LiteralPath $sshdConfig) -and -not (Test-Path -LiteralPath $backupSshd)) {
    Copy-Item -LiteralPath $sshdConfig -Destination $backupSshd -Force
    Write-WinMacOSLog -Message "Backed up original sshd_config to $backupSshd" -LogName $logName
}

$currentUser = $env:USERNAME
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

# Validate config before restarting sshd
$sshdExe = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
if (Test-Path -LiteralPath $sshdExe) {
    $testProc = Start-Process -FilePath $sshdExe -ArgumentList '-t' -NoNewWindow -Wait -PassThru
    if ($testProc.ExitCode -ne 0) {
        Write-WinMacOSLog -Message 'sshd -t validation failed; restoring backup config!' -Level 'ERROR' -LogName $logName
        if (Test-Path -LiteralPath $backupSshd) {
            Copy-Item -LiteralPath $backupSshd -Destination $sshdConfig -Force
        }
        throw 'sshd_config validation failed'
    }
}

Restart-Service -Name sshd

# Ensure narrow inbound firewall rule exists (never disables firewall profiles)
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
    # The OpenSSH capability install creates this rule itself with Profile Any. Narrow it to
    # Private only when the rule did not exist before the kit ran; leave a pre-existing rule alone.
    # An unknown previous state is treated as pre-existing, so the rule is left alone.
    $ruleWasPreExisting = $true
    $snapNow = Read-BackupState
    if ($snapNow -and $snapNow.PSObject.Properties['openSsh'] -and $snapNow.openSsh -and
        $snapNow.openSsh.PSObject.Properties['firewallRuleExisted']) {
        $recorded = $snapNow.openSsh.firewallRuleExisted
        if ($recorded -is [bool] -and -not $recorded) {
            $ruleWasPreExisting = $false
        }
    }
    if (-not $ruleWasPreExisting) {
        Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private
        Write-WinMacOSLog -Message 'Narrowed kit-added firewall rule OpenSSH-Server-In-TCP to Private only.' -LogName $logName
    }
}

Write-WinMacOSLog -Message '=== Enable-OpenSSH completed ===' -LogName $logName
