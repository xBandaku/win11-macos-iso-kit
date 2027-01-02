#Requires -Version 5.1
<#
.SYNOPSIS
    Installs the AI Agent OS Control Python 3.12 venv, 256-bit ACL-locked bearer token, and interactive Scheduled Tasks (server + HUD).
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:PYTHONDONTWRITEBYTECODE = '1'

$kitRoot = 'C:\Win11MacOS'
[AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', $null)
$scriptsDir = Join-Path $kitRoot 'scripts'
$agentRoot = Join-Path $kitRoot 'agent-control'
$venvDir = Join-Path $agentRoot 'venv'
$secretsDir = Join-Path $agentRoot 'secrets'
$tokenFile = Join-Path $secretsDir 'token'
$configFile = Join-Path $agentRoot 'config.json'
$defaultConfig = Join-Path $agentRoot 'config.default.json'

Import-Module (Join-Path $scriptsDir 'lib\Common.psm1') -Force
Initialize-WinMacOSDirectories
Update-SessionPath | Out-Null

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

$logName = 'agent-install.log'
Write-WinMacOSLog -Message '=== Install-AgentControl starting ===' -LogName $logName

# 1. Locate Python 3.12 and recreate the venv so every installed package is freshly verified.
$venvPython = Join-Path $venvDir 'Scripts\python.exe'
$venvPythonw = Join-Path $venvDir 'Scripts\pythonw.exe'

function Get-WinMacOSVenvEntryState {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $attributes = [System.IO.File]::GetAttributes($Path)
    }
    catch {
        $ex = $_.Exception
        while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
        if ($ex -is [System.IO.FileNotFoundException] -or $ex -is [System.IO.DirectoryNotFoundException]) {
            return 'Missing'
        }
        throw "Could not inspect $($Path): $($ex.Message)"
    }
    if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'Link' }
    return 'Present'
}

function Test-WinMacOSExecutableInVenv {
    param([AllowEmptyString()][AllowNull()][string]$ExecutablePath)
    if ([string]::IsNullOrWhiteSpace($ExecutablePath)) { return $false }
    $candidate = $ExecutablePath
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        if ($candidate -notmatch '^(?:[A-Za-z]:[\\/]|\\\\)') { return $false }
    }
    try {
        if (-not [System.IO.Path]::IsPathRooted($candidate)) { return $false }
        $full = [System.IO.Path]::GetFullPath($candidate)
        $rootFull = [System.IO.Path]::GetFullPath($venvDir).TrimEnd([char[]]@('\', '/'))
    }
    catch {
        return $false
    }
    return $full.StartsWith($rootFull + [string][System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-WinMacOSInstallTasks {
    foreach ($task in @(Get-ScheduledTask -ErrorAction Stop)) {
        if ($task.TaskName -in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control')) {
            $task
        }
        elseif ($task.TaskName -eq 'Win11MacOS Hot Corners' -and $task.TaskPath -eq '\') {
            foreach ($action in @($task.Actions)) {
                if ($null -ne $action -and $null -ne $action.PSObject.Properties['Execute']) {
                    $execute = [string]$action.Execute
                    if ($execute.Length -ge 2 -and $execute.StartsWith('"') -and $execute.EndsWith('"')) {
                        $execute = $execute.Substring(1, $execute.Length - 2)
                    }
                    if (Test-WinMacOSExecutableInVenv -ExecutablePath $execute) {
                        $task
                        break
                    }
                }
            }
        }
    }
}

function Disable-WinMacOSInstallTask {
    param([Parameter(Mandatory = $true)]$Task)
    Disable-ScheduledTask -TaskName $Task.TaskName -TaskPath $Task.TaskPath -ErrorAction Stop | Out-Null
    $check = Get-ScheduledTask -TaskName $Task.TaskName -TaskPath $Task.TaskPath -ErrorAction Stop
    if (-not $check -or [string]$check.State -ne 'Disabled') {
        throw "Scheduled task '$($Task.TaskName)' could not be disabled"
    }
}

function Save-WinMacOSInstallHotCorners {
    $statePath = Join-Path $agentRoot 'install-hotcorners-state.txt'
    $rootState = Get-WinMacOSVenvEntryState -Path $agentRoot
    $stateKind = Get-WinMacOSVenvEntryState -Path $statePath
    if ($rootState -eq 'Link' -or $stateKind -eq 'Link') {
        throw "Refusing linked path while checking hot corners installation state: $statePath"
    }
    $saved = ''
    if ($stateKind -eq 'Present') {
        $saved = [System.IO.File]::ReadAllText($statePath).Trim()
        if ($saved -notin @('disabled', 'enabled', 'running')) {
            throw "Invalid hot corners installation state: $statePath"
        }
    }
    $hot = @(Get-WinMacOSInstallTasks | Where-Object { $_.TaskName -eq 'Win11MacOS Hot Corners' })
    if ($hot.Count -eq 0) {
        $script:restoreHotCornersAfterInstall = $false
        $script:restartHotCornersAfterInstall = $false
        return
    }
    if (-not $saved) {
        if ([string]$hot[0].State -eq 'Disabled') { $saved = 'disabled' }
        elseif ([string]$hot[0].State -in @('Running', 'Queued')) { $saved = 'running' }
        else { $saved = 'enabled' }
        # Remember the original state across failed installations and retries.
        $stream = New-Object System.IO.FileStream($statePath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $bytes = [System.Text.Encoding]::ASCII.GetBytes($saved)
            $stream.Write($bytes, 0, $bytes.Length)
        }
        finally { $stream.Dispose() }
    }
    $script:restoreHotCornersAfterInstall = ($saved -ne 'disabled')
    $script:restartHotCornersAfterInstall = ($saved -eq 'running')
}

function Assert-WinMacOSPythonTrustedLocation {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Description
    )
    $full = [System.IO.Path]::GetFullPath($Path)
    $userRoots = @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:TEMP, $env:TMP)
    $prefixMatches = $false
    foreach ($userRoot in $userRoots) {
        if (-not [string]::IsNullOrWhiteSpace([string]$userRoot)) {
            $normalized = [System.IO.Path]::GetFullPath([string]$userRoot).TrimEnd([char[]]@('\', '/'))
            if ($full.Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase) -or
                $full.StartsWith($normalized + [string][System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
                $prefixMatches = $true
            }
        }
    }
    if ($prefixMatches -or $full -match '(?i)[\\/]Users[\\/]') {
        throw "$Description is a user-scope or user-writable Python path and was refused: $full. Install machine-wide Python 3.12.10 and rerun Install-AgentControl.ps1 as administrator."
    }

    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $targets = @($full)
        if ([System.IO.File]::Exists($full)) {
            $targets += [System.IO.Path]::GetDirectoryName($full)
        }
        $trusted = @(
            'S-1-5-18', 'S-1-5-32-544',
            'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
        )
        # Write, delete, change permissions, take ownership, and generic write/all.
        [long]$writeMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x40000000 -bor 0x10000000
        foreach ($target in $targets) {
            $attributes = [System.IO.File]::GetAttributes($target)
            if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "$Description uses a linked Python path and was refused: $target"
            }
            $acl = Get-Acl -LiteralPath $target -ErrorAction Stop
            $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if ($owner -notin $trusted) {
                throw "$Description Python path is not owned by Administrators, SYSTEM, or TrustedInstaller and was refused: $target (owner $owner)"
            }
            foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
                if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
                if (([int]$rule.PropagationFlags -band [int][System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
                $sid = [string]$rule.IdentityReference.Value
                [long]$rights = [int64]$rule.FileSystemRights
                if ($rights -lt 0) { $rights += [long]4294967296 }
                if ($sid -notin $trusted -and (($rights -band $writeMask) -ne 0)) {
                    throw "$Description Python path is writable by a non-administrator and was refused: $target (SID $sid)"
                }
            }
        }
    }
}

function Set-WinMacOSAgentInstallMarker {
    if ((Get-WinMacOSVenvEntryState -Path $kitRoot) -eq 'Link' -or
        (Get-WinMacOSVenvEntryState -Path $agentRoot) -ne 'Present') {
        throw "Cannot create a protected installation marker because the kit or agent-control directory is missing or linked: $agentRoot"
    }
    $marker = Join-Path $agentRoot 'install-failed'
    $kind = Get-WinMacOSVenvEntryState -Path $marker
    if ($kind -eq 'Link') { throw "Refusing linked installation marker: $marker" }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $windowsPrincipal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        if (-not ($windowsPrincipal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) -or
                  $identity.User.Value -eq 'S-1-5-18')) {
            # A user could create an unprotected marker; still block toggles, but refuse to install.
            $unprotected = $true
        } else {
            $unprotected = $false
        }
    } else {
        $unprotected = $false
    }

    if ($kind -eq 'Missing') {
        $stream = [System.IO.File]::Open($marker, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $bytes = [System.Text.Encoding]::ASCII.GetBytes("Agent Control installation has not completed successfully." + [char]10)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally {
            $stream.Dispose()
        }
    }
    if ($unprotected) {
        throw 'Install-AgentControl.ps1 must run as administrator to create an administrator-owned installation marker.'
    }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $admin = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $users = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $acl.SetOwner($admin)
        foreach ($allowed in @($admin, $system)) {
            [void]$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $allowed, [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow)))
        }
        [void]$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            $users, [System.Security.AccessControl.FileSystemRights]::Read,
            [System.Security.AccessControl.AccessControlType]::Allow)))
        Set-Acl -LiteralPath $marker -AclObject $acl -ErrorAction Stop
        $actualAcl = Get-Acl -LiteralPath $marker -ErrorAction Stop
        if ($actualAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') {
            throw "Installation marker is not owned by Administrators: $marker"
        }
    }
}

function Assert-WinMacOSPythonVersion {
    param(
        [Parameter(Mandatory = $true)][string]$Executable,
        [AllowEmptyCollection()][AllowEmptyString()][string[]]$LauncherArguments = @(),
        [Parameter(Mandatory = $true)][string]$Description,
        [switch]$Bounded
    )
    # The venv executable is checked through the base interpreter it redirects to.
    if (-not (Test-WinMacOSExecutableInVenv -ExecutablePath $Executable)) {
        Assert-WinMacOSPythonTrustedLocation -Path $Executable -Description $Description
    }
    $global:LASTEXITCODE = 1
    if ($Bounded) {
        $probe = Invoke-WinMacOSBoundedPythonProbe -Executable $Executable -Arguments (@($LauncherArguments | Where-Object { $_ -ne '' }) + @('-I', '-c', 'import sys;print(sys.version_info[:2])')) -Description "$Description (version)"
        $reported = @($probe.Output)
        $probeExit = $probe.ExitCode
    } else {
        $reported = @(& $Executable @LauncherArguments -I -c 'import sys;print(sys.version_info[:2])')
        $probeExit = $LASTEXITCODE
    }
    if ($probeExit -ne 0) {
        throw "$Description Python version check failed (exit code $probeExit): $Executable"
    }
    if ($reported.Count -ne 1 -or ([string]$reported[0]).Trim() -cne '(3, 12)') {
        $actual = ($reported | ForEach-Object { [string]$_ }) -join ' '
        throw "$Description must be Python 3.12; reported '$actual': $Executable"
    }

    $global:LASTEXITCODE = 1
    if ($Bounded) {
        $probe = Invoke-WinMacOSBoundedPythonProbe -Executable $Executable -Arguments (@($LauncherArguments | Where-Object { $_ -ne '' }) + @('-I', '-c', 'import sys;print(sys.version.split()[0]);print(sys._base_executable);print(sys.base_prefix)')) -Description "$Description (base interpreter)"
        $details = @($probe.Output)
        $detailsExit = $probe.ExitCode
    } else {
        $details = @(& $Executable @LauncherArguments -I -c 'import sys;print(sys.version.split()[0]);print(sys._base_executable);print(sys.base_prefix)')
        $detailsExit = $LASTEXITCODE
    }
    if ($detailsExit -ne 0 -or $details.Count -ne 3) {
        throw "$Description could not report its Python patch version and base interpreter: $Executable"
    }
    $patchVersion = ([string]$details[0]).Trim()
    if ($patchVersion -notmatch '^3\.12\.\d+(?:[abrc]+\d*)?$') {
        throw "$Description reported an invalid Python 3.12 patch version '$patchVersion': $Executable"
    }
    Assert-WinMacOSPythonTrustedLocation -Path ([string]$details[1]) -Description $Description
    Assert-WinMacOSPythonTrustedLocation -Path ([string]$details[2]) -Description $Description
    if ($patchVersion -ne '3.12.10') {
        $warningKey = $Description + '|' + $Executable + '|' + $patchVersion
        if (-not $script:pythonVersionWarnings.ContainsKey($warningKey)) {
            $script:pythonVersionWarnings[$warningKey] = $true
            Write-WinMacOSLog -Message "$Description uses Python $patchVersion; expected 3.12.10. Accepting this compatible Python 3.12 interpreter: $Executable" -Level 'WARN' -LogName $logName | Out-Null
        }
    }
}

function Get-WinMacOSInstallPython {
    return Get-WinMacOSMachinePython -LogName $logName
}

function Get-WinMacOSVenvProcesses {
    foreach ($process in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
        if ([int]$process.ProcessId -ne $PID -and
            (Test-WinMacOSExecutableInVenv -ExecutablePath ([string]$process.ExecutablePath))) {
            $process
        }
    }
}

function Stop-WinMacOSVenvProcesses {
    foreach ($process in @(Get-WinMacOSVenvProcesses)) {
        $processId = [int]$process.ProcessId
        $live = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { [int]$_.ProcessId -eq $processId })
        if ($live.Count -eq 0) { continue }
        $originalPath = [System.IO.Path]::GetFullPath([string]$process.ExecutablePath)
        $liveRaw = [string]$live[0].ExecutablePath
        if (-not (Test-WinMacOSExecutableInVenv -ExecutablePath $liveRaw) -or
            -not [string]::Equals($originalPath, [System.IO.Path]::GetFullPath($liveRaw), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Process $processId changed or could not be verified before stopping; refusing to stop it"
        }
        $originalTime = $process.PSObject.Properties['CreationDate']
        $liveTime = $live[0].PSObject.Properties['CreationDate']
        if ($null -ne $originalTime -and $null -ne $liveTime -and
            $null -ne $originalTime.Value -and $originalTime.Value -ne $liveTime.Value) {
            throw "Process $processId was replaced before stopping; refusing to stop it"
        }
        $running = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if (-not $running) { continue }
        $runningPath = [string]$running.Path
        if (-not (Test-WinMacOSExecutableInVenv -ExecutablePath $runningPath) -or
            -not [string]::Equals($originalPath, [System.IO.Path]::GetFullPath($runningPath), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Process $processId executable could not be verified; refusing to stop it"
        }
        try { $null = $running.Handle } catch {}
        $started = $null
        try { $started = $running.StartTime } catch {}
        if ($null -ne $originalTime -and $null -ne $originalTime.Value -and $null -ne $started) {
            try {
                if ([math]::Abs(($started - [datetime]$originalTime.Value).TotalSeconds) -gt 2) {
                    throw "Process $processId start time changed before stopping; refusing to stop it"
                }
            } catch [System.Management.Automation.RuntimeException] {
                throw
            } catch {}
        }
        try {
            if ($running.PSObject.Methods['Kill']) {
                if (-not $running.HasExited) { $running.Kill() }
            } else {
                Stop-Process -InputObject $running -Force -ErrorAction SilentlyContinue
            }
        } catch {}
        try { [void]$running.WaitForExit(5000) } catch {}
        if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
            Wait-Process -Id $processId -Timeout 10 -ErrorAction SilentlyContinue
        }
        if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
            throw "Could not stop process $processId using $venvDir"
        }
    }
    if (@(Get-WinMacOSVenvProcesses).Count -gt 0) {
        throw "Processes are still running from $venvDir"
    }
}

$script:restoreHotCornersAfterInstall = $false
$script:restartHotCornersAfterInstall = $false

function Get-WinMacOSAgentInstallStopFailures {
    $failures = @()
    try {
        Save-WinMacOSInstallHotCorners
    }
    catch {
        $failures += "Could not save hot corners state: $($_.Exception.Message)"
    }
    $disabled = @()
    $tasks = @()
    try {
        $tasks = @(Get-WinMacOSInstallTasks)
    }
    catch {
        $failures += "Could not enumerate scheduled tasks: $($_.Exception.Message)"
        foreach ($name in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control')) {
            $existing = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
            if ($existing) { $tasks += $existing }
        }
    }
    foreach ($task in $tasks) {
        $name = [string]$task.TaskName
        try {
            Disable-WinMacOSInstallTask -Task $task
            $disabled += "'$name'"
        }
        catch {
            $failures += "Could not disable task '$name': $($_.Exception.Message)"
        }
        try {
            Stop-ScheduledTask -TaskName $name -TaskPath $task.TaskPath -ErrorAction Stop | Out-Null
        }
        catch {
            $failures += "Could not stop task '$name': $($_.Exception.Message)"
        }
    }
    if ($failures.Count -eq 0) {
        if ($disabled.Count -gt 0) {
            $summary = 'Related scheduled tasks remain disabled: ' + ($disabled -join ', ') + '. Rerun Install-AgentControl.ps1 to recover.'
        }
        else {
            $summary = 'No related scheduled tasks were enabled.'
        }
        Write-Output -InputObject $summary -NoEnumerate
    }
    else {
        Write-Output -InputObject ('WARNING: task cleanup was incomplete. ' + ($failures -join ' ')) -NoEnumerate
    }
}

function Assert-WinMacOSAgentVenvNotLinked {
    # Includes dangling links, which Test-Path does not report.
    foreach ($checkedPath in @($agentRoot, $venvDir)) {
        if ((Get-WinMacOSVenvEntryState -Path $checkedPath) -eq 'Link') {
            throw "Refusing to recreate the virtual environment because this path is a link or junction: $checkedPath"
        }
    }
}

function Reset-WinMacOSAgentVenv {
    [OutputType([bool])]
    param()
    $restartHotCorners = $false
    try {
        Assert-WinMacOSAgentVenvNotLinked

        $basePython = Get-WinMacOSInstallPython
        $launcherArguments = [string[]]$basePython.Arguments
        Assert-WinMacOSPythonVersion -Executable $basePython.Executable -LauncherArguments $launcherArguments -Description $basePython.Description
        Save-WinMacOSInstallHotCorners
        $restartHotCorners = [bool]$script:restartHotCornersAfterInstall
        $stopTasks = @(Get-WinMacOSInstallTasks)
        # Disable every related task before stopping any of them.
        foreach ($task in $stopTasks) {
            Disable-WinMacOSInstallTask -Task $task
        }
        foreach ($task in $stopTasks) {
            Stop-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction Stop | Out-Null
        }
        Stop-WinMacOSVenvProcesses

        Assert-WinMacOSAgentVenvNotLinked
        $removed = Remove-WinMacOSSafeItem -Path $venvDir -Root $agentRoot -LogName $logName -ErrorAction Stop
        if (-not $removed -or (Get-WinMacOSVenvEntryState -Path $venvDir) -ne 'Missing') {
            throw "Virtual environment still exists after safe deletion: $venvDir"
        }
        Assert-WinMacOSAgentVenvNotLinked

        $global:LASTEXITCODE = 1
        & $basePython.Executable -I -m venv $venvDir | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "Creating the virtual environment failed (exit code $LASTEXITCODE)"
        }
        Assert-WinMacOSAgentVenvNotLinked
        if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
            throw "Virtual environment Python is missing after creation: $venvPython"
        }
        Assert-WinMacOSKitAcl -LogName $logName
        Assert-WinMacOSPythonVersion -Executable $venvPython -Description 'Created virtual environment'
        Write-WinMacOSLog -Message "Created fresh Python venv at $venvDir" -LogName $logName | Out-Null
    }
    catch {
        $message = 'Agent Control installation failed while recreating its virtual environment: ' + $_.Exception.Message + '. Installation stopped before installing packages or registering and starting tasks.'
        $stopFailures = Get-WinMacOSAgentInstallStopFailures
        if ($stopFailures) { $message += ' ' + $stopFailures }
        Write-WinMacOSLog -Message $message -Level 'ERROR' -LogName $logName | Out-Null
        throw $message
    }
    return $restartHotCorners
}

$script:pythonVersionWarnings = @{}
# Lock the kit before the marker or venv exists, then select and validate HKLM Python before any execution.
try {
    Protect-WinMacOSKitAcl -LogName $logName
    Remove-WinMacOSAgentBytecodeCache -LogName $logName
    Assert-WinMacOSAgentSourceIntegrity -LogName $logName
    $script:selectedMachinePython = Get-WinMacOSMachinePython -LogName $logName
}
catch {
    $preflightFailure = 'Agent Control installation failed before the install-failed marker: ' + $_.Exception.Message
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    if ($stopFailures) { $preflightFailure += ' ' + $stopFailures }
    Write-WinMacOSLog -Message $preflightFailure -Level 'ERROR' -LogName $logName | Out-Null
    throw $preflightFailure
}

# The marker persists after any failure or interruption and is removed only after full success.
try {
    Remove-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot
    Set-WinMacOSAgentInstallMarker
}
catch {
    $markerFailure = 'Agent Control installation failed: could not create the protected install-failed marker: ' + $_.Exception.Message
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    if ($stopFailures) { $markerFailure += ' ' + $stopFailures }
    Write-WinMacOSLog -Message $markerFailure -Level 'ERROR' -LogName $logName | Out-Null
    throw $markerFailure
}

try {
# Preserve a working environment if required prerequisites are unavailable.

try {
    foreach ($requiredLock in @('pip.lock', 'build-requirements.lock', 'requirements.lock')) {
        $requiredLockPath = Join-Path $agentRoot $requiredLock
        if (-not (Test-Path -LiteralPath $requiredLockPath -PathType Leaf)) {
            throw "Required hash lock file is missing: $requiredLockPath"
        }
    }
    $selectedPython = Get-WinMacOSInstallPython
    Assert-WinMacOSPythonVersion -Executable $selectedPython.Executable -LauncherArguments ([string[]]$selectedPython.Arguments) -Description $selectedPython.Description
}
catch {
    $prerequisiteFailure = 'Agent Control installation failed: ' + $_.Exception.Message
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    if ($stopFailures) { $prerequisiteFailure += ' ' + $stopFailures }
    Write-WinMacOSLog -Message $prerequisiteFailure -Level 'ERROR' -LogName $logName | Out-Null
    throw $prerequisiteFailure
}

$restartHotCorners = Reset-WinMacOSAgentVenv

$reqFile = Join-Path $agentRoot 'requirements.lock'
$pipLockFile = Join-Path $agentRoot 'pip.lock'
$buildLockFile = Join-Path $agentRoot 'build-requirements.lock'

function Stop-WinMacOSPipProcessTree {
    param([Parameter(Mandatory = $true)][object]$Process)
    # Kill only the child held since launch and its descendants (for example sdist build subprocesses).
    # Do not look the process up again by PID, which Windows can reuse after the child exits.
    $alreadyExited = $false
    try { $alreadyExited = [bool]$Process.HasExited } catch {}
    try {
        if (-not $alreadyExited) {
            $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
            if (Test-Path -LiteralPath $taskkill) {
                & $taskkill /PID $Process.Id /T /F 2>&1 | Out-Null
            }
        }
    } finally {
        try {
            if (-not $Process.HasExited) { $Process.Kill() }
        } catch {}
    }
}

function Write-WinMacOSPipLog {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    try {
        $logDir = Join-Path $kitRoot 'logs'
        if (-not (Test-Path -LiteralPath $logDir)) { return }
        Assert-WinMacOSNoReparsePoint -Path $logDir -ErrorAction Stop
        $pipLog = Join-Path $logDir 'agent-control-pip.log'
        if (Test-Path -LiteralPath $pipLog) { Assert-WinMacOSNoReparsePoint -Path $pipLog -ErrorAction Stop }
        Write-WinMacOSHandleRelativeText -Directory $kitRoot -CreateChildDirectory 'logs' -FileName 'agent-control-pip.log' -Content $Text -Append -ErrorAction Stop
    } catch {}
}

function Invoke-WinMacOSBoundedPythonProbe {
    param(
        [Parameter(Mandatory = $true)][string]$Executable,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Description
    )
    $probeTimeoutSec = 60
    $probeOut = $null
    $probeErr = $null
    $probeProc = $null
    $probeFailure = $null
    $probeCode = $null
    $probeLines = @()
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    try {
        $probeTemp = [System.IO.Path]::GetTempPath()
        if (-not (Test-Path -LiteralPath $probeTemp)) { New-Item -ItemType Directory -Path $probeTemp -Force | Out-Null }
        $probeOut = Join-Path $probeTemp ('winmacos-python-probe-' + [guid]::NewGuid().ToString('N') + '.out')
        $probeErr = $probeOut + '.err'
        $probeQuoted = foreach ($arg in $Arguments) {
            if ($arg -match '[\s"]') { '"' + ($arg -replace '"', '\"') + '"' } else { $arg }
        }
        Write-WinMacOSPipLog -Text ("[$stamp] START $Description : $Executable $($probeQuoted -join ' ')" + [char]10)
        $probeProc = Start-Process -FilePath $Executable -ArgumentList ($probeQuoted -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $probeOut -RedirectStandardError $probeErr -ErrorAction Stop
        # Windows PowerShell 5.1 returns a null ExitCode unless the handle is cached before exit.
        if ($probeProc -is [System.Diagnostics.Process]) { try { $null = $probeProc.Handle } catch {} }
        if (-not $probeProc.WaitForExit($probeTimeoutSec * 1000)) {
            Stop-WinMacOSPipProcessTree -Process $probeProc
            try { [void]$probeProc.WaitForExit(10000) } catch {}
            $probeFailure = "timed out after $probeTimeoutSec s; killed Python probe process tree PID $($probeProc.Id)"
        } else {
            $probeProc.WaitForExit()
            $probeCode = $probeProc.ExitCode
            if ($null -eq $probeCode) { $probeFailure = 'exit code unavailable' }
        }
    }
    catch {
        $probeFailure = $_.Exception.Message
        if ($null -ne $probeProc) {
            try { if (-not $probeProc.HasExited) { Stop-WinMacOSPipProcessTree -Process $probeProc } } catch {}
        }
    }
    finally {
        $probeText = ''
        $probeErrors = ''
        try { if ($probeOut -and (Test-Path -LiteralPath $probeOut)) { $probeText = [System.IO.File]::ReadAllText($probeOut) } } catch {}
        finally { if ($probeOut) { Remove-Item -LiteralPath $probeOut -Force -ErrorAction SilentlyContinue } }
        try { if ($probeErr -and (Test-Path -LiteralPath $probeErr)) { $probeErrors = [System.IO.File]::ReadAllText($probeErr) } } catch {}
        finally { if ($probeErr) { Remove-Item -LiteralPath $probeErr -Force -ErrorAction SilentlyContinue } }
        Write-WinMacOSPipLog -Text ("--- $Description stdout ---" + [char]10 + $probeText + [char]10 + "--- $Description stderr ---" + [char]10 + $probeErrors + [char]10)
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $probeResult = "exit code $probeCode"
        if ($probeFailure) { $probeResult = $probeFailure }
        Write-WinMacOSPipLog -Text ("[$stamp] END $Description : $probeResult" + [char]10)
    }
    if ($probeFailure) { throw "$Description Python version check failed ($probeFailure)" }
    if ($probeText.Length -gt 0) {
        $probeList = New-Object System.Collections.Generic.List[string]
        foreach ($line in @($probeText -split "`r?`n")) { $probeList.Add([string]$line) }
        if ($probeList.Count -gt 0 -and $probeList[$probeList.Count - 1] -eq '') { $probeList.RemoveAt($probeList.Count - 1) }
        $probeLines = $probeList.ToArray()
    }
    return [PSCustomObject]@{ Output = @($probeLines); ExitCode = $probeCode }
}

function Invoke-WinMacOSLockedPip {
    param(
        [Parameter(Mandatory = $true)][string]$Step,
        [Parameter(Mandatory = $true)][string[]]$PipArguments
    )
    # Each step is a bounded child process. A timeout kills only that child tree.
    $pipStepTimeoutSec = 600
    $failure = $null
    $previousConfig = [System.Environment]::GetEnvironmentVariable('PIP_CONFIG_FILE', 'Process')
    $savedEnvironment = @{}
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $outFile = $null
    $errFile = $null
    try {
        $environmentNames = @([System.Environment]::GetEnvironmentVariables('Process').Keys | ForEach-Object { [string]$_ })
        foreach ($environmentName in $environmentNames) {
            if ($environmentName -ne 'PIP_CONFIG_FILE' -and
                ($environmentName.StartsWith('PIP_', [System.StringComparison]::OrdinalIgnoreCase) -or
                 $environmentName.StartsWith('PYTHON', [System.StringComparison]::OrdinalIgnoreCase))) {
                $savedEnvironment[$environmentName] = [System.Environment]::GetEnvironmentVariable($environmentName, 'Process')
                [System.Environment]::SetEnvironmentVariable($environmentName, $null, 'Process')
            }
        }
        $env:PIP_CONFIG_FILE = 'NUL'
        $childArgs = @('-I', '-m', 'pip') + @($PipArguments)
        if (@($PipArguments) -contains 'install') {
            $childArgs = @($childArgs | Where-Object { $_ -ne '--quiet' })
            $childArgs += @('--timeout', '30', '--retries', '3', '--progress-bar', 'off', '-v')
        }
        $quoted = foreach ($a in $childArgs) {
            if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
        }
        $pipTemp = [System.IO.Path]::GetTempPath()
        if (-not (Test-Path -LiteralPath $pipTemp)) { New-Item -ItemType Directory -Path $pipTemp -Force | Out-Null }
        $outFile = Join-Path $pipTemp ('winmacos-pip-' + [guid]::NewGuid().ToString('N') + '.out')
        $errFile = $outFile + '.err'
        Write-WinMacOSPipLog -Text ("[$stamp] START $Step : python " + ($quoted -join ' ') + [char]10)
        $proc = Start-Process -FilePath $venvPython -ArgumentList ($quoted -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        # Windows PowerShell 5.1 returns a null ExitCode unless the handle is cached before exit.
        if ($proc -is [System.Diagnostics.Process]) { try { $null = $proc.Handle } catch {} }
        if (-not $proc.WaitForExit($pipStepTimeoutSec * 1000)) {
            Stop-WinMacOSPipProcessTree -Process $proc
            try { [void]$proc.WaitForExit(10000) } catch {}
            $failure = "timed out after $pipStepTimeoutSec s; killed pip process tree PID $($proc.Id)"
        } else {
            $proc.WaitForExit()
            if ($proc.ExitCode -ne 0) {
                $failure = "exit code $($proc.ExitCode)"
            }
        }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        Write-WinMacOSPipLog -Text ("[$stamp] END $Step : " + $(if ($failure) { $failure } else { 'exit code 0' }) + [char]10)
    }
    catch {
        $failure = $_.Exception.Message
        Write-WinMacOSPipLog -Text ("[$stamp] ERROR $Step : $failure" + [char]10)
    }
    finally {
        try {
            foreach ($pair in @(@('stdout', $outFile), @('stderr', $errFile))) {
                if (-not $pair[1]) { continue }
                try {
                    if (Test-Path -LiteralPath $pair[1]) {
                        $text = [System.IO.File]::ReadAllText($pair[1])
                        Write-WinMacOSPipLog -Text ("--- $Step $($pair[0]) ---" + [char]10 + $text + [char]10)
                    }
                } catch {}
                finally {
                    Remove-Item -LiteralPath $pair[1] -Force -ErrorAction SilentlyContinue
                }
            }
        } finally {
        foreach ($environmentName in @($savedEnvironment.Keys)) {
            [System.Environment]::SetEnvironmentVariable($environmentName, [string]$savedEnvironment[$environmentName], 'Process')
        }
        if ($null -eq $previousConfig) {
            Remove-Item -LiteralPath 'Env:PIP_CONFIG_FILE' -ErrorAction SilentlyContinue
        }
        else {
            [System.Environment]::SetEnvironmentVariable('PIP_CONFIG_FILE', $previousConfig, 'Process')
        }
        }
    }
    if ($failure) {
        throw "$Step failed ($failure)"
    }
}

[AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', $null)
try {
    foreach ($lock in @($pipLockFile, $buildLockFile, $reqFile)) {
        if (-not (Test-Path -LiteralPath $lock -PathType Leaf)) {
            throw "Required hash lock file is missing: $lock"
        }
    }
    if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
        throw "Agent Control virtual environment Python is missing: $venvPython"
    }

    Write-WinMacOSLog -Message 'Installing hash-locked agent-control requirements...' -LogName $logName
    Assert-WinMacOSPythonVersion -Executable $venvPython -Description 'Virtual environment before package installation' -Bounded
    Invoke-WinMacOSLockedPip -Step 'Pinned pip installation' -PipArguments @(
        '--isolated', 'install', '--no-cache-dir', '--index-url', 'https://pypi.org/simple', '--upgrade', '--require-hashes', '--only-binary=:all:',
        '--no-deps', '-r', $pipLockFile, '--quiet'
    )
    Invoke-WinMacOSLockedPip -Step 'Pinned build tools installation' -PipArguments @(
        '--isolated', 'install', '--no-cache-dir', '--index-url', 'https://pypi.org/simple', '--require-hashes', '--only-binary=:all:',
        '-r', $buildLockFile, '--quiet'
    )
    # Only these six locked packages are published solely as pure-Python source distributions.
    Invoke-WinMacOSLockedPip -Step 'Hash-locked runtime installation' -PipArguments @(
        '--isolated', 'install', '--no-cache-dir', '--index-url', 'https://pypi.org/simple', '--require-hashes', '--only-binary=:all:',
        '--no-binary', 'mouseinfo,pyautogui,pygetwindow,pyrect,pyscreeze,pytweening',
        '--no-build-isolation', '-r', $reqFile, '--quiet'
    )
    Invoke-WinMacOSLockedPip -Step 'Installed dependency check' -PipArguments @('--isolated', 'check')
    $lockEvidence = [ordered]@{}
    foreach ($lock in @($pipLockFile, $buildLockFile, $reqFile)) {
        $lockEvidence[[IO.Path]::GetFileName($lock)] = (Get-FileHash -LiteralPath $lock -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    }
    [AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', @{
        Result = 'PASS'
        Index = 'https://pypi.org/simple'
        RequireHashes = $true
        Locks = $lockEvidence
    })
}
catch {
    [AppDomain]::CurrentDomain.SetData('Win11MacOS.AgentPipHashVerification', @{
        Result = 'FAIL'
        Detail = $_.Exception.Message
    })
    $packageFailure = 'Agent Control installation failed: ' + $_.Exception.Message + '. No unverified fallback installation was attempted.'
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    if ($stopFailures) { $packageFailure += ' ' + $stopFailures }
    Write-WinMacOSLog -Message $packageFailure -Level 'ERROR' -LogName $logName
    throw $packageFailure
}

# 2. Generate 256-bit bearer token and lock NTFS ACLs (owner + Administrators + SYSTEM only; no inheritance, no Users/Authenticated Users)
if (-not (Test-Path -LiteralPath $secretsDir)) {
    New-Item -ItemType Directory -Path $secretsDir -Force | Out-Null
}
Set-RestrictedAcl -Path $secretsDir -OwnerPermission 'R' -IncludeAdministrators

if (-not (Test-Path -LiteralPath $tokenFile)) {
    $tokenBytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($tokenBytes) } finally { $rng.Dispose() }
    $token = [Convert]::ToBase64String($tokenBytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    if (-not $token -or $token.Trim().Length -lt 40) {
        throw 'Failed to generate 256-bit bearer token'
    }
    [System.IO.File]::WriteAllText($tokenFile, $token.Trim(), [System.Text.UTF8Encoding]::new($false))
    Write-WinMacOSLog -Message 'Generated 256-bit bearer token.' -LogName $logName
}
try {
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
    $cleanupProblems = New-Object System.Collections.Generic.List[string]
    foreach ($tn in @('Win11MacOS Agent HUD', 'Win11MacOS Agent Control')) {
        try { Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch {}
    }
    try {
        Stop-WinMacOSVenvProcesses
    }
    catch {
        $cleanupProblems.Add("could not stop virtual environment processes: $($_.Exception.Message)")
    }
    try {
        foreach ($hotTask in @(Get-WinMacOSInstallTasks | Where-Object { $_.TaskName -eq 'Win11MacOS Hot Corners' })) {
            Disable-WinMacOSInstallTask -Task $hotTask
        }
    }
    catch {
        $cleanupProblems.Add("could not disable hot corners: $($_.Exception.Message)")
    }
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
    $failureMessage = 'Agent Control installation failed because the token could not be secured: ' + $tokenFailure + '. '
    if ($cleanupProblems.Count -eq 0) {
        $failureMessage += 'The unverified token was removed and Agent Control tasks were stopped and disabled. Run Install-AgentControl.ps1 as administrator to recover.'
    } else {
        $failureMessage += 'Cleanup was incomplete: ' + ($cleanupProblems -join '; ') + '. Do not start Agent Control until the token has been removed.'
    }
    Write-WinMacOSLog -Message $failureMessage -Level 'ERROR' -LogName $logName
    throw $failureMessage
}

# 3. Ensure config.json exists
if (-not (Test-Path -LiteralPath $configFile)) {
    if (Test-Path -LiteralPath $defaultConfig) {
        Copy-Item -LiteralPath $defaultConfig -Destination $configFile -Force
    } else {
        $cfg = [PSCustomObject]@{
            host                    = '127.0.0.1'
            port                    = 8765
            lan_enabled             = $false
            shell_exec_enabled      = $false
            service_control_enabled = $false
            allowed_hosts           = @('127.0.0.1:8765', 'localhost:8765')
            max_body_bytes          = 2097152
            rate_limit_per_min      = 120
            heavy_rate_limit_per_min = 20
            default_command_timeout = 30
            max_command_timeout     = 300
            token_path              = $tokenFile
            audit_log_path          = '%LOCALAPPDATA%\WinMacOS-Agent\audit\agent-audit.jsonl'
            webhook_url             = $null
            backend                 = 'auto'
        }
        Write-WinMacOSAtomicText -Path $configFile -Content ($cfg | ConvertTo-Json -Depth 6) -ErrorAction Stop
    }
}

# 4. Register interactive-session Scheduled Tasks (NOT Session 0)
try {
    $currentAccount = "$env:USERDOMAIN\$env:USERNAME"
    $principal = New-ScheduledTaskPrincipal -UserId $currentAccount -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentAccount
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -Disable

    $serverAction = New-ScheduledTaskAction -Execute $venvPythonw -Argument '-B -m agent_control' -WorkingDirectory $agentRoot
    Register-ScheduledTask -TaskName 'Win11MacOS Agent Control' -TaskPath '\' -Action $serverAction -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Disable-WinMacOSInstallTask -Task ([PSCustomObject]@{ TaskName = 'Win11MacOS Agent Control'; TaskPath = '\' })
    Write-WinMacOSLog -Message "Registered interactive Scheduled Task 'Win11MacOS Agent Control' for $currentAccount." -LogName $logName

    $hudAction = New-ScheduledTaskAction -Execute $venvPythonw -Argument '-B -m hud.hud_app' -WorkingDirectory $agentRoot
    Register-ScheduledTask -TaskName 'Win11MacOS Agent HUD' -TaskPath '\' -Action $hudAction -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Disable-WinMacOSInstallTask -Task ([PSCustomObject]@{ TaskName = 'Win11MacOS Agent HUD'; TaskPath = '\' })
    Write-WinMacOSLog -Message "Registered interactive Scheduled Task 'Win11MacOS Agent HUD' for $currentAccount." -LogName $logName

    # Enable tasks only after packages, dependency checks, token security and registration succeeded.
    Enable-ScheduledTask -TaskName 'Win11MacOS Agent Control' -TaskPath '\' -ErrorAction Stop | Out-Null
    Enable-ScheduledTask -TaskName 'Win11MacOS Agent HUD' -TaskPath '\' -ErrorAction Stop | Out-Null

    $hotStatePath = Join-Path $agentRoot 'install-hotcorners-state.txt'
    if ($script:restoreHotCornersAfterInstall) {
        $hotTasks = @(Get-WinMacOSInstallTasks | Where-Object { $_.TaskName -eq 'Win11MacOS Hot Corners' })
        if ($hotTasks.Count -ne 1) { throw 'The hot corners task changed during installation; it was not re-enabled.' }
        Enable-ScheduledTask -TaskName 'Win11MacOS Hot Corners' -TaskPath '\' -ErrorAction Stop | Out-Null
    }
    if ((Get-WinMacOSVenvEntryState -Path $hotStatePath) -ne 'Missing') {
        if (-not (Remove-WinMacOSSafeItem -Path $hotStatePath -Root $agentRoot -FileOnly -LogName $logName -ErrorAction Stop)) {
            throw "Could not remove hot corners installation state: $hotStatePath"
        }
    }

    # Start both tasks immediately in the interactive user session
    Start-ScheduledTask -TaskName 'Win11MacOS Agent Control' -TaskPath '\' -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-ScheduledTask -TaskName 'Win11MacOS Agent HUD' -TaskPath '\' -ErrorAction SilentlyContinue

    if ($restartHotCorners) {
        Start-ScheduledTask -TaskName 'Win11MacOS Hot Corners' -TaskPath '\' -ErrorAction Stop
    }
}
catch {
    $taskFailure = 'Agent Control installation failed while registering or enabling scheduled tasks: ' + $_.Exception.Message
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    if ($stopFailures) { $taskFailure += ' ' + $stopFailures }
    Write-WinMacOSLog -Message $taskFailure -Level 'ERROR' -LogName $logName | Out-Null
    throw $taskFailure
}

# Clear the persistent marker only after success.
    Set-WinMacOSAgentInstallSuccess -AgentRoot $agentRoot
    $completedMarker = Join-Path $agentRoot 'install-failed'
    if ((Get-WinMacOSVenvEntryState -Path $completedMarker) -ne 'Present') {
        throw "Installation marker changed before completion: $completedMarker"
    }
    if (-not (Remove-WinMacOSSafeItem -Path $completedMarker -Root $agentRoot -FileOnly -LogName $logName -ErrorAction Stop)) {
        throw "Could not remove installation marker: $completedMarker"
    }
}
catch {
    $overallFailure = $_.Exception.Message
    $stopFailures = Get-WinMacOSAgentInstallStopFailures
    $markerState = 'unknown'
    try { $markerState = Get-WinMacOSVenvEntryState -Path (Join-Path $agentRoot 'install-failed') } catch {}
    Write-WinMacOSLog -Message "Agent Control installation did not complete. Install-failed marker state: $markerState. $overallFailure $stopFailures" -Level 'ERROR' -LogName $logName | Out-Null
    throw
}

Write-WinMacOSLog -Message '=== Install-AgentControl completed ===' -LogName $logName
