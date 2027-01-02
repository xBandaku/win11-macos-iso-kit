@echo off
setlocal EnableExtensions

set "KIT_ROOT=C:\Win11MacOS"
set "LOG_DIR=%KIT_ROOT%\logs"
set "STATE_DIR=%KIT_ROOT%\state"
set "LOG_FILE=%LOG_DIR%\setupcomplete.log"

if not exist "%LOG_DIR%" mkdir "%LOG_DIR%"
if not exist "%STATE_DIR%" mkdir "%STATE_DIR%"

echo [%DATE% %TIME%] SetupComplete.cmd started (SYSTEM staging) >> "%LOG_FILE%"

if not exist "%KIT_ROOT%\scripts\FirstLogon-Setup.ps1" (
    echo [%DATE% %TIME%] ERROR: Missing %KIT_ROOT%\scripts\FirstLogon-Setup.ps1 >> "%LOG_FILE%"
    exit /b 0
)

if not exist "%KIT_ROOT%\assets" (
    echo [%DATE% %TIME%] WARNING: %KIT_ROOT%\assets not found yet >> "%LOG_FILE%"
)

echo [%DATE% %TIME%] Running machine-level safe debloat (provisioned consumer packages only) >> "%LOG_FILE%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%KIT_ROOT%\scripts\Invoke-LightDebloat.ps1" -Scope Machine >> "%LOG_FILE%" 2>&1

echo [%DATE% %TIME%] Starting OpenSSH capability prefetch in the background (does not enable sshd) >> "%LOG_FILE%"
start "" /b powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%KIT_ROOT%\scripts\Start-OpenSSHCapabilityPrefetch.ps1" >> "%LOG_FILE%" 2>&1

echo staged-at=%DATE% %TIME% > "%STATE_DIR%\staged.flag"
echo [%DATE% %TIME%] SetupComplete.cmd finished cleanly (no reboot) >> "%LOG_FILE%"
exit /b 0
