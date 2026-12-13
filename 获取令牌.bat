@echo off
setlocal
chcp 936 >nul
cd /d "%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
title pixiv —°Õº - ªÒ»°¡Ó≈∆
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "token-grab.ps1"
echo.
pause
