<#
.SYNOPSIS
  Runs pytest on tests/windows_vm under a temporary non-admin (Medium integrity) local user.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RepoRoot,

    [Parameter(Mandatory = $true)]
    [string]$PythonExe,

    [string]$TestPath = 'tests/windows_vm',

    [int]$TimeoutSeconds = 900
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Refuse interpreters a standard user cannot or should not run (missing path, Store alias stub, toolcache).
if (-not (Test-Path -LiteralPath $PythonExe -PathType Leaf)) {
    throw "PythonExe does not exist or is not a file: $PythonExe"
}
$pythonFull = [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $PythonExe).ProviderPath)
if ($pythonFull -match '(?i)\\WindowsApps\\') {
    throw "PythonExe points to a WindowsApps app-execution alias, which a standard user cannot run: $pythonFull"
}
if ($pythonFull -match '(?i)\\hostedtoolcache\\') {
    throw "PythonExe points to the runner toolcache, not the official machine-wide install: $pythonFull"
}
$PythonExe = $pythonFull

if (-not ('WinMacOSQa.LsaRights' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace WinMacOSQa {
    public static class LsaRights {
        [StructLayout(LayoutKind.Sequential)]
        private struct LSA_UNICODE_STRING {
            public ushort Length;
            public ushort MaximumLength;
            public IntPtr Buffer;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct LSA_OBJECT_ATTRIBUTES {
            public int Length;
            public IntPtr RootDirectory;
            public IntPtr ObjectName;
            public int Attributes;
            public IntPtr SecurityDescriptor;
            public IntPtr SecurityQualityOfService;
        }

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint LsaOpenPolicy(IntPtr SystemName, ref LSA_OBJECT_ATTRIBUTES ObjectAttributes, uint DesiredAccess, out IntPtr PolicyHandle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint LsaAddAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, LSA_UNICODE_STRING[] UserRights, uint CountOfRights);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint LsaRemoveAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, [MarshalAs(UnmanagedType.U1)] bool AllRights, LSA_UNICODE_STRING[] UserRights, uint CountOfRights);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint LsaEnumerateAccountRights(IntPtr PolicyHandle, IntPtr AccountSid, out IntPtr UserRights, out uint CountOfRights);

        [DllImport("advapi32.dll")]
        private static extern uint LsaFreeMemory(IntPtr Buffer);

        [DllImport("advapi32.dll")]
        private static extern uint LsaClose(IntPtr PolicyHandle);

        [DllImport("advapi32.dll")]
        private static extern int LsaNtStatusToWinError(uint status);

        private const uint POLICY_VIEW_LOCAL_INFORMATION = 0x00000001;
        private const uint POLICY_LOOKUP_NAMES = 0x00000800;
        private const uint POLICY_CREATE_ACCOUNT = 0x00000010;
        private const uint STATUS_OBJECT_NAME_NOT_FOUND = 0xC0000034;

        private static IntPtr OpenPolicy() {
            LSA_OBJECT_ATTRIBUTES attrs = new LSA_OBJECT_ATTRIBUTES();
            attrs.Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES));
            IntPtr handle;
            uint status = LsaOpenPolicy(IntPtr.Zero, ref attrs, POLICY_CREATE_ACCOUNT | POLICY_LOOKUP_NAMES | POLICY_VIEW_LOCAL_INFORMATION, out handle);
            if (status != 0) {
                throw new Win32Exception(LsaNtStatusToWinError(status), "LsaOpenPolicy failed");
            }
            return handle;
        }

        private static IntPtr SidPtr(string sid, out byte[] bytes) {
            SecurityIdentifier id = new SecurityIdentifier(sid);
            bytes = new byte[id.BinaryLength];
            id.GetBinaryForm(bytes, 0);
            IntPtr p = Marshal.AllocHGlobal(bytes.Length);
            Marshal.Copy(bytes, 0, p, bytes.Length);
            return p;
        }

        private static LSA_UNICODE_STRING MakeString(string s) {
            LSA_UNICODE_STRING u = new LSA_UNICODE_STRING();
            u.Buffer = Marshal.StringToHGlobalUni(s);
            u.Length = (ushort)(s.Length * 2);
            u.MaximumLength = (ushort)((s.Length + 1) * 2);
            return u;
        }

        public static void Add(string sid, string right) {
            byte[] bytes;
            IntPtr sidPtr = SidPtr(sid, out bytes);
            IntPtr policy = IntPtr.Zero;
            LSA_UNICODE_STRING[] rights = new LSA_UNICODE_STRING[] { MakeString(right) };
            try {
                policy = OpenPolicy();
                uint status = LsaAddAccountRights(policy, sidPtr, rights, 1);
                if (status != 0) {
                    throw new Win32Exception(LsaNtStatusToWinError(status), "LsaAddAccountRights failed for " + right);
                }
            } finally {
                if (policy != IntPtr.Zero) { LsaClose(policy); }
                Marshal.FreeHGlobal(rights[0].Buffer);
                Marshal.FreeHGlobal(sidPtr);
            }
        }

        public static void Remove(string sid, string right) {
            byte[] bytes;
            IntPtr sidPtr = SidPtr(sid, out bytes);
            IntPtr policy = IntPtr.Zero;
            LSA_UNICODE_STRING[] rights = new LSA_UNICODE_STRING[] { MakeString(right) };
            try {
                policy = OpenPolicy();
                uint status = LsaRemoveAccountRights(policy, sidPtr, false, rights, 1);
                if (status != 0 && status != STATUS_OBJECT_NAME_NOT_FOUND) {
                    throw new Win32Exception(LsaNtStatusToWinError(status), "LsaRemoveAccountRights failed for " + right);
                }
            } finally {
                if (policy != IntPtr.Zero) { LsaClose(policy); }
                Marshal.FreeHGlobal(rights[0].Buffer);
                Marshal.FreeHGlobal(sidPtr);
            }
        }

        public static string[] List(string sid) {
            byte[] bytes;
            IntPtr sidPtr = SidPtr(sid, out bytes);
            IntPtr policy = IntPtr.Zero;
            IntPtr rightsPtr = IntPtr.Zero;
            try {
                policy = OpenPolicy();
                uint count;
                uint status = LsaEnumerateAccountRights(policy, sidPtr, out rightsPtr, out count);
                if (status == STATUS_OBJECT_NAME_NOT_FOUND) { return new string[0]; }
                if (status != 0) {
                    throw new Win32Exception(LsaNtStatusToWinError(status), "LsaEnumerateAccountRights failed");
                }
                string[] result = new string[count];
                int size = Marshal.SizeOf(typeof(LSA_UNICODE_STRING));
                for (int i = 0; i < count; i++) {
                    LSA_UNICODE_STRING u = (LSA_UNICODE_STRING)Marshal.PtrToStructure(new IntPtr(rightsPtr.ToInt64() + (long)i * size), typeof(LSA_UNICODE_STRING));
                    result[i] = Marshal.PtrToStringUni(u.Buffer, u.Length / 2);
                }
                return result;
            } finally {
                if (rightsPtr != IntPtr.Zero) { LsaFreeMemory(rightsPtr); }
                if (policy != IntPtr.Zero) { LsaClose(policy); }
                Marshal.FreeHGlobal(sidPtr);
            }
        }
    }
}
'@
}

function Get-LocalGroupMemberNames {
    param([string]$Group)
    $out = & net.exe localgroup $Group 2>&1
    if ($LASTEXITCODE -ne 0) { throw "net localgroup $Group failed (exit=$LASTEXITCODE): $out" }
    $names = @()
    $inList = $false
    foreach ($line in @($out)) {
        $t = ([string]$line).Trim()
        if ($t -match '^-{5,}$') { $inList = $true; continue }
        if (-not $inList -or -not $t) { continue }
        if ($t -like 'The command completed*') { continue }
        $names += ($t -split '\\')[-1]
    }
    return $names
}

function Write-UnelevatedTaskDiagnostics {
    param([string]$TaskName, [string]$Reason)
    Write-Warning "[Invoke-UnelevatedPytest] Diagnostics ($Reason) for task $TaskName"
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        Write-Warning ("  Task state={0} principal={1} logonType={2} runLevel={3}" -f $t.State, $t.Principal.UserId, $t.Principal.LogonType, $t.Principal.RunLevel)
    } catch {
        Write-Warning "  Get-ScheduledTask failed: $($_.Exception.Message)"
    }
    try {
        $ti = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
        Write-Warning ("  TaskInfo LastRunTime={0} LastTaskResult=0x{1:X8} MissedRuns={2} NextRunTime={3}" -f $ti.LastRunTime, ([uint32]$ti.LastTaskResult), $ti.NumberOfMissedRuns, $ti.NextRunTime)
    } catch {
        Write-Warning "  Get-ScheduledTaskInfo failed: $($_.Exception.Message)"
    }
    $logName = 'Microsoft-Windows-TaskScheduler/Operational'
    try {
        $log = Get-WinEvent -ListLog $logName -ErrorAction Stop
        if (-not $log.IsEnabled) {
            & wevtutil.exe sl $logName /e:true | Out-Null
            Write-Warning "  Enabled $logName"
        }
    } catch {
        Write-Warning "  Could not inspect/enable ${logName}: $($_.Exception.Message)"
    }
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; StartTime = (Get-Date).AddMinutes(-30) } -ErrorAction Stop |
            Where-Object { $_.Message -like "*$TaskName*" } | Select-Object -First 40)
        if ($events.Count -eq 0) {
            Write-Warning "  No $logName events mention $TaskName"
        }
        foreach ($e in $events) {
            Write-Warning ("  [{0}] id={1} {2}" -f $e.TimeCreated.ToUniversalTime().ToString('o'), $e.Id, (($e.Message -replace '\s+', ' ')))
        }
    } catch {
        Write-Warning "  Could not read ${logName}: $($_.Exception.Message)"
    }
    foreach ($f in @($startMarker, $outLog, $errLog, $rcFile)) {
        Write-Warning ("  {0}: {1}" -f (Split-Path -Leaf $f), $(if (Test-Path -LiteralPath $f) { 'present' } else { 'absent' }))
    }
    if (Test-Path -LiteralPath $outLog) { Get-Content -LiteralPath $outLog | Write-Output }
    if (Test-Path -LiteralPath $errLog) { Get-Content -LiteralPath $errLog | Write-Warning }
}

$userName = 'qa_limited_' + ([Guid]::NewGuid().ToString('N').Substring(0, 8))
$taskName = 'Win11MacOS-QA-Unelevated-' + ([Guid]::NewGuid().ToString('N').Substring(0, 8))
$rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
$bytes = New-Object byte[] 24
$rng.GetBytes($bytes)
$rng.Dispose()
$rawPass = 'Qa!' + [Convert]::ToBase64String($bytes).Replace('=', '').Substring(0, 18) + '9a'

# Use C:\ProgramData (traversable by standard users), NOT runneradmin's private %TEMP%.
$workBase = if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }
$workDir = Join-Path $workBase ("qa-unelev-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$userCreated = $false
$batchRightGranted = $false
$userSid = $null

try {
    [void][IO.Directory]::CreateDirectory($workDir)
    $startMarker = Join-Path $workDir 'task.started'
    $outLog = Join-Path $workDir 'pytest.stdout.log'
    $errLog = Join-Path $workDir 'pytest.stderr.log'
    $rcFile = Join-Path $workDir 'pytest.exitcode'
    $runnerPs1 = Join-Path $workDir 'run.ps1'
    $userTmp = Join-Path $workDir 'tmp'
    [void][IO.Directory]::CreateDirectory($userTmp)


    & net.exe user $userName $rawPass /add /y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create temporary standard user $userName (exit=$LASTEXITCODE)" }
    $userCreated = $true
    $userSid = (New-Object System.Security.Principal.NTAccount($env:COMPUTERNAME, $userName)).Translate([System.Security.Principal.SecurityIdentifier]).Value

    # The temporary account must stay a plain standard user.
    $adminMembers = @(Get-LocalGroupMemberNames -Group 'Administrators')
    if ($adminMembers -contains $userName) {
        throw "Temporary user $userName is a member of Administrators; refusing to run the unelevated test as an admin"
    }
    $userMembers = @(Get-LocalGroupMemberNames -Group 'Users')
    if ($userMembers -notcontains $userName) {
        throw "Temporary user $userName is not a member of Users"
    }
    Write-Output "[Invoke-UnelevatedPytest] $userName ($userSid) is a member of Users and not of Administrators"

    # Windows Server does not grant SeBatchLogonRight to Users, so a LogonType Password task for a
    # fresh standard user never starts (LastTaskResult 0x41303). Grant it to this user only.
    $rightsBefore = @([WinMacOSQa.LsaRights]::List($userSid))
    if ($rightsBefore -notcontains 'SeBatchLogonRight') {
        [WinMacOSQa.LsaRights]::Add($userSid, 'SeBatchLogonRight')
        $batchRightGranted = $true
    }
    $rightsAfter = @([WinMacOSQa.LsaRights]::List($userSid))
    if ($rightsAfter -notcontains 'SeBatchLogonRight') {
        throw "SeBatchLogonRight was not granted to $userName (rights: $($rightsAfter -join ', '))"
    }
    Write-Output "[Invoke-UnelevatedPytest] SeBatchLogonRight granted to $userName only (granted_now=$batchRightGranted)"

    & icacls.exe $workDir /grant "${userName}:(OI)(CI)F" /Q | Out-Null
    & icacls.exe $RepoRoot /grant "${userName}:(OI)(CI)RX" /Q | Out-Null
    # Ensure standard user can traverse parent directories of RepoRoot and PythonExe.
    $repoParent = Split-Path -Parent $RepoRoot
    if ($repoParent -and (Test-Path -LiteralPath $repoParent)) {
        & icacls.exe $repoParent /grant "${userName}:(NP)(RX)" /Q | Out-Null
    }
    $pyDir = Split-Path -Parent $PythonExe
    if ($pyDir -and (Test-Path -LiteralPath $pyDir)) {
        & icacls.exe $pyDir /grant "${userName}:(OI)(CI)RX" /Q | Out-Null
        $pyParent = Split-Path -Parent $pyDir
        if ($pyParent -and (Test-Path -LiteralPath $pyParent)) {
            & icacls.exe $pyParent /grant "${userName}:(NP)(RX)" /Q | Out-Null
        }
    }

    $runnerBody = @"
`$ErrorActionPreference = 'Continue'
Set-Content -LiteralPath '$startMarker' -Value ((Get-Date).ToUniversalTime().ToString('o')) -Encoding ASCII
`$env:TEMP = '$userTmp'
`$env:TMP = '$userTmp'
try {
    Set-Location -LiteralPath '$RepoRoot'
    & '$PythonExe' -m pytest -q -rs '$TestPath' 1> '$outLog' 2> '$errLog'
    `$code = `$LASTEXITCODE
} catch {
    Add-Content -LiteralPath '$errLog' -Value (`$_.Exception.ToString())
    `$code = 99
}
Set-Content -LiteralPath '$rcFile' -Value ([string]`$code) -Encoding ASCII
exit `$code
"@
    Set-Content -LiteralPath $runnerPs1 -Value $runnerBody -Encoding UTF8

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runnerPs1`"" -WorkingDirectory $workDir
    $principal = New-ScheduledTaskPrincipal -UserId $userName -LogonType Password -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds)
    $task = New-ScheduledTask -Action $action -Principal $principal -Settings $settings
    Register-ScheduledTask -TaskName $taskName -InputObject $task -User $userName -Password $rawPass -Force -ErrorAction Stop | Out-Null

    $launchedAt = Get-Date
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    } catch {
        Write-UnelevatedTaskDiagnostics -TaskName $taskName -Reason 'Start-ScheduledTask failed'
        throw "Start-ScheduledTask failed for $taskName (user=$userName): $($_.Exception.Message)"
    }
    $deadline = $launchedAt.AddSeconds($TimeoutSeconds)
    $failFastAt = $launchedAt.AddSeconds(60)
    $sawRunning = $false
    $failFastChecked = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-Path -LiteralPath $rcFile) { break }
        $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        $ti = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        if ($null -ne $t -and $t.State -eq 'Running') { $sawRunning = $true }
        if (-not $failFastChecked -and (Get-Date) -ge $failFastAt) {
            $failFastChecked = $true
            $running = ($null -ne $t -and $t.State -eq 'Running')
            if (-not (Test-Path -LiteralPath $startMarker) -and -not $running -and -not $sawRunning) {
                Write-UnelevatedTaskDiagnostics -TaskName $taskName -Reason 'no start marker and task not Running 60s after Start-ScheduledTask'
                $lr = if ($null -ne $ti) { ('0x{0:X8}' -f ([uint32]$ti.LastTaskResult)) } else { 'unknown' }
                $st = if ($null -ne $t) { [string]$t.State } else { 'unknown' }
                throw "Unelevated pytest task did not start within 60s (state=$st, LastTaskResult=$lr, user=$userName, python=$PythonExe)"
            }
        }
        if ($null -ne $t -and $t.State -eq 'Ready') {
            $ranAfterLaunch = ($null -ne $ti -and $ti.LastRunTime -ge $launchedAt.AddSeconds(-5))
            if ($sawRunning -or $ranAfterLaunch -or (Test-Path -LiteralPath $startMarker)) {
                Start-Sleep -Seconds 1
                break
            }
        }
    }

    $finalInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
    $lastResultHex = if ($null -ne $finalInfo) { ('0x{0:X8}' -f ([uint32]$finalInfo.LastTaskResult)) } else { 'unknown' }
    $started = Test-Path -LiteralPath $startMarker

    if (Test-Path -LiteralPath $outLog) { Get-Content -LiteralPath $outLog | Write-Output }
    if (Test-Path -LiteralPath $errLog) { Get-Content -LiteralPath $errLog | Write-Warning }

    if (-not (Test-Path -LiteralPath $rcFile)) {
        Write-UnelevatedTaskDiagnostics -TaskName $taskName -Reason 'no exit code'
        throw "Unelevated pytest task did not produce an exit code (started=$started, LastTaskResult=$lastResultHex, workDir=$workDir, python=$PythonExe)"
    }
    $exitCode = [int](Get-Content -LiteralPath $rcFile -Raw).Trim()
    if ($exitCode -ne 0) {
        throw "Unelevated pytest failed with exit code $exitCode (LastTaskResult=$lastResultHex)"
    }
    Write-Output "[Invoke-UnelevatedPytest] PASS (exit=0, user=$userName, RunLevel=Limited, LastTaskResult=$lastResultHex)"
}
finally {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($batchRightGranted -and $userSid) {
        try {
            [WinMacOSQa.LsaRights]::Remove($userSid, 'SeBatchLogonRight')
            Write-Output "[Invoke-UnelevatedPytest] Revoked SeBatchLogonRight from $userName"
        } catch {
            Write-Warning "Failed to revoke SeBatchLogonRight from ${userName}: $($_.Exception.Message)"
        }
    }
    if ($userCreated) {
        & net.exe user $userName /delete 2>$null | Out-Null
    }
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
