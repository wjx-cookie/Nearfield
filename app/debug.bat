@echo off
cd /d "%~dp0"
chcp 65001 >nul 2>&1
echo ============================================
echo  Nearfield Launcher Bridge - visible diagnostic
echo  This window stays open. Errors show here.
echo ============================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0bridge.ps1" -Port 29441
echo.
echo ============================================
echo  Bridge exited. Red text above is the reason.
echo  Log also at bridge.log
echo ============================================
pause
