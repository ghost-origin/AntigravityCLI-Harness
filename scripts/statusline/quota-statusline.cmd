@echo off
setlocal
set "SCRIPT_DIR=%~dp0"
if defined AGY_HARNESS_PYTHON (
    "%AGY_HARNESS_PYTHON%" -B "%SCRIPT_DIR%quota-statusline.py"
    exit /b %ERRORLEVEL%
)
for /f "usebackq tokens=1,* delims==" %%A in ("%SCRIPT_DIR%..\..\Config\harness.config") do (
    if /i "%%~A"=="python_exe " set "CFG_PY=%%~B"
    if /i "%%~A"=="python_exe" set "CFG_PY=%%~B"
)
if defined CFG_PY (
    for /f "tokens=* delims= " %%P in ("%CFG_PY%") do set "CFG_PY=%%P"
)
if defined CFG_PY if exist "%CFG_PY%" (
    "%CFG_PY%" -B "%SCRIPT_DIR%quota-statusline.py"
    exit /b %ERRORLEVEL%
)
python -B "%SCRIPT_DIR%quota-statusline.py"
exit /b %ERRORLEVEL%
