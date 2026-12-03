@echo off
setlocal
cd /d "%~dp0"

if not exist .venv\Scripts\python.exe (
    echo .venv not found. Run install.bat first.
    exit /b 1
)

set PYTHONPATH=%cd%\src
.venv\Scripts\pythonw.exe -m dictator
endlocal
