@echo off
setlocal
chcp 65001 >nul
"%~dp0patos.exe" install
set "result=%ERRORLEVEL%"
pause
exit /b %result%
