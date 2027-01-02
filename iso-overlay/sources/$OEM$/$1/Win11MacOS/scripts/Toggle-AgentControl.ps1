#Requires -Version 5.1
<#
.SYNOPSIS
    Status, kill-switch, token rotation, and explicit LAN opt-in toggle for AI Agent OS Control.
#>
[CmdletBinding()]
param(
    [ValidateSet('', 'Status', 'Enable', 'Disable', 'RotateToken', 'EnableLan', 'DisableLan', 'EnableShellExec', 'DisableShellExec')]
    [string]$Action = '',
    [switch]$Enable,
    [switch]$Disable,
    [switch]$EnableLan,
    [switch]$LocalhostOnly,
    [switch]$RotateToken,
    [switch]$EnableShellExec,
    [switch]$DisableShellExec
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$kitRoot = 'C:\Win11MacOS'
$scriptsDir = Join-Path $kitRoot 'scripts'
$agentRoot = Join-Path $kitRoot 'agent-control'
$venvPython = Join-Path $agentRoot 'venv\Scripts\python.exe'
$tokenFile = Join-Path $agentRoot 'secrets\token'
$configFile = Join-Path $agentRoot 'config.json'
$serverTask = 'Win11MacOS Agent Control'
$hudTask = 'Win11MacOS Agent HUD'
$lanRuleName = 'Win11MacOS-AgentControl-LAN'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
function Get-WinMacOSTokenLabelSddl {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not ('WinMacOSTokenLabel.Native' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace WinMacOSTokenLabel {
    public static class Native {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint GetNamedSecurityInfoW(
            string objectName, int objectType, uint securityInfo,
            out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl,
            out IntPtr securityDescriptor);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool ConvertSecurityDescriptorToStringSecurityDescriptorW(
            IntPtr securityDescriptor, uint revision, uint securityInfo,
            out IntPtr stringDescriptor, out uint stringLength);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern IntPtr LocalFree(IntPtr memory);

        public static string Read(string path) {
            const uint labelSecurityInformation = 0x10;
            IntPtr owner, group, dacl, sacl, descriptor;
            uint result = GetNamedSecurityInfoW(path, 1, labelSecurityInformation,
                out owner, out group, out dacl, out sacl, out descriptor);
            try {
                if (result != 0) {
                    throw new Win32Exception((int)result, "Could not read the token integrity label (Win32 error " + result + ")");
                }
                if (descriptor == IntPtr.Zero) {
                    throw new InvalidOperationException("Windows returned no security descriptor for the token");
                }
                IntPtr text = IntPtr.Zero;
                try {
                    uint length;
                    if (!ConvertSecurityDescriptorToStringSecurityDescriptorW(
                            descriptor, 1, labelSecurityInformation, out text, out length)) {
                        int error = Marshal.GetLastWin32Error();
                        throw new Win32Exception(error, "Could not convert the token integrity label to SDDL (Win32 error " + error + ")");
                    }
                    if (text == IntPtr.Zero) {
                        throw new InvalidOperationException("Windows returned no SDDL for the token");
                    }
                    return Marshal.PtrToStringUni(text);
                } finally {
                    if (text != IntPtr.Zero) { LocalFree(text); }
                }
            } finally {
                if (descriptor != IntPtr.Zero) { LocalFree(descriptor); }
            }
        }
    }
}
'@
    }
    return [string][WinMacOSTokenLabel.Native]::Read($Path)
}

function Test-WinMacOSHighIntegritySddl {
    param([AllowNull()][AllowEmptyString()][string]$Sddl)
    if ([string]::IsNullOrWhiteSpace($Sddl)) { return $false }

    # Identify sections outside parentheses; only the SACL contains mandatory labels.
    $sections = New-Object System.Collections.Generic.List[int]
    $depth = 0
    for ($i = 0; $i -lt $Sddl.Length; $i++) {
        $ch = $Sddl[$i]
        if ($ch -eq [char]'(') {
            $depth++
        } elseif ($ch -eq [char]')') {
            $depth--
            if ($depth -lt 0) { return $false }
        } elseif ($depth -eq 0 -and ($i + 1) -lt $Sddl.Length -and
                  [string]$Sddl[$i + 1] -ceq ':' -and
                  [string]$ch -cmatch '^[OGDS]$') {
            $sections.Add($i)
        }
    }
    if ($depth -ne 0 -or $sections.Count -eq 0 -or $sections[0] -ne 0) { return $false }

    $foundSacl = $false
    $labels = New-Object System.Collections.Generic.List[string]
    for ($j = 0; $j -lt $sections.Count; $j++) {
        $begin = $sections[$j]
        $end = if (($j + 1) -lt $sections.Count) { $sections[$j + 1] } else { $Sddl.Length }
        if ([string]$Sddl[$begin] -cne 'S') { continue }
        if ($foundSacl) { return $false }
        $foundSacl = $true
        $sacl = $Sddl.Substring($begin + 2, $end - $begin - 2)
        # Accept only SACL flags followed by complete, non-nested ACEs.
        $saclMatch = [regex]::Match($sacl, '^(?<flags>[A-Z]*)(?<aces>(?:\([^()]*\))*)$')
        if (-not $saclMatch.Success) { return $false }
        foreach ($ace in [regex]::Matches($saclMatch.Groups['aces'].Value, '\(([^()]*)\)')) {
            $fields = $ace.Groups[1].Value.Split([char]';')
            if ($fields[0] -ceq 'ML') {
                if ($fields.Length -ne 6) { return $false }
                if ($fields[3] -cne '' -or $fields[4] -cne '') { return $false }

                $flags = [string]$fields[1]
                if (($flags.Length % 2) -ne 0) { return $false }
                $inheritOnly = $false
                for ($f = 0; $f -lt $flags.Length; $f += 2) {
                    $flag = $flags.Substring($f, 2)
                    if ($flag -cnotin @('CI', 'OI', 'NP', 'IO', 'ID', 'SA', 'FA', 'TP', 'CR')) { return $false }
                    if ($flag -ceq 'IO') { $inheritOnly = $true }
                }

                $rights = [string]$fields[2]
                [uint32]$mask = 0
                if ($rights -cmatch '^0[xX][0-9a-fA-F]{1,8}$') {
                    $mask = [Convert]::ToUInt32($rights.Substring(2), 16)
                } else {
                    if (($rights.Length % 2) -ne 0) { return $false }
                    for ($f = 0; $f -lt $rights.Length; $f += 2) {
                        $right = $rights.Substring($f, 2)
                        switch -CaseSensitive ($right) {
                            'NW' { $mask = $mask -bor 1 }
                            'NR' { $mask = $mask -bor 2 }
                            'NX' { $mask = $mask -bor 4 }
                            default { return $false }
                        }
                    }
                }
                if (-not $inheritOnly) {
                    $sid = [string]$fields[5]
                    if (($sid -cne 'HI') -and ($sid -cne 'S-1-16-12288')) { return $false }
                    # SYSTEM_MANDATORY_LABEL_NO_WRITE_UP is bit 0.
                    if (($mask -band 1) -eq 0) { return $false }
                    $labels.Add($sid)
                }
            }
        }
    }
    if (-not $foundSacl -or $labels.Count -eq 0) { return $false }
    foreach ($label in $labels) {
        if (($label -cne 'HI') -and ($label -cne 'S-1-16-12288')) { return $false }
    }
    return $true
}

$logName = 'agent-toggle.log'

if ($Action -eq 'Enable') { $Enable = $true }
elseif ($Action -eq 'Disable') { $Disable = $true }
elseif ($Action -eq 'RotateToken') { $RotateToken = $true }
elseif ($Action -eq 'EnableLan') { $EnableLan = $true }
elseif ($Action -eq 'DisableLan') { $LocalhostOnly = $true }
elseif ($Action -eq 'EnableShellExec') { $EnableShellExec = $true }
elseif ($Action -eq 'DisableShellExec') { $DisableShellExec = $true }

function Stop-AgentTasks {
    foreach ($tn in @($hudTask, $serverTask)) {
        try { Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch {}
    }
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -and ($_.CommandLine -match 'agent_control' -or $_.CommandLine -match 'hud\.hud_app')
    } | ForEach-Object {
        $exe = [string]$_.ExecutablePath
    $created = $_.CreationDate
    Stop-WinMacOSVerifiedProcess -ProcessId $_.ProcessId -ExpectedPath $exe -ExpectedStartTime $created
    }
}

function Get-AgentToggleBlockReason {
    try {
        $reason = Get-WinMacOSAgentEnableBlockReason -Root $kitRoot
    } catch {
        $reason = "Could not verify the Agent Control virtual environment: $($_.Exception.Message)"
    }
    return [string]$reason
}

function Write-AgentToggleBlock {
    param([string]$Reason)
    $message = "Agent Control and HUD were not enabled or started: $Reason"
    try { Write-WinMacOSLog -Message $message -Level 'WARN' -LogName $logName | Out-Null } catch {}
    Write-Host $message
}

function Start-AgentTasks {
    $reason = Get-AgentToggleBlockReason
    if ($reason) {
        Write-AgentToggleBlock -Reason $reason
        return
    }
    Start-ScheduledTask -TaskName $serverTask -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-ScheduledTask -TaskName $hudTask -ErrorAction SilentlyContinue
}

if ($Disable) {
    Stop-AgentTasks
    foreach ($tn in @($serverTask, $hudTask)) {
        Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
    }
    Write-WinMacOSLog -Message 'Agent Control and HUD disabled and stopped.' -LogName $logName
    exit 0
}

if ($Enable) {
    $reason = Get-AgentToggleBlockReason
    if ($reason) {
        Write-AgentToggleBlock -Reason $reason
        return
    }
    foreach ($tn in @($serverTask, $hudTask)) {
        Enable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null
    }
    Start-AgentTasks
    Write-WinMacOSLog -Message 'Agent Control and HUD enabled and started.' -LogName $logName
    exit 0
}

if ($RotateToken) {
    if (-not (Test-Path -LiteralPath $venvPython)) {
        throw "Python venv not found at $venvPython"
    }
    $tokenBytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($tokenBytes) } finally { $rng.Dispose() }
    $newToken = [Convert]::ToBase64String($tokenBytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    if (-not $newToken -or $newToken.Trim().Length -lt 40) {
        throw 'Token generation failed'
    }
    $rotationCouldWeakenToken = $false
    try {
        # Temporarily grant modify to overwrite, then lock back to read-only with Administrators + SYSTEM only
        if (Test-Path -LiteralPath $tokenFile) {
            $global:LASTEXITCODE = 1
            & icacls.exe $tokenFile /setintegritylevel Medium | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "Could not prepare the token for rotation (icacls exit $LASTEXITCODE). Run token rotation as administrator."
            }
            $rotationCouldWeakenToken = $true
            Set-RestrictedAcl -Path $tokenFile -OwnerPermission 'F' -IncludeAdministrators -ErrorAction Stop
        }
        $rotationCouldWeakenToken = $true
        [System.IO.File]::WriteAllText($tokenFile, $newToken.Trim(), [System.Text.UTF8Encoding]::new($false))
        Set-RestrictedAcl -Path $tokenFile -OwnerPermission 'R' -IncludeAdministrators -ErrorAction Stop
        $global:LASTEXITCODE = 1
        & icacls.exe $tokenFile /setintegritylevel High | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "icacls could not set the High integrity label on the token (exit $LASTEXITCODE)"
        }
        $tokenLabelSddl = Get-WinMacOSTokenLabelSddl -Path $tokenFile
        if (-not (Test-WinMacOSHighIntegritySddl -Sddl $tokenLabelSddl)) {
            throw 'The token does not have the required High mandatory integrity label'
        }
    }
    catch {
        $tokenFailure = $_.Exception.Message
        if (-not $rotationCouldWeakenToken) {
            $originalStillHigh = $false
            try {
                $originalLabelSddl = Get-WinMacOSTokenLabelSddl -Path $tokenFile
                $originalStillHigh = Test-WinMacOSHighIntegritySddl -Sddl $originalLabelSddl
            } catch { $originalStillHigh = $false }
            if ($originalStillHigh) {
                $unchangedMessage = 'Token rotation failed: ' + $tokenFailure + '. The original token was not changed and still has a High integrity label.'
                Write-WinMacOSLog -Message $unchangedMessage -Level 'ERROR' -LogName $logName
                throw $unchangedMessage
            }
        }
        $cleanupProblems = New-Object System.Collections.Generic.List[string]
        Stop-AgentTasks
        foreach ($tn in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control')) {
            try {
                $existingTask = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
                if ($existingTask) {
                    Disable-ScheduledTask -TaskName $tn -ErrorAction Stop | Out-Null
                }
            } catch {
                $cleanupProblems.Add("could not disable task $tn : $($_.Exception.Message)")
            }
        }
        try {
            if (Test-Path -LiteralPath $tokenFile) {
                if (-not (Remove-WinMacOSSafeItem -Path $tokenFile -Root $agentRoot -FileOnly -LogName $logName -ErrorAction Stop)) {
                    throw 'token file still exists'
                }
            }
        } catch {
            $cleanupProblems.Add("could not remove token file: $($_.Exception.Message)")
        }
        $failureMessage = 'Token rotation failed because the token could not be secured: ' + $tokenFailure + '. '
        if ($cleanupProblems.Count -eq 0) {
            $failureMessage += 'The unverified token was removed and Agent Control tasks were stopped and disabled. Run Install-AgentControl.ps1 as administrator to recover.'
        } else {
            $failureMessage += 'Cleanup was incomplete: ' + ($cleanupProblems -join '; ') + '. Do not start Agent Control until the token has been removed.'
        }
        Write-WinMacOSLog -Message $failureMessage -Level 'ERROR' -LogName $logName
        throw $failureMessage
    }
    Stop-AgentTasks
    Start-AgentTasks
    Write-WinMacOSLog -Message 'Rotated 256-bit bearer token and restarted Agent Control.' -LogName $logName
    exit 0
}

if ($EnableLan) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg.lan_enabled = $true
    $cfg.host = '0.0.0.0'
    $port = if ($cfg.port) { [int]$cfg.port } else { 8765 }
    Write-WinMacOSAtomicText -Path $configFile -Content ($cfg | ConvertTo-Json -Depth 6) -ErrorAction Stop

    if (-not (Get-NetFirewallRule -Name $lanRuleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Name $lanRuleName `
            -DisplayName 'Win11 macOS Agent Control (LAN, Private only)' `
            -Enabled True `
            -Direction Inbound `
            -Protocol TCP `
            -Action Allow `
            -LocalPort $port `
            -Profile Private | Out-Null
    }
    Stop-AgentTasks
    Start-AgentTasks
    Write-WinMacOSLog -Message "Enabled LAN binding on Private profile (TCP $port)." -LogName $logName
    exit 0
}

if ($LocalhostOnly) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg.lan_enabled = $false
    $cfg.host = '127.0.0.1'
    Write-WinMacOSAtomicText -Path $configFile -Content ($cfg | ConvertTo-Json -Depth 6) -ErrorAction Stop

    Remove-NetFirewallRule -Name $lanRuleName -ErrorAction SilentlyContinue
    Stop-AgentTasks
    Start-AgentTasks
    Write-WinMacOSLog -Message 'Reverted Agent Control to 127.0.0.1 localhost-only and removed LAN firewall rule.' -LogName $logName
    exit 0
}

if ($EnableShellExec) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg | Add-Member -NotePropertyName 'shell_exec_enabled' -NotePropertyValue $true -Force
    Write-WinMacOSAtomicText -Path $configFile -Content ($cfg | ConvertTo-Json -Depth 6) -ErrorAction Stop
    Stop-AgentTasks
    Start-AgentTasks
    Write-WinMacOSLog -Message 'Enabled non-elevated shell_exec in Agent Control config.json.' -LogName $logName
    exit 0
}

if ($DisableShellExec) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfg | Add-Member -NotePropertyName 'shell_exec_enabled' -NotePropertyValue $false -Force
    Write-WinMacOSAtomicText -Path $configFile -Content ($cfg | ConvertTo-Json -Depth 6) -ErrorAction Stop
    Stop-AgentTasks
    Start-AgentTasks
    Write-WinMacOSLog -Message 'Disabled shell_exec in Agent Control config.json.' -LogName $logName
    exit 0
}

# Default: print status
$st = Get-ScheduledTask -TaskName $serverTask -ErrorAction SilentlyContinue
$ht = Get-ScheduledTask -TaskName $hudTask -ErrorAction SilentlyContinue
$lan = $false
$shellExec = $false
if (Test-Path -LiteralPath $configFile) {
    $cfg = Get-Content -LiteralPath $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $lan = [bool]$cfg.lan_enabled
    if ($cfg.PSObject.Properties['shell_exec_enabled']) {
        $shellExec = [bool]$cfg.shell_exec_enabled
    }
}
$runLevel = if ($st -and $st.Principal) { [string]$st.Principal.RunLevel } else { 'NotInstalled' }
Write-Output "Agent Control Task : $(if ($st) { $st.State } else { 'NotInstalled' })"
Write-Output "Agent HUD Task     : $(if ($ht) { $ht.State } else { 'NotInstalled' })"
Write-Output "Task Run Level     : $runLevel"
Write-Output "Bind Mode          : $(if ($lan) { 'LAN (Private profile)' } else { 'Localhost only (127.0.0.1)' })"
Write-Output "Shell Exec         : $(if ($shellExec) { 'Enabled (non-elevated opt-in)' } else { 'Disabled (default)' })"
Write-Output "Token File         : $tokenFile ($(if (Test-Path -LiteralPath $tokenFile) { 'Present' } else { 'Missing' }))"
