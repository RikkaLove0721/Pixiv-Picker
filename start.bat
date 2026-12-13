@echo off
setlocal
chcp 936 >nul
cd /d "%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "TMPF=%TEMP%\pixiv-picker-url.txt"
title pixiv 选图 - 正在启动
echo [1/4] 清理旧实例...
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'powershell.exe' -and ($_.CommandLine -like '*picker.ps1*' -or $_.CommandLine -like '*ingest.ps1*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }" >nul 2>&1
ping -n 2 127.0.0.1 >nul
echo [2/4] 检查端口...
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "try{$s=Get-Content -Raw 'settings.json'|ConvertFrom-Json}catch{$s=[pscustomobject]@{portPicker=8899}}; $p=[int]$s.portPicker; $busy=$false; try{ $c=New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1',$p); $busy=$true; $c.Close() }catch{}; if($busy){ exit 2 } else { exit 0 }"
if errorlevel 2 goto busy
echo [3/4] 启动下载端和选图端...
start "" /min "%PS%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File "%~dp0ingest.ps1" -NoOpen
start "" /min "%PS%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File "%~dp0picker.ps1" -NoOpen
echo [4/4] 等待选图页就绪...
if exist "%TMPF%" del "%TMPF%" >nul 2>&1
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "try{$s=Get-Content -Raw 'settings.json'|ConvertFrom-Json}catch{$s=[pscustomobject]@{portPicker=8899}}; $base='http://127.0.0.1:'+$s.portPicker; $ok=$false; for($i=0;$i -lt 40;$i++){ try{ $r=Invoke-WebRequest -Uri ($base+'/api/ping') -UseBasicParsing -TimeoutSec 2; if($r.StatusCode -eq 200 -and $r.Content -match 'pixiv-picker'){ $ok=$true; break } }catch{}; Start-Sleep -Milliseconds 500 }; if($ok){ [IO.File]::WriteAllText('%TMPF%',$base+'/'); exit 0 } else { exit 1 }"
if errorlevel 1 goto fail
set "URL="
set /p URL=<"%TMPF%"
del "%TMPF%" >nul 2>&1
title pixiv 选图 - 已启动
echo 已启动：%URL%
start "" "%URL%"
ping -n 3 127.0.0.1 >nul
exit /b 0
:busy
title pixiv 选图 - 端口被占用
echo.
echo 端口被占用：选图端要用的端口已经有一个程序在监听，本软件起不来。
echo 最常见的原因：另一个版本的选图工具（比如老版的 选图工具.bat）还开着。
echo 处理办法：把它关掉再双击本文件；或者改 settings.json 里的 portPicker 换一个端口。
echo.
pause
exit /b 2
:fail
title pixiv 选图 - 启动失败
echo.
echo 启动失败：服务没在预期端口上起来。明细看 logs\app.log。
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'powershell.exe' -and ($_.CommandLine -like '*picker.ps1*' -or $_.CommandLine -like '*ingest.ps1*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }" >nul 2>&1
pause
exit /b 1
