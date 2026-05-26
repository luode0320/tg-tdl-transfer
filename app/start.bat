@echo off
setlocal
cd /d "%~dp0"
if exist "%~dp0..\tdl-transfer-gui.exe" (
  start "" "%~dp0..\tdl-transfer-gui.exe"
  exit /b
)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0run-gui.ps1"
