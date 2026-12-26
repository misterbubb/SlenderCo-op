@echo off
title SlenderCoop
if not exist "%~dp0files\uninstall.ps1" (
  echo Extract the whole zip into a folder first, then run UNINSTALL.cmd from there.
  pause
  exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0files\uninstall.ps1"
pause
