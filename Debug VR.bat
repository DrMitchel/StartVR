@echo off
rem Debug VR - simple live tracking check (read-only). -Simulate = demo without VR, -Detailed = more text.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Debug-VR.ps1" %*
pause
