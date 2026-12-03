@echo off
setlocal
cd /d "%~dp0"

where py >nul 2>&1
if errorlevel 1 (
    echo Python launcher 'py' not found. Install Python 3.11 first.
    exit /b 1
)

if not exist .venv (
    py -3.11 -m venv .venv
)

call .venv\Scripts\activate.bat
python -m pip install --upgrade pip
pip install -r requirements.txt

echo.
echo Copying CUDA DLLs next to python.exe (Windows DLL search order)...
copy /Y .venv\Lib\site-packages\nvidia\cublas\bin\*.dll .venv\Scripts\ >nul
copy /Y .venv\Lib\site-packages\nvidia\cudnn\bin\*.dll .venv\Scripts\ >nul

echo.
echo Install complete. Run 'run.bat' to launch Dictator.
endlocal
