@echo off
setlocal
chcp 936 >nul
cd /d "%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
title pixiv 选图 - 停止
echo 正在停止选图端（8899）与下载端（8790）...
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'powershell.exe' -and ($_.CommandLine -like '*picker.ps1*' -or $_.CommandLine -like '*ingest.ps1*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }" >nul 2>&1
rem 下载中的 curl 是独立进程：父脚本被杀后它还会继续攥着 .part 文件，必须一起收掉，否则下次下载会报“文件正由另一进程使用”
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'curl.exe' -and $_.CommandLine -like '*library\orig*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }" >nul 2>&1
ping -n 3 127.0.0.1 >nul
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "foreach($p in 8899,8790){ $b=$false; try{ $c=New-Object Net.Sockets.TcpClient; $c.Connect('127.0.0.1',$p); $b=$true; $c.Close() }catch{}; if($b){ Write-Host ('  port '+$p+' busy') } else { Write-Host ('  port '+$p+' free') } }"
echo.
echo 停止完成。如果上面还是 busy，说明占端口的是别的程序。
echo （如果是旧版采集器占着，去 01-采集器 双击 stop.bat 停它）
ping -n 3 127.0.0.1 >nul
exit /b 0