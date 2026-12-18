@echo off
rem Check for a signed Start VR update and install it (SteamVR must be closed).
rem Add -CheckOnly to only check, or -Rollback to go back to the previous version.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-StartVR.ps1" %*
pause
