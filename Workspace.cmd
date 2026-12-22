@echo off
setlocal
pushd "%~dp0" || exit /b 1
set "mode="
if /i "%~1"=="--check" set "mode=--check"
where py.exe >nul 2>&1
if errorlevel 1 goto try_python
py -3.13 -I -c "import sys" >nul 2>&1
if errorlevel 1 goto try_python
py -3.13 -I desktop\launch.py %mode%
goto done
:try_python
python -I -c "import sys; sys.exit(sys.version_info[:2] != (3, 13))" >nul 2>&1
if errorlevel 1 (
    echo Install Python 3.13 x64 with the Python launcher, then try again.
    goto failed
)
python -I desktop\launch.py %mode%
:done
if errorlevel 1 goto failed
popd
exit /b 0
:failed
popd
if not defined mode pause
exit /b 1
