@echo off
@REM Nearfield - https://github.com/wjx-cookie/Nearfield
@REM MIT; see LICENSE in the repo root (one level up from nearfield\).
cd /d "%~dp0"
chcp 65001 >nul 2>&1
echo ============================================
echo  Nearfield Bridge - visible diagnostic
echo  This window stays open. Errors show here.
echo ============================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bridge.ps1" -Port 29441
echo.
echo ============================================
echo  Bridge exited. See the messages above.
echo  "already running (mutex held)" is NOT a crash:
echo  another Nearfield bridge still owns the global lock.
echo  Rerun start.bat - it reuses or replaces it automatically.
echo  Log also at bridge.log
echo ============================================
pause
