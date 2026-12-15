@echo off
rem Opens the VoyageMP launcher window. Uses only Windows' own PowerShell; nothing is installed system-wide.
rem The launcher is started by PowerShell's Start-Process with a hidden window (not cmd's "start"): with Windows
rem Terminal as the default console, cmd's "start" hands the hidden launcher to a terminal that closes it.
if not exist "%~dp0launcher\VoyageMP.ps1" (
  echo VoyageMP: the "launcher" folder was not found next to this file.
  echo.
  echo Extract the whole VoyageMP zip to a folder first ^(right-click the zip, Extract All^),
  echo then double-click "Launch VoyageMP.cmd" inside the extracted folder.
  echo.
  pause
  exit /b 1
)
set "VMP_LAUNCHER=%~dp0launcher\VoyageMP.ps1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('\"' + $env:VMP_LAUNCHER + '\"'))"
exit /b