@echo off
@REM Nearfield - https://github.com/wjx-cookie/Nearfield
@REM MIT; see nearfield\LICENSE. Repo root is nearfield\, launcher entry is this file.
setlocal enabledelayedexpansion
cd /d "%~dp0"
chcp 65001 >nul 2>&1

echo Nearfield - opening window immediately

@REM Apply staged differential update BEFORE the bridge starts.
@REM bridge.ps1 is never replaced while it is running.
set "UPD=%~dp0nearfield\app\Launcher\Update\apply.bat"
if exist "%UPD%" (
  echo [0/2] Applying pending update ...
  call "%UPD%"
  del /q "%UPD%" >nul 2>&1
)

echo [1/2] Starting local bridge in background...

if not exist "%~dp0nearfield\app\bridge.ps1" (
  echo ERROR: nearfield\app\bridge.ps1 not found. Extract the whole zip into a folder first.
  pause
  exit /b 1
)
if not exist "%~dp0nearfield\app\index.html" (
  echo ERROR: nearfield\app\index.html not found. Extract the whole zip into a folder first.
  pause
  exit /b 1
)

set "BROWSER="
if exist "%ProgramFiles%\Microsoft\Edge\Application\msedge.exe" set "BROWSER=%ProgramFiles%\Microsoft\Edge\Application\msedge.exe"
if not defined BROWSER if exist "%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe" set "BROWSER=%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"
if not defined BROWSER if exist "%LocalAppData%\Microsoft\Edge\Application\msedge.exe" set "BROWSER=%LocalAppData%\Microsoft\Edge\Application\msedge.exe"
if not defined BROWSER if exist "%ProgramFiles%\Google\Chrome\Application\chrome.exe" set "BROWSER=%ProgramFiles%\Google\Chrome\Application\chrome.exe"
if not defined BROWSER if exist "%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe" set "BROWSER=%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe"
if not defined BROWSER if exist "%LocalAppData%\Google\Chrome\Application\chrome.exe" set "BROWSER=%LocalAppData%\Google\Chrome\Application\chrome.exe"
if not defined BROWSER (
  echo ERROR: Edge / Chrome not found. Send me your browser exe path.
  echo If the bridge fails later, run nearfield\app\debug.bat for details.
  pause
  exit /b 1
)

if exist "%~dp0nearfield\app\bridge.log" del /q "%~dp0nearfield\app\bridge.log"
start "Nearfield Bridge" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0nearfield\app\bridge.ps1" -Port 29441

echo [2/2] Opening launcher window...
set "APP=%~dp0nearfield\app\index.html"
set "APP=file:///%APP:\=/%"
start "" "!BROWSER!" --app="!APP!" --window-size=1280,820 --no-first-run
echo Done. Bridge setup continues inside the launcher window.
exit /b 0
