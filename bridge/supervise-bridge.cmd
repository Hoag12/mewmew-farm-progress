@echo off
rem Restart loop for the MewMew farm bridge (started hidden by start-bridge.vbs).
setlocal
set "HERE=%~dp0"
:loop
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%HERE%farm-bridge.ps1"
timeout /t 60 /nobreak >nul
goto loop
