@echo off
@REM Nearfield - https://github.com/wjx-cookie/Nearfield
@REM MIT; see LICENSE. This folder IS the repo root; start.bat is the launcher entry.
setlocal enabledelayedexpansion
cd /d "%~dp0"
chcp 65001 >nul 2>&1

echo Nearfield - starting bridge, then opening the launcher window

@REM Apply staged differential update BEFORE the bridge starts.
@REM bridge.ps1 is never replaced while it is running.
set "UPD=%~dp0nearfield\Launcher\Update\apply.bat"
if exist "%UPD%" (
  echo [0/2] Applying pending update ...
  call "%UPD%"
  del /q "%UPD%" >nul 2>&1
)

@REM Default game dir lives next to start.bat; make sure Java has a cwd.
if not exist "%~dp0.minecraft" md "%~dp0.minecraft" >nul 2>&1

echo [1/2] Starting local bridge in background...

if not exist "%~dp0nearfield\bridge.ps1" (
  echo ERROR: nearfield\bridge.ps1 not found. Extract the whole zip into a folder first.
  pause
  exit /b 1
)
if not exist "%~dp0nearfield\index.html" (
  echo ERROR: nearfield\index.html not found. Extract the whole zip into a folder first.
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
  echo If the bridge fails later, run nearfield\debug.bat for details.
  pause
  exit /b 1
)

if exist "%~dp0nearfield\bridge.log" del /q "%~dp0nearfield\bridge.log"
start "Nearfield Bridge" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0nearfield\bridge.ps1" -Port 29441

echo [2/2] Waiting for the bridge, then opening the launcher window...
@REM The folder name may contain non-ASCII characters (e.g. a localized name).
@REM A file:// app URL with such characters gets mangled by cmd -> Chromium drops
@REM --app entirely and opens a plain new tab. So use the bridge's OWN http page:
@REM it is pure ASCII, / and /index.html both serve index.html, and index.html
@REM already sets API_BASE = '' under http(s).
@REM A dedicated profile forces a SEPARATE browser instance; it lives in
@REM %LOCALAPPDATA% (pure ASCII too) and is pre-created so Chromium does not
@REM relaunch on first profile creation and lose --app again.
set "PROF=%LOCALAPPDATA%\Nearfield\ChromeProfile"
if not exist "!PROF!" md "!PROF!" >nul 2>&1
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "for($i=0;$i -lt 75;$i++){try{$c=New-Object Net.Sockets.TcpClient;$c.Connect('127.0.0.1',29441);$c.Close();exit 0}catch{Start-Sleep -Milliseconds 400}};exit 1" >nul 2>&1
if errorlevel 1 (
  echo.
  echo ERROR: Local bridge did not become ready within 30s.
  echo The launcher window was NOT opened ^(that would only be a new tab^).
  echo Run nearfield\debug.bat and send me the red text.
  echo If it says "already running ^(mutex held^)", close the old bridge first
  echo ^(tray -^> Exit local bridge^) and keep only ONE Nearfield folder.
  echo.
  pause
  exit /b 1
)
set "APPURL=http://127.0.0.1:29441/"
@REM --nf is an ignored Chromium switch. It keeps the 29r restart helper's
@REM "*--app=*/nearfield/index.html*" window match working without editing the bridge.
start "" "!BROWSER!" --user-data-dir="!PROF!" --app=!APPURL! --nf=/nearfield/index.html --window-size=1280,820 --no-first-run --no-default-browser-check
echo Done. Launcher is served by the bridge at http://127.0.0.1:29441/
exit /b 0
