@echo off
rem Double-click to start logging the battery. Add -Reconfigure to change address or login.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0log-cellmonitor.ps1" %*
echo.
pause
