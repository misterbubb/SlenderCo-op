@echo off
title SlenderCoop
if not exist "%~dp0files\install.ps1" (
  echo Extract the whole zip into a folder first, then run INSTALL.cmd from there.
  pause
  exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0files\install.ps1"
pause
