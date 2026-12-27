@echo off
cd /d "%~dp0"
py toy_dialogue_preferences.py --profile demo-light --model "..\models\vosk-model-small-ru-0.22"
pause
