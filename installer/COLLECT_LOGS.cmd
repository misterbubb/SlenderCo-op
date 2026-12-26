@echo off
title SlenderCoop
if not exist "%~dp0files\collect_logs.ps1" (
  echo Extract the whole zip into a folder first, then run COLLECT_LOGS.cmd from there.
  pause
  exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0files\collect_logs.ps1"
pause
