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
[void][IO.Directory]::CreateDirectory($workDir)
$startMarker = Join-Path $workDir 'task.started'
$outLog = Join-Path $workDir 'pytest.stdout.log'
$errLog = Join-Path $workDir 'pytest.stderr.log'
$rcFile = Join-Path $workDir 'pytest.exitcode'
$runnerPs1 = Join-Path $workDir 'run.ps1'
$userTmp = Join-Path $workDir 'tmp'
[void][IO.Directory]::CreateDirectory($userTmp)

try {
    & net.exe user $userName $rawPass /add /y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to create temporary standard user $userName (exit=$LASTEXITCODE)" }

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

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runnerPs1`""
    $principal = New-ScheduledTaskPrincipal -UserId $userName -LogonType Password -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds)
    $task = New-ScheduledTask -Action $action -Principal $principal -Settings $settings
    Register-ScheduledTask -TaskName $taskName -InputObject $task -User $userName -Password $rawPass -Force | Out-Null

    $launchedAt = Get-Date
    Start-ScheduledTask -TaskName $taskName
    $deadline = $launchedAt.AddSeconds($TimeoutSeconds)
    $sawRunning = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (Test-Path -LiteralPath $rcFile) { break }
        $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        $ti = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        if ($null -ne $t -and $t.State -eq 'Running') { $sawRunning = $true }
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
    & net.exe user $userName /delete 2>$null | Out-Null
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
