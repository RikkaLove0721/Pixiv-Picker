#Requires -Version 5.1
<#
  lib.ps1 —— 公共库（picker.ps1 与 ingest.ps1 都会 dot-source 本文件）

  四块内容：
  1. 配置读写：settings.json
  2. pixiv App API：refresh token -> access token、搜索、取账号信息
  3. refresh token 获取：PKCE 授权码流程
  4. 极简 HTTP 服务：用 TcpListener 自己实现，普通用户就能监听本机端口
     （不用 System.Net.HttpListener，省掉 netsh http add urlacl 那一步）
#>

$script:AppDir       = $PSScriptRoot
$script:SettingsPath = Join-Path $PSScriptRoot 'settings.json'
$script:TokenPath    = Join-Path $PSScriptRoot 'token.txt'
$script:AccessPath   = Join-Path $PSScriptRoot 'access.txt'
$script:LogDir       = Join-Path $PSScriptRoot 'logs'
# 运行时覆盖项（命令行 -Library / -Export 传进来的），不写回 settings.json
$script:SettingsOverride = @{}

$script:PixivClientId     = 'MOBrBDS8blbauoSck0ZfDbtuzpyT'
$script:PixivClientSecret = 'lsACyCD94FhDUtGTXi3QzcFE2uU1hqtDaKeqrdwj'
$script:PixivHashSalt     = '28c1fdd170a5204386cb1313c7077b34f83e4aaf4aa829ce78c231e05b0bae2c'
# 换 token 时的 redirect_uri 必须和授权请求登记的一致，否则报
# "The redirect URI is missing or do not match"：
# 老教程里的 https://app-api.pixiv.net/ 现在会被拒，要用下面这个 callback 地址
$script:PixivRedirectUri  = 'https://app-api.pixiv.net/web/v1/users/auth/pixiv/callback'
$script:AppUA     = 'PixivAndroidApp/5.0.166 (Android 6.0; Pixel C)'
$script:BrowserUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'

$script:AccessToken = $null
$script:AccessExp   = [DateTime]::MinValue

# ---------------------------------------------------------------- 日志
function Write-Log {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null }
        $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Message
        Add-Content -LiteralPath (Join-Path $script:LogDir 'app.log') -Value $line -Encoding UTF8
    } catch { }
}

# ---------------------------------------------------------------- 配置
function Get-AppDir { $script:AppDir }

function Get-Settings {
    $defaults = [ordered]@{
        proxy            = ''
        library          = 'library'
        export           = 'export'
        portPicker       = 8899
        portIngest       = 8790
        viewEdge         = 1600
        thumbEdge        = 400
        jpegViewQuality  = 88
        jpegThumbQuality = 82
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $raw = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in @($defaults.Keys)) {
                $p = $raw.PSObject.Properties[$k]
                if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { $defaults[$k] = $p.Value }
            }
        } catch { }
    }
    $s = [pscustomobject]$defaults
    # 运行时覆盖优先（-Library / -Export），这样不必改 settings.json 也能换个库目录
    foreach ($k in @($script:SettingsOverride.Keys)) {
        if ($k -in @('library', 'export', 'proxy', 'portIngest', 'portPicker')) { $s.$k = $script:SettingsOverride[$k] }
    }
    if (-not [IO.Path]::IsPathRooted([string]$s.library)) { $s.library = Join-Path $script:AppDir ([string]$s.library) }
    if (-not [IO.Path]::IsPathRooted([string]$s.export)) { $s.export = Join-Path $script:AppDir ([string]$s.export) }
    $s
}

function Set-SettingsValue {
    param([string]$Name, $Value)
    $obj = [ordered]@{}
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $raw = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $raw.PSObject.Properties | ForEach-Object { $obj[$_.Name] = $_.Value }
        } catch { }
    }
    $obj[$Name] = $Value
    ($obj | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
}

function Get-LibraryDir { (Get-Settings).library }

function Initialize-LibraryDirs {
    $s = Get-Settings
    foreach ($sub in @('orig', 'view', 'thumb')) {
        $p = Join-Path $s.library $sub
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Force -Path $p | Out-Null }
    }
    $s
}

# ---------------------------------------------------------------- token 存取
function Get-ClientHash {
    param([string]$Text)
    $md5 = [Security.Cryptography.MD5]::Create()
    ([BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text + $script:PixivHashSalt)))).Replace('-', '').ToLower()
}

function New-PixivHeaders {
    $time = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'+00:00'")
    @{
        'X-Client-Time'  = $time
        'X-Client-Hash'  = (Get-ClientHash $time)
        'User-Agent'     = $script:AppUA
        'App-OS'         = 'Android'
        'App-OS-Version' = 'Android 6.0'
        'App-Version'    = '5.0.166'
        'Accept-Language' = 'zh-cn'
    }
}

function Invoke-PixivRest {
    param(
        [string]$Uri,
        [string]$Method = 'GET',
        $Headers = $null,
        [string]$Body = '',
        [string]$Proxy = ''
    )
    $params = @{ Uri = $Uri; Method = $Method; TimeoutSec = 40 }
    if ($Headers) { $params.Headers = $Headers }
    if ($Body) { $params.Body = $Body; $params.ContentType = 'application/x-www-form-urlencoded' }
    if ($Proxy) { $params.Proxy = $Proxy }
    Invoke-RestMethod @params
}

function Test-PixivTokenFile { Test-Path -LiteralPath $script:TokenPath }

function Save-RefreshToken {
    param([string]$RefreshToken)
    $rt = ([string]$RefreshToken).Trim()
    if (-not $rt) { throw 'token 是空的' }
    Set-Content -LiteralPath $script:TokenPath -Value $rt -NoNewline -Encoding ascii
    if (Test-Path -LiteralPath $script:AccessPath) { Remove-Item -LiteralPath $script:AccessPath -Force }
    $script:AccessToken = $null
    $script:AccessExp = [DateTime]::MinValue
}

function Get-PixivAccessToken {
    $s = Get-Settings
    if ($script:AccessToken -and (Get-Date) -lt $script:AccessExp) { return $script:AccessToken }

    if (Test-Path -LiteralPath $script:AccessPath) {
        try {
            $j = Get-Content -LiteralPath $script:AccessPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.token -and $j.expire -and ([DateTimeOffset]::FromUnixTimeSeconds([int64]$j.expire).LocalDateTime -gt (Get-Date).AddMinutes(6))) {
                $script:AccessToken = $j.token
                $script:AccessExp = [DateTimeOffset]::FromUnixTimeSeconds([int64]$j.expire).LocalDateTime
                if ($j.user) { $script:SelfName = [string]$j.user }
                return $script:AccessToken
            }
        } catch { }
    }

    if (-not (Test-Path -LiteralPath $script:TokenPath)) {
        throw '还没有配置 pixiv 令牌：点页面右上角「令牌」按引导获取一次即可'
    }
    $rt = ([string](Get-Content -LiteralPath $script:TokenPath -Raw)).Trim()
    if (-not $rt) { throw 'token.txt 是空的，请重新获取令牌' }

    $body = 'client_id=' + $script:PixivClientId +
            '&client_secret=' + $script:PixivClientSecret +
            '&grant_type=refresh_token' +
            '&refresh_token=' + [uri]::EscapeDataString($rt) +
            '&include_policy=true'
    try {
        $r = Invoke-PixivRest -Uri 'https://oauth.secure.pixiv.net/auth/token' -Method 'POST' -Body $body -Headers (New-PixivHeaders) -Proxy $s.proxy
    } catch {
        throw ('刷新令牌失败（token 失效或网络/代理不通）：' + $_.Exception.Message)
    }
    $script:AccessToken = $r.response.access_token
    $script:AccessExp = (Get-Date).AddMinutes(50)
    if ($r.response.user -and $r.response.user.name) { $script:SelfName = [string]$r.response.user.name }
    @{ token = $script:AccessToken; user = $script:SelfName; expire = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3300 } |
        ConvertTo-Json | Set-Content -LiteralPath $script:AccessPath -Encoding UTF8
    if ($r.response.refresh_token) { Set-Content -LiteralPath $script:TokenPath -Value $r.response.refresh_token -NoNewline -Encoding ascii }
    $script:AccessToken
}

function Invoke-PixivApi {
    param([string]$Uri)
    $s = Get-Settings
    $h = @{
        'Authorization'   = 'Bearer ' + (Get-PixivAccessToken)
        'User-Agent'      = $script:AppUA
        'App-OS'          = 'Android'
        'App-OS-Version'  = 'Android 6.0'
        'App-Version'     = '5.0.166'
        'Accept-Language' = 'zh-cn'
    }
    Invoke-PixivRest -Uri $Uri -Headers $h -Proxy $s.proxy
}

function Get-PixivUser {
    # 顺带验证令牌是否可用：refresh 成功就说明能用，用户信息在令牌响应里（不用再单独请求接口）
    [void](Get-PixivAccessToken)
    $script:SelfName
}

# ---------------------------------------------------------------- PKCE 授权码流程
function New-PkcePair {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 32
    $rng.GetBytes($bytes)
    $verifier = [Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    $sha = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier))
    $challenge = [Convert]::ToBase64String($sha).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    [pscustomobject]@{ verifier = $verifier; challenge = $challenge }
}

function Get-PixivLoginUrl {
    param([string]$Challenge)
    'https://app-api.pixiv.net/web/v1/login?code_challenge=' + $Challenge + '&code_challenge_method=S256&client=pixiv-android'
}

function Get-CodeFromInput {
    param([string]$Raw)
    $t = ([string]$Raw).Trim()
    if (-not $t) { return '' }
    if ($t -match '^[A-Za-z0-9_\-]{16,}$') { return $t }   # 直接粘的授权码
    # 逐层解码：post-redirect 这类中间页会把整条 pixiv:// 塞进 return_to，最多解三层
    for ($i = 0; $i -lt 3; $i++) {
        if ($t -match '(?:^|[?&])code=([A-Za-z0-9_\-]+)') { return $matches[1] }
        try { $d = [uri]::UnescapeDataString($t) } catch { break }
        if ($d -eq $t) { break }
        $t = $d
    }
    ''
}

# ------------------------------------------------ 读浏览器地址栏（Edge / Chrome）
# 为什么要这一步：Chromium 会静默拦截网页 JS 触发的 pixiv:// 跳转，
# 结果就是停在 post-redirect 空白页，协议回调永远不来；但那一刻地址栏里
# 已经带着 code= 了，所以直接读地址栏最稳，不依赖任何协议弹窗。
function Get-BrowserVisibleUrls {
    $out = @()
    try {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes -ErrorAction SilentlyContinue
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $winCond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ClassNameProperty, 'Chrome_WidgetWin_1')
        $editCond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
        $vpProp = [System.Windows.Automation.ValuePattern]::ValueProperty
        foreach ($w in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $winCond)) {
            try { $edits = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCond) } catch { continue }
            foreach ($e in $edits) {
                try { $v = [string]$e.GetCurrentPropertyValue($vpProp) } catch { continue }
                if ($v -and ($v -match 'pixiv|pixiv\.net')) { $out += $v }
            }
        }
    } catch { }
    $out
}

# ------------------------------------------------ PKCE 交接文件（给 pixiv:// 协议回调脚本读）
function Get-PkceHandoffPath {
    Join-Path ([IO.Path]::GetTempPath()) 'pixiv-picker-pkce.json'
}
# 存的是一个列表（最新的在前），而不是单个槽位：
# 多个窗口先后点了「登录」，每个 verifier 都留着，回调来时挨个试，谁匹配就用谁
function Get-PkceHandoffRaw {
    $p = Get-PkceHandoffPath
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try {
        $j = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $raw = @()
        if ($j.items) { $raw = @($j.items) }
        elseif ($j.verifier) { $raw = @($j) }      # 兼容旧格式（单槽）
        $out = @()
        foreach ($it in $raw) {
            if (-not $it.verifier) { continue }
            $time = $null
            if ($it.time) { try { $time = [datetime]::Parse([string]$it.time) } catch { } }
            if ($time -and (((Get-Date) - $time).TotalMinutes -gt 25)) { continue }   # 授权码 30 分钟失效，留点余量
            $out += [pscustomobject]@{ verifier = [string]$it.verifier; time = $time }
        }
        return $out
    } catch { return @() }
}
function Get-PkceHandoffList {
    @(Get-PkceHandoffRaw | ForEach-Object { $_.verifier })
}
function Add-PkceHandoff {
    param([string]$Verifier)
    if (-not $Verifier) { return }
    $items = @()
    foreach ($it in @(Get-PkceHandoffRaw)) {
        if ($it.verifier -eq $Verifier) { continue }
        $items += @{ verifier = $it.verifier; time = $(if ($it.time) { $it.time.ToString('o') } else { (Get-Date).ToString('o') }) }
    }
    $items = @(@{ verifier = $Verifier; time = (Get-Date).ToString('o') }) + $items
    if ($items.Count -gt 8) { $items = $items[0..7] }
    @{ items = @($items) } | ConvertTo-Json -Depth 4 -Compress |
        Set-Content -LiteralPath (Get-PkceHandoffPath) -Encoding utf8
}
function Set-PkceHandoff {
    param([string]$Verifier)
    Add-PkceHandoff -Verifier $Verifier
}
function Get-PkceHandoff {
    $l = @(Get-PkceHandoffList)
    if ($l.Count -eq 0) { return '' }
    return $l[0]
}
function Clear-PkceHandoff {
    $p = Get-PkceHandoffPath
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}

function Convert-PixivCodeToRefreshToken {
    param([string]$Code, [string]$Verifier)
    $s = Get-Settings
    # 候选 verifier：先给的那个，再补上交接文件里所有还在有效期内的（最新在前）
    $cands = @()
    if ($Verifier) { $cands += $Verifier }
    foreach ($v in @(Get-PkceHandoffList)) { if ($cands -notcontains $v) { $cands += $v } }
    if ($cands.Count -eq 0) { throw '找不到这次登录的 code_verifier（会话超过 25 分钟或没从本机发起），请重新获取令牌' }

    $lastErr = ''
    foreach ($v in $cands) {
        $body = 'client_id=' + $script:PixivClientId +
                '&client_secret=' + $script:PixivClientSecret +
                '&code=' + [uri]::EscapeDataString($Code) +
                '&code_verifier=' + [uri]::EscapeDataString($v) +
                '&grant_type=authorization_code' +
                '&include_policy=true' +
                '&redirect_uri=' + [uri]::EscapeDataString($script:PixivRedirectUri)
        try {
            $r = Invoke-PixivRest -Uri 'https://oauth.secure.pixiv.net/auth/token' -Method 'POST' -Body $body -Headers (New-PixivHeaders) -Proxy $s.proxy
            if ($r.response.refresh_token) { return [string]$r.response.refresh_token }
            $lastErr = '响应里没有 refresh_token'
        } catch {
            $lastErr = [string]$_.Exception.Message
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                $d = ([string]$_.ErrorDetails.Message) -replace '\s+', ' '
                if ($d.Length -gt 200) { $d = $d.Substring(0, 200) }
                $lastErr = $lastErr + ' | ' + $d
            }
        }
    }
    throw ('用授权码换令牌失败（授权码只能用一次、且 30 分钟内有效，请重新登录获取）：' + $lastErr)
}

# ---------------------------------------------------------------- 日期工具
function ConvertTo-IsoDate {
    param([string]$Text)
    if (-not $Text) { return '' }
    if ($Text -match '^(\d{4})-(\d{2})-(\d{2})') { return $matches[1] + '-' + $matches[2] + '-' + $matches[3] }
    if ($Text -match '^(\d{1,2})/(\d{1,2})/(\d{4})') { return $matches[3] + '-' + $matches[1].PadLeft(2, '0') + '-' + $matches[2].PadLeft(2, '0') }
    ''
}

# ---------------------------------------------------------------- HTTP 响应构造
function New-TextResponse {
    param([string]$Text, [string]$Type = 'text/html; charset=utf-8', [int]$Code = 200)
    @{ status = $Code; type = $Type; bytes = [Text.Encoding]::UTF8.GetBytes($Text) }
}

function New-JsonResponse {
    param($Object, [int]$Code = 200)
    if ($Object -is [string]) { return New-TextResponse $Object 'application/json; charset=utf-8' $Code }
    New-TextResponse ($Object | ConvertTo-Json -Depth 8 -Compress) 'application/json; charset=utf-8' $Code
}

function New-ErrorResponse {
    param([string]$Message, [int]$Code = 500)
    New-JsonResponse @{ error = $Message } $Code
}

function New-FileResponse {
    param([string]$Path, [string]$Type)
    $bytes = [IO.File]::ReadAllBytes($Path)
    @{ status = 200; type = $Type; bytes = $bytes }
}

function Test-ImageFile {
    # 判断磁盘上这个文件是不是真图片：代理抽风时 curl 可能存下错误页或 0 字节，
    # 只按"文件存在"就当成功，破图会被永久缓存住
    param([string]$Path, [int]$MinBytes = 1024)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $false }
        if ((Get-Item -LiteralPath $Path).Length -lt $MinBytes) { return $false }
        $fs = [IO.File]::OpenRead($Path)
        try {
            $b = New-Object byte[] 12
            $n = $fs.Read($b, 0, 12)
        } finally { $fs.Close() }
        if ($n -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xD8) { return $true }
        if ($n -ge 4 -and $b[0] -eq 0x89 -and $b[1] -eq 0x50) { return $true }
        if ($n -ge 12 -and [Text.Encoding]::ASCII.GetString($b, 8, 4) -eq 'WEBP') { return $true }
        return $false
    } catch { return $false }
}

function Get-ContentTypeByExt {    param([string]$Path)
    switch ([IO.Path]::GetExtension($Path).ToLower()) {
        '.jpg'  { 'image/jpeg' }
        '.jpeg' { 'image/jpeg' }
        '.png'  { 'image/png' }
        '.gif'  { 'image/gif' }
        '.webp' { 'image/webp' }
        '.css'  { 'text/css; charset=utf-8' }
        '.js'   { 'application/javascript; charset=utf-8' }
        default { 'application/octet-stream' }
    }
}

function Split-RawUrl {
    param([string]$RawUrl)
    $path = $RawUrl
    $query = ''
    $i = $RawUrl.IndexOf('?')
    if ($i -ge 0) { $path = $RawUrl.Substring(0, $i); $query = $RawUrl.Substring($i + 1) }
    $dict = @{}
    if ($query) {
        foreach ($kv in $query.Split('&')) {
            if (-not $kv) { continue }
            $p = $kv.Split('=', 2)
            $k = [uri]::UnescapeDataString($p[0].Replace('+', ' '))
            $v = if ($p.Count -gt 1) { [uri]::UnescapeDataString($p[1].Replace('+', ' ')) } else { '' }
            $dict[$k] = $v
        }
    }
    [pscustomobject]@{ path = [uri]::UnescapeDataString($path); query = $dict }
}

# ---------------------------------------------------------------- 极简 HTTP 服务
function Write-MiniHttpResponse {
    param($Stream, $Resp)
    if (-not $Resp) { $Resp = New-TextResponse 'empty' 'text/plain; charset=utf-8' 500 }
    $status = [int]$Resp.status
    $reason = switch ($status) {
        200 { 'OK' }
        204 { 'No Content' }
        400 { 'Bad Request' }
        404 { 'Not Found' }
        500 { 'Internal Server Error' }
        504 { 'Gateway Timeout' }
        default { 'OK' }
    }
    $bytes = [byte[]]$Resp.bytes
    if ($null -eq $bytes) { $bytes = New-Object byte[] 0 }
    $head = "HTTP/1.1 $status $reason`r`n" +
            "Content-Type: $($Resp.type)`r`n" +
            "Content-Length: $($bytes.Length)`r`n" +
            "Cache-Control: no-store`r`n" +
            "Connection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    if ($bytes.Length -gt 0) { $Stream.Write($bytes, 0, $bytes.Length) }
    $Stream.Flush()
}

function Invoke-MiniHttpConnection {
    # 返回值：处理完返回 $null；如果 handler 返回 defer，则把连接交回去让调用方挂着（异步），返回值里带 stream
    param($Client, [scriptblock]$Handler)
    $stream = $null
    try {
        $Client.ReceiveTimeout = 8000
        $Client.SendTimeout = 30000
        $stream = $Client.GetStream()

        # 逐字节读请求头，读到空行（\r\n\r\n）为止
        $acc = New-Object 'System.Collections.Generic.List[byte]'
        $one = New-Object byte[] 1
        $hdrEnd = -1
        while ($true) {
            $n = $stream.Read($one, 0, 1)
            if ($n -le 0) { return $null }
            $acc.Add($one[0])
            $c = $acc.Count
            if ($c -ge 4 -and $acc[$c - 1] -eq 10 -and $acc[$c - 2] -eq 13 -and $acc[$c - 3] -eq 10 -and $acc[$c - 4] -eq 13) { $hdrEnd = $c; break }
            if ($c -gt 65536) { return $null }
        }

        $headText = [Text.Encoding]::ASCII.GetString($acc.ToArray(), 0, $hdrEnd)
        $lines = $headText -split "`r`n"
        $requestLine = $lines[0]
        if (-not $requestLine) { return $null }
        $parts = $requestLine.Split(' ')
        if ($parts.Count -lt 2) { return $null }
        $method = $parts[0].ToUpper()
        $rawUrl = $parts[1]

        $headers = @{}
        for ($i = 1; $i -lt $lines.Count; $i++) {
            $ln = $lines[$i]
            if (-not $ln) { continue }
            $sep = $ln.IndexOf(':')
            if ($sep -gt 0) { $headers[$ln.Substring(0, $sep).Trim().ToLower()] = $ln.Substring($sep + 1).Trim() }
        }

        # 按字节读 body（Content-Length 是字节数，不能按字符读，否则中文会被截断）
        $len = 0
        if ($headers.ContainsKey('content-length')) { [void][int]::TryParse([string]$headers['content-length'], [ref]$len) }
        $body = ''
        if ($len -gt 0) {
            $buf = New-Object byte[] $len
            $read = 0
            while ($read -lt $len) {
                $n = $stream.Read($buf, $read, $len - $read)
                if ($n -le 0) { break }
                $read += $n
            }
            $body = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
        }

        $resp = & $Handler $method $rawUrl $body
        if ($resp -and $resp.defer) {
            # 交给服务循环挂着，等子进程（通常是 curl 抓图）完成后再写响应
            $resp.stream = $stream
            return $resp
        }
        Write-MiniHttpResponse -Stream $stream -Resp $resp
        return $null
    } catch {
        # 浏览器提前断连（换标签、刷新）会走到这里，不算错误
        return $null
    }
}

function Start-MiniHttpServer {
    param(
        [int]$Port,
        [scriptblock]$Handler,
        [scriptblock]$Idle,
        [int]$IdleIntervalMs = 120,
        [int]$MaxParked = 24,
        [int]$ParkTimeoutSec = 45
    )
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
    try {
        $listener.Start()
    } catch {
        throw ('端口 ' + $Port + ' 起不来：' + $_.Exception.Message + '（可能已被占用，改 settings.json 里的端口或先跑 stop.bat）')
    }
    $parked = New-Object System.Collections.ArrayList

    try {
        while ($true) {
            # 1) 先收尾异步请求：谁抓完了就给谁回图，这样多张图能并行抓，不再一张张排队
            if ($parked.Count -gt 0) {
                foreach ($job in @($parked)) {
                    $done = $false
                    try { $done = $job.proc.HasExited } catch { $done = $true }
                    $late = ((Get-Date) - $job.started).TotalSeconds -gt $ParkTimeoutSec
                    if (-not $done -and -not $late) { continue }
                    if ($late -and -not $done) { try { $job.proc.Kill() } catch { } }

                    $resp = $null
                    try { $resp = & $job.finish $job } catch { $resp = New-TextResponse 'fail' 'text/plain; charset=utf-8' 500 }
                    if ($late -and -not $done) { $resp = New-TextResponse 'timeout' 'text/plain; charset=utf-8' 504 }
                    try { Write-MiniHttpResponse -Stream $job.stream -Resp $resp } catch { }
                    try { $job.client.Close() } catch { }
                    [void]$parked.Remove($job)
                }
            }

            # 2) 接新请求
            if ($listener.Pending()) {
                $client = $listener.AcceptTcpClient()
                $park = $null
                try {
                    if ($parked.Count -lt $MaxParked) {
                        $park = Invoke-MiniHttpConnection $client $Handler
                    } else {
                        # 挂起的太多了，直接回忙，避免连接堆积
                        try {
                            Write-MiniHttpResponse -Stream ($client.GetStream()) -Resp (New-TextResponse 'busy' 'text/plain; charset=utf-8' 504)
                        } catch { }
                    }
                } catch {
                    Write-Log ('处理请求出错：' + $_.Exception.Message)
                }
                if ($park) {
                    $park.client = $client
                    [void]$parked.Add($park)
                } else {
                    try { $client.Close() } catch { }
                }
                continue
            }

            # 3) 空档做后台活（下载队列），没活就小睡一会儿
            $worked = $false
            if ($Idle) {
                try {
                    $res = @(& $Idle)
                    foreach ($x in $res) { if ($x -is [bool] -and $x) { $worked = $true } }
                } catch { Write-Log ('后台任务出错：' + $_.Exception.Message) }
            }
            if (-not $worked) {
                if ($parked.Count -gt 0) { Start-Sleep -Milliseconds 25 } else { Start-Sleep -Milliseconds $IdleIntervalMs }
            }
        }
    } finally {
        foreach ($job in @($parked)) { try { $job.client.Close() } catch { } }
        try { $listener.Stop() } catch { }
    }
}
