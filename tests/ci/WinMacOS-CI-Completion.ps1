# WINMACOS_CI_ONLY_COMPLETION_HOOK_V1
# CI test image only. Never include this file in an installed release kit.
param([switch]$Install)
$ErrorActionPreference = 'Stop'

$ciRoot = Join-Path $env:SystemDrive 'WinMacOS-CI-Completion'
$ciTask = 'WinMacOS CI Completion Shutdown'
$ciScript = Join-Path $ciRoot 'WinMacOS-CI-Completion.ps1'
$ciLog = Join-Path $ciRoot 'completion.log'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Write-CiLog([string]$Message) {
    Add-Content -LiteralPath $ciLog -Value ((Get-Date).ToUniversalTime().ToString('o') + ' ' + $Message)
}

if ($Install) {
    New-Item -ItemType Directory -Path $ciRoot -Force | Out-Null
    Copy-Item -LiteralPath $MyInvocation.MyCommand.Path -Destination $ciScript -Force
    $action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -ExecutionPolicy Bypass -File "' + $ciScript + '"')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $ciTask -Action $action -Principal $principal -Trigger $trigger -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $ciTask
    Write-CiLog 'Registered and started CI completion task.'
    exit 0
}

$state = Join-Path $env:SystemDrive 'Win11MacOS\state'
$done = Join-Path $state 'first-logon.done'
$failed = Join-Path $state 'first-logon.failed'
$pending = Join-Path $state 'first-logon.in-progress'
Write-CiLog 'Waiting for first-logon completion.'
while ($true) {
    $terminal = [IO.File]::Exists($failed) -or [IO.File]::Exists($done)
    if ($terminal -and -not [IO.File]::Exists($pending)) {
        # Let first logon finish its final logging and close its transcript.
        for ($i = 0; $i -lt 12; $i++) {
            $running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.CommandLine -and $_.CommandLine -match 'FirstLogon-Setup\.ps1' })
            if ($running.Count -eq 0) { break }
            Start-Sleep -Seconds 5
        }
        Start-Sleep -Seconds 5
        if (([IO.File]::Exists($failed) -or [IO.File]::Exists($done)) -and -not [IO.File]::Exists($pending)) {
            Write-CiLog 'First-logon terminal marker found; shutting down the CI guest.'
            & (Join-Path $env:SystemRoot 'System32\shutdown.exe') /s /t 0 /f
            Start-Sleep -Seconds 30
        }
    }
    Start-Sleep -Seconds 5
}
