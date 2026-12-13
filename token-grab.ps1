# pixiv 令牌抓取：打开登录页后自动从浏览器地址栏取授权码，换成 refresh token 存进 token.txt
#
# 用法：
#   双击 获取令牌.bat            -> 生成 PKCE、开登录页、自动盯地址栏，抓到码就换令牌
#   -Handle "<pixiv://...>"      -> 系统协议回调（次要通道，浏览器允许跳转时才会走这里）
#   -Uninstall                   -> 注销 pixiv:// 协议

param(
    [string]$Handle = '',
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
. (Join-Path $here 'lib.ps1')

$protoRoot = 'HKCU:\Software\Classes\pixiv'
$psExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$selfPath  = Join-Path $here 'token-grab.ps1'

function Write-TokenLog([string]$Text) {
    try {
        $dir = Join-Path $here 'logs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath (Join-Path $dir 'token.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Text) -Encoding utf8
    } catch { }
}

function Show-Tip([string]$Text, [int]$Icon = 64) {
    try {
        $sh = New-Object -ComObject WScript.Shell
        [void]$sh.Popup($Text, 10, 'pixiv 选图 · 令牌', $Icon)
    } catch { }
    Write-Host $Text
}

function Install-PixivProtocol {
    New-Item -Path $protoRoot -Force | Out-Null
    New-ItemProperty -Path $protoRoot -Name '(default)' -Value 'URL:pixiv 选图回调' -PropertyType String -Force | Out-Null
    New-ItemProperty -Path $protoRoot -Name 'URL Protocol' -Value '' -PropertyType String -Force | Out-Null
    $cmdKey = Join-Path $protoRoot 'shell\open\command'
    New-Item -Path $cmdKey -Force | Out-Null
    $cmd = '"' + $psExe + '" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $selfPath + '" -Handle "%1"'
    New-ItemProperty -Path $cmdKey -Name '(default)' -Value $cmd -PropertyType String -Force | Out-Null
}

function Test-PixivProtocol {
    try {
        $v = (Get-ItemProperty -Path (Join-Path $protoRoot 'shell\open\command') -ErrorAction Stop).'(default)'
        return [bool]($v -and $v -like ('*' + $selfPath + '*'))
    } catch { return $false }
}

# 拿到授权码后的收尾：换 token -> 存盘 -> 让选图页重新加载
function Complete-Login {
    param([string]$Code, [string]$From)
    if (-not $Code) { return $false }
    try {
        $rt = Convert-PixivCodeToRefreshToken -Code $Code
        Save-RefreshToken $rt
        Clear-PkceHandoff
        $user = ''
        try { $user = [string](Get-PixivUser) } catch { }
        try {
            $s = Get-Settings
            Invoke-RestMethod -Uri ('http://127.0.0.1:' + $s.portPicker + '/api/token/reload') -Method Post -TimeoutSec 5 | Out-Null
        } catch { }
        Write-TokenLog ('令牌已保存（来源：' + $From + '）' + $(if ($user) { '：' + $user } else { '' }))
        Show-Tip ('令牌已保存' + $(if ($user) { "，登录为 $user" } else { '' }) + '。可以回到选图页开始用了。')
        return $true
    } catch {
        Write-TokenLog ('换令牌失败（来源：' + $From + '）：' + $_.Exception.Message)
        return $false
    }
}

# ---------------------------------------------------------------- 注销
if ($Uninstall) {
    if (Test-Path $protoRoot) { Remove-Item -Path $protoRoot -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host 'pixiv:// 协议已注销。'
    exit 0
}

# ---------------------------------------------------------------- 回调模式（浏览器把 pixiv:// 交给系统时）
if ($Handle) {
    Write-TokenLog ('收到协议回调：' + $Handle)
    $code = Get-CodeFromInput $Handle
    if (-not $code) {
        Write-TokenLog '协议回调里没有 code'
        Show-Tip '协议回调里没有授权码。把登录后浏览器地址栏那一整串复制到选图页的令牌弹窗里也行。' 48
        exit 1
    }
    if (Complete-Login -Code $code -From '协议回调') { exit 0 }
    Show-Tip '换令牌失败：这个授权码可能已经过期或被用过了。重新运行「获取令牌.bat」再来一次。' 16
    exit 1
}

# ---------------------------------------------------------------- 正常模式
if (-not (Test-PixivProtocol)) {
    try {
        Install-PixivProtocol
        Write-TokenLog '已注册 pixiv:// 协议（HKCU）'
    } catch {
        Write-TokenLog ('注册协议失败（不影响，走地址栏兜底）：' + $_.Exception.Message)
    }
}

$pair = New-PkcePair
Add-PkceHandoff $pair.verifier
$url = Get-PixivLoginUrl $pair.challenge

$tokenPath = $script:TokenPath
$before = if (Test-Path -LiteralPath $tokenPath) { (Get-Item -LiteralPath $tokenPath).LastWriteTimeUtc } else { [datetime]::MinValue }

Write-Host ''
Write-Host '==============================================' -ForegroundColor Cyan
Write-Host ' 1. 接下来会打开 pixiv 登录页，正常登录'
Write-Host ' 2. 登录完成后页面可能是空白的，别管它，也别急着关'
Write-Host ' 3. 本窗口会自动从地址栏读出授权码并写入令牌'
Write-Host '==============================================' -ForegroundColor Cyan
Write-Host ''
Write-Host ('登录页：' + $url)
Write-Host ''
Write-Host '正在等待登录结果（最多 10 分钟，关掉本窗口即取消）…' -ForegroundColor DarkGray
Write-Host ''

try { Start-Process $url } catch { Write-Host ('打开浏览器失败，请手动复制上面的链接：' + $_.Exception.Message) }

$tried = @()
$deadline = (Get-Date).AddMinutes(10)
$ok = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2

    # 通道一：协议回调（另一个进程写好了 token.txt）
    if (Test-Path -LiteralPath $tokenPath) {
        if ((Get-Item -LiteralPath $tokenPath).LastWriteTimeUtc -gt $before) { $ok = $true; break }
    }

    # 通道二：直接读浏览器地址栏
    foreach ($u in @(Get-BrowserVisibleUrls)) {
        $c = Get-CodeFromInput $u
        if (-not $c) { continue }
        if ($tried -contains $c) { continue }
        $tried += $c
        Write-Host ''
        Write-Host '从地址栏抓到授权码，正在换令牌…' -ForegroundColor Yellow
        if (Complete-Login -Code $c -From '地址栏') { $ok = $true; break }
        Write-Host '这个码没换成，继续等（可能是旧页面里的过期码）。' -ForegroundColor DarkYellow
    }
    if ($ok) { break }

    if (-not (Get-PkceHandoff)) { break }   # 会话过期或已被处理
    Write-Host '.' -NoNewline
}

Write-Host ''
if ($ok) {
    $user = ''
    try { $user = [string](Get-PixivUser) } catch { }
    Write-Host ('令牌已保存' + $(if ($user) { "，登录为 $user" } else { '' }) + '。') -ForegroundColor Green
    Write-Host '回到选图页刷新一下即可开始用。'
} else {
    Write-Host '没有换到令牌。常见原因：' -ForegroundColor Yellow
    Write-Host '  · 登录没走完，或登录用了别的浏览器窗口（要在这个脚本打开的窗口里登录）'
    Write-Host '  · 授权码超过 30 分钟失效 → 重新双击「获取令牌.bat」'
    Write-Host '  · 都失败的话：登录后把浏览器地址栏那一整串复制到选图页的令牌弹窗里，一样能用'
    Write-Host ''
    Write-Host ('日志：' + (Join-Path $here 'logs\token.log'))
}
