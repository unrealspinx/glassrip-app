@echo off
rem Starts the GlassRip tray utility (which runs the server). No PowerShell needed.
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (
    echo The virtual environment is missing. Run these once in this folder:
    echo   py -3.13 -m venv .venv
    echo   .venv\Scripts\python -m pip install -U -r requirements.txt
    pause
    exit /b 1
)
start "" ".venv\Scripts\pythonw.exe" tray_app.py
