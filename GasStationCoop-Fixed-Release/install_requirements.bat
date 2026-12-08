@echo off
setlocal enableextensions
cd /d "%~dp0"

echo ============================================================
echo   GasStationCoop - Prerequisites Installer
echo ============================================================
echo.

set "PY_CMD="
python -c "import sys; exit(0 if sys.version_info >= (3, 10) else 1)" >nul 2>&1
if %ERRORLEVEL%==0 (
    set "PY_CMD=python"
) else (
    py -3 -c "import sys; exit(0 if sys.version_info >= (3, 10) else 1)" >nul 2>&1
    if %ERRORLEVEL%==0 (
        set "PY_CMD=py -3"
    )
)

if "%PY_CMD%"=="" (
    echo [ERROR] Python 3.10 or newer was not found on PATH.
    echo Please install Python 3.10+ from https://www.python.org/downloads/
    echo Make sure to check "Add Python to PATH" during installation.
    echo.
    pause
    exit /b 1
)

for /f "delims=" %%v in ('%PY_CMD% --version 2^>^&1') do echo [OK] Found %%v
echo.
echo Installing Python dependencies from requirements.txt...
%PY_CMD% -m pip install --upgrade pip >nul 2>&1
%PY_CMD% -m pip install -r "%~dp0requirements.txt"
if not %ERRORLEVEL%==0 (
    echo.
    echo [ERROR] Failed to install dependencies. Check your internet connection and try again.
    pause
    exit /b 1
)

echo.
echo [OK] Python dependencies installed!
echo.
echo REMINDER:
echo  1. Ensure Microsoft Edge WebView2 Runtime is installed:
echo     https://developer.microsoft.com/en-us/microsoft-edge/webview2/
echo     (Pre-installed on most Windows 10/11 systems.)
echo  2. Allow UDP port 7777 through Windows Firewall if prompted.
echo  3. Launch co-op with:  %PY_CMD% play_coop.py
echo.
pause

