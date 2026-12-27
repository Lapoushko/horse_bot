@echo off
cd /d "%~dp0"
py toy_dialogue_cloud.py %*
if errorlevel 1 (
  pause
  exit /b 1
)
