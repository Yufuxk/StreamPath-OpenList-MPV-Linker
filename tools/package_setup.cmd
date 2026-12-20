@echo off
setlocal
set "PSModulePath="
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0package_setup.ps1" %*
set "PACKAGE_RESULT=%ERRORLEVEL%"
pause
exit /b %PACKAGE_RESULT%
