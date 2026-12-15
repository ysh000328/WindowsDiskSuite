@echo off
set "PCDEPLOY_SCRIPT=%~dp0DiskDeploy.ps1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$q=[char]34; Start-Process -FilePath ($env:SystemRoot+'\System32\WindowsPowerShell\v1.0\powershell.exe') -Verb RunAs -ArgumentList ('-NoProfile -NoExit -STA -ExecutionPolicy Bypass -File '+$q+$env:PCDEPLOY_SCRIPT+$q)"
if errorlevel 1 pause
