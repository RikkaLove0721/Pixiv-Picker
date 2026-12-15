#Requires -Version 5.1
<#
  picker.ps1 —— 选图端（默认 http://127.0.0.1:8899）

  输标签 -> 出缩略图墙 -> 勾选 -> 入队，然后把活交给 ingest.ps1 去下载。
  首次使用没有令牌时，页面右上角「令牌」会带你走一遍 pixiv 授权的流程。
#>

param(
    [int]$Port = 0,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

$settings = Get-Settings
if ($Port -le 0) { $Port = [int]$settings.portPicker }
$ingestPort = [int]$settings.portIngest
$thumbCacheDir = Join-Path $env:TEMP 'pixiv-picker-thumbs'
if (-not (Test-Path -LiteralPath $thumbCacheDir)) { New-Item -ItemType Directory -Force -Path $thumbCacheDir | Out-Null }

$script:SearchCache = @{}
$script:TrendCache = @{}
$script:Pkce = $null
$script:SelfName = ''
$script:TokenWait = $null
# 抓缩略图必须带浏览器 UA：i.pximg.net 对空 UA 时灵时不灵，会表现成"图刷不出来"
$script:BrowserUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'

# ---------------------------------------------------------------- 一键获取令牌
# 思路：服务端生成 PKCE + 打开登录页，然后借用主循环的空档（-Idle）每 2 秒读一次
# 浏览器地址栏，看到 code= 就自己换令牌。不依赖 pixiv:// 协议回调——Chromium 会把
# 网页脚本触发的自定义协议跳转静默丢掉，那条路在 Edge/Chrome 上不可靠。
function Start-TokenAutoWait {
    $pair = New-PkcePair
    try { Add-PkceHandoff $pair.verifier } catch { }
    $url = Get-PixivLoginUrl $pair.challenge
    try { Start-Process $url } catch {
        return [pscustomobject]@{ error = ('打不开浏览器：' + $_.Exception.Message); url = $url }
    }
    $script:TokenWait = [pscustomobject]@{
        deadline = (Get-Date).AddMinutes(10)
        tried    = @()
        msg      = '登录页已打开，正在盯地址栏…'
        saved    = $false
        lastScan = [datetime]::MinValue
        url      = $url
    }
    Write-Log '界面里点了「一键获取令牌」，已打开登录页'
    return [pscustomobject]@{ error = ''; url = $url }
}

function Update-TokenWait {
    $w = $script:TokenWait
    if (-not $w -or $w.saved) { return $false }
    if ((Get-Date) -gt $w.deadline) {
        $w.msg = '等了 10 分钟没拿到授权码，点「一键获取令牌」重来一次'
        $script:TokenWait = $null
        return $false
    }
    if (((Get-Date) - $w.lastScan).TotalSeconds -lt 2) { return $false }
    $w.lastScan = Get-Date

    foreach ($u in @(Get-BrowserVisibleUrls)) {
        $c = Get-CodeFromInput $u
        if (-not $c) { continue }
        if ($w.tried -contains $c) { continue }
        $w.tried += $c
        $w.msg = '从地址栏抓到授权码，正在换令牌…'
        try {
            $rt = Convert-PixivCodeToRefreshToken -Code $c
            Save-RefreshToken $rt
            Clear-PkceHandoff
            $script:SelfName = [string](Get-PixivUser)
            $w.saved = $true
            $w.msg = '令牌已保存' + $(if ($script:SelfName) { '，登录为 ' + $script:SelfName } else { '' })
            Write-Log ('界面一键获取成功：' + $script:SelfName)
            return $true
        } catch {
            $w.msg = '这个码没换成：' + $_.Exception.Message
            Write-Log ('界面一键获取失败：' + $_.Exception.Message)
        }
        return $true
    }
    return $false
}

# ---------------------------------------------------------------- 搜索
function Resolve-PageFiles {
    param($Item)
    $out = @()
    if ($Item.meta_pages -and @($Item.meta_pages).Count -gt 0) {
        foreach ($p in $Item.meta_pages) { if ($p.image_urls.original) { $out += $p.image_urls.original } }
    }
    if ($out.Count -eq 0) {
        # meta_pages 有时是空的：拿单图地址把 _p0 换成 _p1…_pN 推后续页
        $single = $Item.meta_single_page.original_image_url
        if ($single) {
            $count = [int]$Item.page_count
            if ($count -gt 1 -and $count -le 30 -and $single -match '_p0\.') {
                for ($i = 0; $i -lt $count; $i++) {
                    $out += ($single -replace '_p0\.', ('_p' + $i + '.'))
                }
            } else {
                $out += $single
            }
        }
    }
    $out
}

function Search-PixivTag {
    param(
        [string]$Tag,
        [string]$From,
        [int]$Want,
        [string]$Type,
        [string]$R18,
        [int]$MinBookmarks,
        [string]$Ai = '',
        # 分批抓：前端先要一轮 50 页，攒不够再带着 next 过来续下一轮
        [string]$Next = '',
        [int]$Scanned = 0,
        [int]$PageBudget = 50,
        [int]$Cap = 500
    )

    # 给了起点日期 -> 按时间正序从该日往后取；没给 -> 按最新往回取
    $asc = [bool]$From
    $sort = if ($asc) { 'date_asc' } else { 'date_desc' }

    if ($Next) {
        $url = $Next
    } else {
        $word = [uri]::EscapeDataString($Tag)
        $url = 'https://app-api.pixiv.net/v1/search/illust?word=' + $word +
               '&search_target=partial_match_for_tags&sort=' + $sort + '&filter=for_android'
        if ($From) { $url += '&start_date=' + $From }
    }

    $list = New-Object System.Collections.ArrayList
    if ($PageBudget -lt 1) { $PageBudget = 50 }
    if ($PageBudget -gt 500) { $PageBudget = 500 }
    if ($Cap -lt 1) { $Cap = 500 }

    $deadline = (Get-Date).AddSeconds(75)
    $capped = $false
    $exhausted = $false
    $round = 0

    for ($p = 1; $p -le $PageBudget; $p++) {
        if ($list.Count -ge $Want) { break }
        if (($Scanned + $round) -ge $Cap) { $capped = $true; break }
        if ((Get-Date) -gt $deadline) { $capped = $true; break }
        if (-not $url) { $exhausted = $true; break }

        $res = Invoke-PixivApi $url
        $round++
        $pageIllusts = @($res.illusts)
        if ($pageIllusts.Count -eq 0) { $exhausted = $true; $url = ''; break }

        foreach ($it in $pageIllusts) {
            if ($list.Count -ge $Want) { break }

            $iso = ConvertTo-IsoDate ([string]$it.create_date)
            if (-not $iso) { continue }
            if ($From -and $iso -lt $From) { continue }      # 起点之前的一律不要
            if ($it.type -eq 'ugoira') { continue }          # 动图是 zip 帧包，这里直接跳过
            if ($Type -eq 'illust' -and [string]$it.type -ne 'illust') { continue }
            if ($Type -eq 'manga'  -and [string]$it.type -ne 'manga')  { continue }
            $isR18 = ([int]$it.x_restrict -gt 0)
            if ($R18 -eq 'no'  -and $isR18)  { continue }
            if ($R18 -eq 'yes' -and (-not $isR18)) { continue }
            if ($MinBookmarks -gt 0 -and [int]$it.total_bookmarks -lt $MinBookmarks) { continue }
            # illust_ai_type：1 = 非 AI，2 = AI（接口不支持按 AI 过滤，只能本地筛）
            $isAi = ([int]$it.illust_ai_type -eq 2)
            if ($Ai -eq 'ai'   -and (-not $isAi)) { continue }
            if ($Ai -eq 'noai' -and $isAi)        { continue }

            $files = @(Resolve-PageFiles $it)
            if (-not $files -or $files.Count -eq 0) { continue }
            $thumb = $it.image_urls.large
            if (-not $thumb) { continue }
            # 每页一张小图：只拿到第一页的话，用户没法预览后面几页再决定下哪张
            # 注意变量名别用 $p：外层翻页循环用的就是 $p，被覆盖后会报 "++ 运算符仅适用于数字"
            $thumbs = @()
            if ($it.meta_pages -and @($it.meta_pages).Count -gt 0) {
                foreach ($pg in $it.meta_pages) {
                    if ($pg.image_urls.large) { $thumbs += [string]$pg.image_urls.large }
                    elseif ($pg.image_urls.original) { $thumbs += [string]$pg.image_urls.original }
                    else { $thumbs += '' }
                }
            }
            if ($thumbs.Count -eq 0) { $thumbs = @($thumb) }

            $row = [pscustomobject]@{
                id        = [string]$it.id
                title     = [string]$it.title
                author    = [string]$it.user.name
                authorId  = [string]$it.user.id
                bookmarks = [int]$it.total_bookmarks
                views     = [int]$it.total_view
                pages     = [int]$it.page_count
                r18       = $isR18
                ai        = $isAi
                type      = [string]$it.type
                date      = $iso.Replace('-', '.')
                dateISO   = $iso
                tags      = @($it.tags | ForEach-Object { $_.name })
                files     = $files
                thumbs    = $thumbs
                img       = $thumb
            }
            $script:SearchCache[$row.id] = $row
            [void]$list.Add($row)
        }

        if (-not $res.next_url) { $exhausted = $true; $url = ''; break }
        $url = [string]$res.next_url
    }
    if (-not $exhausted -and -not $url) { $exhausted = $true }
    if (-not $exhausted -and $capped -and -not $url) { $exhausted = $true }
    @{
        items     = $list.ToArray()
        capped    = $capped          # 本轮被时间/页数上限打断，还有下一页可以续
        exhausted = $exhausted       # 已经翻到底（没有下一页了）
        pages     = $round           # 本轮翻了多少页
        scanned   = ($Scanned + $round)
        next      = $(if ($exhausted) { '' } else { $url })
    }
}

# ---------------------------------------------------------------- 页面
$html = @'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>pixiv 选图</title>
<style>
*{box-sizing:border-box}
body{margin:0;background:#14131c;color:#eee;font:14px/1.5 system-ui,"Microsoft YaHei",sans-serif}
header{position:sticky;top:0;z-index:9;background:#1d1b29;padding:12px 16px;display:flex;gap:10px;align-items:center;flex-wrap:wrap;border-bottom:1px solid #2e2b40}
input[type=text]{background:#26243a;border:1px solid #3b3757;color:#fff;padding:8px 12px;border-radius:8px;width:240px;font-size:14px}
select{background:#26243a;border:1px solid #3b3757;color:#fff;padding:8px;border-radius:8px}
button{background:#6c63ff;color:#fff;border:0;padding:9px 16px;border-radius:8px;cursor:pointer;font-size:14px}
button:disabled{opacity:.5;cursor:default}
button.ghost{background:#2b2842}
button.sm{padding:6px 12px;font-size:13px}
#grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:14px;padding:16px 16px 90px}
.card{background:#1e1c2b;border:2px solid transparent;border-radius:12px;overflow:hidden;cursor:pointer;position:relative}
.card.on{border-color:#6c63ff;box-shadow:0 0 0 3px rgba(108,99,255,.25)}
.card img{width:100%;display:block;background:#2a2740;aspect-ratio:3/4;object-fit:cover}
.meta{padding:8px 10px}
.t{font-size:13px;height:38px;overflow:hidden;margin-bottom:4px}
.a{font-size:12px;color:#9d99b8}
.b{font-size:12px;color:#ffce56;margin-top:2px}
.badge{position:absolute;top:8px;right:8px;background:rgba(0,0,0,.65);padding:2px 7px;border-radius:6px;font-size:11px}
.badge.r18{background:#c0392b}
.badge.manga{background:#2d7d46}
.badge.ai{background:#7a4ddb;top:32px}
.broke{opacity:.35;filter:grayscale(1)}
.pgopen{background:#2b2842;color:#cfcae8;border:1px solid #3b3757;padding:2px 9px;border-radius:6px;font-size:11px;line-height:17px;cursor:pointer;margin-top:6px}
.pgopen.on{background:#6c63ff;border-color:#6c63ff;color:#fff}
.pgopen:hover{border-color:#6c63ff}
#lb{position:fixed;inset:0;background:rgba(8,7,12,.93);display:none;align-items:center;justify-content:center;z-index:60}
#lb.show{display:flex}
#lb .box{display:flex;flex-direction:column;gap:8px;align-items:center;max-width:94vw}
#lb img{max-width:94vw;max-height:74vh;object-fit:contain;background:#000;border-radius:6px;transition:opacity .15s}
#lb img.loading{opacity:.25}
#lb .bar{display:flex;gap:8px;align-items:center;color:#ddd;font-size:13px;flex-wrap:wrap;justify-content:center;max-width:94vw}
#lb .t2{color:#9d99b8;font-size:12px}
#pm{position:fixed;inset:0;background:rgba(8,7,12,.9);display:none;z-index:70;align-items:center;justify-content:center}
#pm.show{display:flex}
#pm .box{background:#1c1a29;border:1px solid #34304a;border-radius:12px;width:min(860px,92vw);max-height:86vh;display:flex;flex-direction:column}
#pm .hd{padding:11px 14px;border-bottom:1px solid #2e2b40;display:flex;gap:8px;align-items:center}
#pm .hd .t{font-size:13px;color:#ddd;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#pm .bd{padding:12px;overflow:auto;display:grid;grid-template-columns:repeat(auto-fill,minmax(108px,1fr));gap:8px}
#pm .cell{position:relative;border:2px solid transparent;border-radius:8px;overflow:hidden;cursor:pointer;background:#2a2740}
#pm .cell.on{border-color:#6c63ff;box-shadow:0 0 0 2px rgba(108,99,255,.25)}
#pm .cell img{width:100%;display:block;aspect-ratio:3/4;object-fit:cover}
#pm .cell .zz{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;font-size:11px;color:#8f8bb0;background:#242238}
#pm .cell .no{position:absolute;left:4px;top:4px;background:rgba(0,0,0,.72);font-size:11px;padding:0 5px;border-radius:4px;color:#fff}
#pm .cell .ck{position:absolute;right:4px;top:4px;width:18px;height:18px;border-radius:5px;background:rgba(0,0,0,.6);border:1px solid #fff;display:flex;align-items:center;justify-content:center;font-size:12px;color:#fff}
#pm .cell.on .ck{background:#6c63ff;border-color:#6c63ff}
#pm .ft{padding:10px 14px;border-top:1px solid #2e2b40;display:flex;gap:8px;align-items:center;flex-wrap:wrap}
#pm .ft .sp{flex:1}
#pm .ft button{padding:6px 14px;font-size:13px}
.pick{position:absolute;top:8px;left:8px;width:22px;height:22px;border-radius:6px;background:rgba(0,0,0,.5);border:2px solid #fff;display:flex;align-items:center;justify-content:center;font-size:14px}
.card.on .pick{background:#6c63ff;border-color:#6c63ff}
footer{position:fixed;left:0;right:0;bottom:0;background:#1d1b29;border-top:1px solid #2e2b40;padding:10px 16px;display:flex;gap:12px;align-items:center;z-index:9}
#tip{color:#9d99b8;font-size:12px}
a{color:#8b83ff}
.dt{font-size:12px;color:#9d99b8;display:flex;align-items:center;gap:4px}
select.dtp{background:#26243a;border:1px solid #3b3757;color:#eee;padding:6px 4px;border-radius:8px;font-size:13px;min-width:62px}
input[type=number]{background:#26243a;border:1px solid #3b3757;color:#fff;padding:8px 10px;border-radius:8px;width:80px;font-size:14px}
#stat{color:#9d99b8;font-size:12px;margin-left:auto}
#hot{position:fixed;left:50%;transform:translateX(-50%);top:58px;z-index:40;width:min(760px,94vw);background:#1c1a29;border:1px solid #34304a;border-radius:12px;box-shadow:0 12px 34px rgba(0,0,0,.45);display:none}
#hot.show{display:block}
#hot .hd{display:flex;gap:8px;align-items:center;padding:9px 12px;border-bottom:1px solid #2e2b40}
#hot .hd .t{flex:1;font-size:12px;color:#9d99b8}
#hot .hd button{padding:4px 10px;font-size:12px}
#hot .bd{padding:10px 12px 12px;max-height:52vh;overflow:auto;display:flex;flex-wrap:wrap;gap:8px}
#hot .chip{background:#26243a;border:1px solid #3b3757;border-radius:999px;padding:6px 12px;font-size:13px;cursor:pointer;display:flex;gap:6px;align-items:center;color:#eee}
#hot .chip:hover{border-color:#6c63ff;background:#2f2b4d}
#hot .chip .zh{color:#8f8bb0;font-size:11px}
#hot input[type=date]{background:#26243a;border:1px solid #3b3757;color:#eee;padding:5px 8px;border-radius:8px;font-size:12px}
#hot .chip .n{color:#6c63ff;font-size:11px}
#tkChip{font-size:12px;padding:3px 9px;border-radius:20px;background:#3a2a2a;color:#ff9a9a;cursor:pointer;border:1px solid #553333}
#tkChip.ok{background:#22392a;color:#7fe0a0;border-color:#2f5a3f}
.mask{position:fixed;inset:0;background:rgba(0,0,0,.65);display:none;align-items:center;justify-content:center;z-index:30}
.mask.on{display:flex}
.dlg{background:#1e1c2b;border:1px solid #3b3757;border-radius:14px;padding:20px;width:min(700px,92vw);max-height:86vh;overflow:auto}
.dlg h3{margin:0 0 8px;font-size:16px}
.dlg p,.dlg li{color:#c9c5dd;font-size:13px}
.dlg ol{padding-left:20px;margin:8px 0}
.dlg code{background:#26243a;padding:1px 5px;border-radius:4px;word-break:break-all}
.dlg .row{display:flex;gap:8px;margin:8px 0;align-items:center;flex-wrap:wrap}
.dlg input[type=text]{width:100%}
.dlg .hint{color:#8f8baa;font-size:12px}
.dlg hr{border:0;border-top:1px solid #2e2b40;margin:16px 0}
.dlg .close{float:right;background:#2b2842}
#tkMsg,#setMsg{font-size:13px;min-height:20px}
.ok{color:#5ce27a}.ng{color:#ff6b6b}
.field{display:flex;gap:10px;align-items:center;margin:8px 0}
.field label{width:120px;color:#9d99b8;font-size:13px}
.field input{flex:1}
</style></head><body>
<header>
  <strong>pixiv 选图</strong>
  <input id="tag" type="text" placeholder="输入标签，如 猫耳 / 初音ミク">
  <select id="type"><option value="">全部类型</option><option value="illust">仅插画</option><option value="manga">仅漫画</option></select>
  <select id="r18"><option value="">全年龄+R18</option><option value="no">仅全龄</option><option value="yes">仅 R-18</option></select>
  <select id="min"><option value="0">不限收藏</option><option value="100">≥100 收藏</option><option value="200">≥200 收藏</option><option value="500">≥500 收藏</option><option value="800">≥800 收藏</option><option value="1000">≥1000 收藏</option><option value="2000">≥2000 收藏</option><option value="5000">≥5000 收藏</option></select>
  <select id="ai"><option value="">AI：全部</option><option value="noai">只要非 AI</option><option value="ai">只要 AI</option></select>
  <span class="dt">从
    <select id="fy" class="dtp"></select><select id="fm" class="dtp"></select><select id="fd" class="dtp"></select>
  </span>
  <span class="dt">要 <input id="want" type="number" min="1" max="2000" step="10" value="50"> 张</span>
  <select id="sort"><option value="bookmarks">按收藏排</option><option value="date">按最新排</option></select>
  <button id="go">搜索</button>
  <button id="reset" class="ghost">清条件</button>
  <button id="all" class="ghost">全选</button>
  <button id="none" class="ghost">清空</button>
  <button id="hotBtn" class="ghost">热门标签</button>
  <span id="stat"></span>
  <span id="tkChip" title="点击配置 pixiv 令牌">令牌：检查中</span>
  <button id="btnSet" class="ghost sm">设置</button>
</header>
<div id="hot">
  <div class="hd">
    <span class="t" id="hotTip">热门标签</span>
    <input id="hotDate" type="date" title="选一天，看那天上榜作品的标签">
    <button id="hotGo">看这天</button>
    <button id="hotToday" class="ghost">最新</button>
    <button id="hotRefresh" class="ghost">刷新</button>
    <button id="hotAuto" class="ghost">自动刷新：开</button>
    <button id="hotClose" class="ghost">收起</button>
  </div>
  <div class="bd" id="hotList"></div>
</div>
<div id="grid"></div>
<footer>
  <button id="add" disabled>入队下载 (0)</button>
  <span id="tip">选好点入队，然后去 <a id="qlink" href="#" target="_blank">下载队列</a></span>
</footer>

<div class="mask" id="maskToken"><div class="dlg">
  <button class="close" onclick="closeAll()">关闭</button>
  <h3>配置 pixiv 令牌</h3>
  <p>本软件通过 pixiv 官方 App 接口取作品信息，需要一个 refresh token。两种方式任选一种。</p>
  <p class="hint">令牌只保存在本机 <code>token.txt</code>，不会上传到任何地方；它等同于你的登录凭据，请勿分享给他人。</p>
  <p class="hint">注意：登录页是在浏览器里打开的，浏览器本身要能访问 pixiv（一般得开系统代理），否则页面打不开。</p>
  <p class="hint">省事版：直接双击软件目录里的 <code>获取令牌.bat</code>，登录完浏览器问「是否打开 pixiv 选图回调」时点打开，令牌会自动写入，连粘贴都省了。</p>
  <hr>
  <b>方式一 · 一键自动获取（推荐）</b>
  <ol>
    <li>点下面这个按钮，软件会打开 pixiv 官方登录页，同时开始盯浏览器地址栏。</li>
    <li>正常登录即可。登录完页面变成一片空白是正常的（浏览器把 pixiv:// 跳转拦了），<b>别关那个标签页</b>。</li>
    <li>几秒后这里会显示「令牌已保存」，全程不用复制粘贴。</li>
  </ol>
  <div class="row"><button id="tkAuto">一键获取令牌</button> <button id="tkLogin">只打开登录页</button></div>
  <div id="tkWait"></div>
  <hr>
  <b>方式二 · 手动粘贴地址栏（兜底）</b>
  <p class="hint">自动抓不到时用（比如你在别的浏览器里登录）。登录后把地址栏那一整条网址复制进来，外面套了一层 <code>accounts.pixiv.net/post-redirect?...</code> 也照样认。</p>
  <div class="row"><input id="tkInput" type="text" placeholder="粘贴 post-redirect?... 或 pixiv://account/login?code=... 整条网址"></div>
  <div class="row"><button id="tkSave">换取并保存</button></div>
  <hr>
  <b>方式三 · 手里已有 refresh token</b>
  <div class="row"><input id="tkRaw" type="text" placeholder="直接粘贴 refresh token"></div>
  <div class="row"><button id="tkRawSave">保存并验证</button></div>
  <div id="tkMsg"></div>
</div></div>

<div class="mask" id="maskSet"><div class="dlg">
  <button class="close" onclick="closeAll()">关闭</button>
  <h3>设置</h3>
  <p class="hint">改端口和目录后重启 start.bat 生效。目录留空则用软件目录下的默认文件夹。</p>
  <div class="field"><label>代理地址</label><input id="setProxy" type="text" placeholder="如 http://127.0.0.1:10809，留空=直连"></div>
  <div class="field"><label>图片库目录</label><input id="setLibrary" type="text" placeholder="library"></div>
  <div class="field"><label>默认导出目录</label><input id="setExport" type="text" placeholder="export"></div>
  <div class="field"><label>选图端口</label><input id="setPortPicker" type="text" placeholder="8899"></div>
  <div class="field"><label>下载端口</label><input id="setPortIngest" type="text" placeholder="8790"></div>
  <div class="row"><button id="setSave">保存</button></div>
  <div id="setMsg"></div>
</div></div>

<div id="lb">
  <div class="box">
    <img id="lbImg" alt="">
    <div class="bar">
      <button class="sm" id="lbPrev">◀ 上一页</button>
      <span id="lbIdx">1 / 1</span>
      <button class="sm" id="lbNext">下一页 ▶</button>
      <button class="sm" id="lbPick">选中此页</button>
      <button class="sm ghost" id="lbAll">整本</button>
      <button class="sm ghost" id="lbClose">关闭</button>
    </div>
    <div class="bar t2" id="lbTitle"></div>
  </div>
</div>
<div id="pm">
  <div class="box">
    <div class="hd">
      <span class="t" id="pmTitle"></span>
      <button class="sm ghost" id="pmLook">看大图</button>
      <button class="sm ghost" id="pmClose">关闭</button>
    </div>
    <div class="bd" id="pmBody"></div>
    <div class="ft">
      <button class="sm ghost" id="pmAll">全选</button>
      <button class="sm ghost" id="pmNone">全清</button>
      <button class="sm ghost" id="pmBook">整本</button>
      <span class="sp"></span>
      <span id="pmState" style="font-size:12px;color:#8b83ff"></span>
      <button class="sm" id="pmDone">完成</button>
    </div>
  </div>
</div>
<script>
const grid=document.getElementById('grid');
let items=[], picked=new Map(), want=50, capped=false, scanned=0, searched=false, running=false, exhausted=true;
function esc(s){return (s||'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}
const pad=n=>String(n).padStart(2,'0');
const lastDay=(y,m)=>new Date(+y,+m,0).getDate();
const NOW=new Date();

function fillYears(id,sel){
  const el=document.getElementById(id); el.innerHTML='';
  el.appendChild(new Option('年',''));
  for(let y=NOW.getFullYear(); y>=2007; y--) el.appendChild(new Option(y+'年', y, false, String(y)===String(sel)));
}
function fillMonths(id,sel){
  const el=document.getElementById(id); el.innerHTML='';
  el.appendChild(new Option('月',''));
  for(let m=1;m<=12;m++) el.appendChild(new Option(m+'月', m, false, String(m)===String(sel)));
}
function fillDays(id,y,m){
  const el=document.getElementById(id); const old=el.value; el.innerHTML='';
  const label = !y ? '日' : (!m ? '全年' : '全月');
  el.appendChild(new Option(label,''));
  const n = (y&&m) ? lastDay(y,m) : 31;
  for(let d=1;d<=n;d++) el.appendChild(new Option(d+'日', d, false, String(d)===String(old)));
}
function readFrom(){
  const y=document.getElementById('fy').value;
  const m=document.getElementById('fm').value;
  const d=document.getElementById('fd').value;
  if(!y) return '';
  if(!m) return y+'-01-01';
  if(!d) return y+'-'+pad(m)+'-01';
  return y+'-'+pad(m)+'-'+pad(d);
}
function initDate(){
  // 默认取"现在往前 3 天"，省得每次手选
  const d=new Date(NOW.getTime()-3*86400000);
  const y=d.getFullYear(), m=d.getMonth()+1, day=d.getDate();
  fillYears('fy',y); fillMonths('fm',m);
  document.getElementById('fy').value=y;
  document.getElementById('fm').value=m;
  fillDays('fd',y,m);
  document.getElementById('fd').value=day;
}
document.getElementById('fy').onchange=()=>fillDays('fd', document.getElementById('fy').value, document.getElementById('fm').value);
document.getElementById('fm').onchange=()=>fillDays('fd', document.getElementById('fy').value, document.getElementById('fm').value);
const BATCH_PAGES=50, MAX_PAGES=500, DISP_MAX=600;
let runSeq=0, nextUrl='', statusMsg='', errMsg='', stopped=false, tickTimer=null, tickStart=0;
function startTick(){
  tickStart=Date.now();
  if(tickTimer) return;
  tickTimer=setInterval(()=>{
    if(!running) return;
    document.getElementById('stat').textContent=statusMsg+'（已等 '+Math.round((Date.now()-tickStart)/1000)+' 秒）';
  },1000);
}
function stopTick(){ if(tickTimer){ clearInterval(tickTimer); tickTimer=null; } }
async function search(){
  // 抓取中再点一次 = 停下（已经抓到的留着）
  if(running){ runSeq++; running=false; stopped=true; stopTick(); document.getElementById('go').textContent='搜索'; render(); return; }
  const tag=document.getElementById('tag').value.trim();
  if(!tag){ document.getElementById('stat').textContent='先输个标签'; return; }
  const from=readFrom();
  want=Math.max(1,Math.min(2000, parseInt(document.getElementById('want').value)||50));
  const min=document.getElementById('min').value;
  const ai=document.getElementById('ai').value;
  const seq=++runSeq;
  items=[]; scanned=0; capped=false; exhausted=false; searched=true; running=true; errMsg=''; stopped=false;
  nextUrl=''; picked.clear(); refresh();
  document.getElementById('go').textContent='停止';
  render();
  let round=0, err='';
  while(true){
    round++;
    const q='/api/search?tag='+encodeURIComponent(tag)+'&count='+want
          +'&type='+encodeURIComponent(document.getElementById('type').value)
          +'&r18='+encodeURIComponent(document.getElementById('r18').value)
          +'&ai='+encodeURIComponent(ai)
          +'&min='+encodeURIComponent(min)
          +'&pages='+BATCH_PAGES+'&cap='+MAX_PAGES+'&scanned='+scanned
          +'&next='+encodeURIComponent(nextUrl)
          +(from?'&from='+from:'');
    statusMsg='第 '+round+' 批：正在翻第 '+(scanned+1)+'-'+(scanned+BATCH_PAGES)+' 页…（已得 '+filtered().length+' 件 / 目标 '+want+' 件，点「停止」可提前收工）';
    document.getElementById('stat').textContent=statusMsg;
    startTick();
    let j;
    try{ const r=await fetch(q); j=await r.json(); }
    catch(e){ err='网络断了：'+e.message; break; }
    if(seq!==runSeq){ stopTick(); return; }              // 被停止或被新搜索顶掉
    if(j.error){ err=j.error; break; }
    const got=j.items||[];
    for(const it of got){ if(!byId(it.id)) items.push(it); }
    scanned=j.scanned||scanned;
    nextUrl=j.next||'';
    capped=!!j.capped; exhausted=!!j.exhausted;
    stopTick();
    render();
    if(exhausted || !nextUrl) break;                     // 翻到底了（没有更新的图了）
    if(scanned>=MAX_PAGES){ capped=true; break; }         // 撞总上限
    if(filtered().length>=want) break;                    // 凑够要的张数
  }
  running=false; errMsg=err; stopTick();
  document.getElementById('go').textContent='搜索';
  render();
}
function filtered(){
  const t=document.getElementById('type').value;
  const r=document.getElementById('r18').value;
  const mv=parseInt(document.getElementById('min').value)||0;
  const av=document.getElementById('ai').value;
  return items.filter(it=>{
    if(t==='illust' && it.type!=='illust') return false;
    if(t==='manga' && it.type!=='manga') return false;
    if(r==='no' && it.r18) return false;
    if(r==='yes' && !it.r18) return false;
    if(mv>0 && it.bookmarks<mv) return false;
    if(av==='ai' && !it.ai) return false;
    if(av==='noai' && it.ai) return false;
    return true;
  });
}
function sorted(){
  const s=document.getElementById('sort').value;
  const a=filtered();
  if(s==='bookmarks') a.sort((x,y)=>y.bookmarks-x.bookmarks);
  return a;
}
function byId(id){ return items.find(i=>String(i.id)===String(id)); }
function pageCountOf(it){ return Math.max(1, (it&&it.pages)||1); }
function isPageOn(id,i){
  if(!picked.has(id)) return false;
  const v=picked.get(id);
  if(v===null||v===undefined) return true;
  return v.indexOf(i)>=0;
}
function selPagesCount(){
  let n=0;
  for(const [id,v] of picked){
    const pc=pageCountOf(byId(id));
    n += (v===null||v===undefined)?pc:v.length;
  }
  return n;
}
function pgLabel(id){
  const it=byId(id); const n=pageCountOf(it);
  if(!picked.has(id)) return '选页 '+n;
  const v=picked.get(id);
  if(v===null||v===undefined) return '整本 · '+n+' 页';
  return '已选 '+v.length+'/'+n+' 页';
}
function cardHtml(it){
  const on=picked.has(it.id);
  const n=pageCountOf(it);
  return `
    <div class="card${on?' on':''}" data-id="${it.id}" data-pages="${n}">
      <div class="pick">${on?'✓':''}</div>
      <span class="badge ${it.r18?'r18':(it.type==='manga'?'manga':'')}">${it.r18?'R-18':(it.type==='manga'?'漫画':'全龄')} ${it.pages}页</span>
      ${it.ai?'<span class="badge ai">AI</span>':''}
      <img loading="lazy" src="/img?u=${encodeURIComponent(it.img)}" onerror="imgRetry(this)" alt="">
      <div class="meta">
        <div class="t">${esc(it.title)}</div>
        <div class="a">${esc(it.author)} · ${it.date}</div>
        <div class="b">★ ${it.bookmarks}　👁 ${it.views}</div>
        ${n>1?`<button class="pgopen${on?' on':''}" data-id="${it.id}">${pgLabel(it.id)}</button>`:''}
      </div>
    </div>`;
}
function syncCard(id){
  const c=grid.querySelector('.card[data-id="'+id+'"]'); if(!c) return;
  const on=picked.has(id);
  c.classList.toggle('on',on);
  c.querySelector('.pick').textContent=on?'✓':'';
  const b=c.querySelector('.pgopen');
  if(b){ b.textContent=pgLabel(id); b.classList.toggle('on',on); }
}
function togglePage(id,i){
  const v=picked.get(id);
  if(!picked.has(id)||v===null||v===undefined){ picked.set(id,[i]); }
  else{
    const k=v.indexOf(i);
    if(k>=0) v.splice(k,1); else v.push(i);
    if(!v.length) picked.delete(id);
    else picked.set(id,v.slice().sort((a,b)=>a-b));
  }
  syncCard(id); refresh();
}
function render(){
  if(!searched){
    document.getElementById('stat').textContent='';
    grid.innerHTML='<p style="padding:16px;color:#9d99b8">输入标签后点「搜索」。多页作品卡片下方有「选页」按钮，可以逐页勾选再下载。</p>';
    return;
  }
  const list=sorted();
  if(running){
    document.getElementById('stat').textContent=statusMsg;
    if(!items.length){
      grid.innerHTML='<p style="padding:16px;color:#9d99b8">'+esc(statusMsg)+'</p>';
      return;
    }
  } else {
    let stat='抓到 '+items.length+' 件 / 目标 '+want+' 件 · 已翻 '+scanned+' 页';
    if(stopped) stat='已停止：保留 '+items.length+' 件 · 已翻 '+scanned+' 页（再点「搜索」重新抓）';
    else if(items.length<want) stat += capped ? '（已到 '+MAX_PAGES+' 页上限，可放宽收藏/AI 筛选或调整日期）' : '（翻到底了，符合条件的就这些）';
    if(list.length!==items.length) stat+=' · 显示 '+list.length+' 件';
    if(errMsg) stat='出错（已抓到的 '+items.length+' 件还在）：'+errMsg;
    document.getElementById('stat').textContent=stat;
  }
  if(!list.length){
    grid.innerHTML='<p style="padding:16px;color:#9d99b8">没有符合条件的结果（换个标签、放宽日期或改筛选）</p>';
    return;
  }
  const shown=list.slice(0,DISP_MAX);
  grid.innerHTML=shown.map(cardHtml).join('')
    +(list.length>shown.length?'<p style="padding:16px;color:#9d99b8">只显示前 '+DISP_MAX+' 件，共 '+list.length+' 件（收窄条件能看得更清）</p>':'');
}
function refresh(){
  const b=document.getElementById('add');
  b.disabled=picked.size===0;
  const pg=selPagesCount();
  b.textContent='入队下载 ('+picked.size+' 件'+(picked.size?'/'+pg+' 页':'')+')';
}
// 卡片上的选页交互统一走事件委托，列表重绘不用重新绑定
grid.addEventListener('click',e=>{
  const card=e.target.closest('.card'); if(!card) return;
  const id=card.dataset.id;
  const open=e.target.closest('.pgopen');
  if(open){ e.stopPropagation(); openPm(id); return; }
  if(picked.has(id)) picked.delete(id); else picked.set(id,null);
  syncCard(id); refresh();
});
// ---------- 大图预览（可以翻页看这张作品里的每一页） ----------
let lbState=null;
function pageUrl(it,i){
  const u=(it.thumbs&&it.thumbs[i])||(it.files&&it.files[i])||it.img;
  return '/img?u='+encodeURIComponent(u);
}
// 图加载失败自动重试几次（代理偶尔失败），全失败才标灰
function imgRetry(el){
  const n=+(el.dataset.try||0);
  if(n>=4){ el.classList.add('broke'); return; }
  el.dataset.try=n+1;
  if(!el.dataset.base) el.dataset.base=el.getAttribute('src');
  const gaps=[800,1600,3000,5000];
  setTimeout(()=>{ el.src=el.dataset.base+'&r='+Date.now(); }, gaps[n]||5000);
}
function openLb(id){
  const it=byId(id); if(!it) return;
  const v=picked.get(id);
  lbState={id:id,i:(v&&v.length?v[0]:0)};
  document.getElementById('lb').classList.add('show');
  lbShow();
}
function lbShow(){
  const it=byId(lbState.id); if(!it){ closeLb(); return; }
  const n=pageCountOf(it);
  const im=document.getElementById('lbImg');
  const url=pageUrl(it,lbState.i);
  document.getElementById('lbIdx').textContent=(lbState.i+1)+' / '+n;
  document.getElementById('lbTitle').textContent=[it.title,it.author,it.date].filter(Boolean).join('　');
  document.getElementById('lbPick').textContent=isPageOn(lbState.id,lbState.i)?'取消此页':'选中此页';
  if(im.dataset.u!==url){
    // 换页时先压暗并标出"载入中"，大图经本地代理抓，慢的时候能看出正在换
    im.classList.add('loading');
    im.dataset.u=url;
    document.getElementById('lbIdx').textContent=(lbState.i+1)+' / '+n+'　载入中…';
    im.onload=()=>{ im.classList.remove('loading'); document.getElementById('lbIdx').textContent=(lbState.i+1)+' / '+n; preloadNb(lbState.i); };
    im.onerror=()=>{ im.classList.remove('loading'); document.getElementById('lbIdx').textContent=(lbState.i+1)+' / '+n+'　这张没取到'; };
    im.src=url;
  }else{
    preloadNb(lbState.i);
  }
}
function preloadNb(i){
  const it=byId(lbState.id); if(!it) return;
  const n=pageCountOf(it);
  [i-1,i+1].forEach(k=>{ if(k>=0&&k<n){ const im=new Image(); im.src=pageUrl(it,k); } });
}
function lbStep(d){
  const it=byId(lbState.id); if(!it) return;
  lbState.i=Math.min(pageCountOf(it)-1,Math.max(0,lbState.i+d));
  lbShow();
}
function closeLb(){ lbState=null; document.getElementById('lb').classList.remove('show'); document.getElementById('lbImg').src=''; }
document.getElementById('lbPrev').onclick=()=>lbStep(-1);
document.getElementById('lbNext').onclick=()=>lbStep(1);
document.getElementById('lbClose').onclick=closeLb;
document.getElementById('lbPick').onclick=()=>{ togglePage(lbState.id,lbState.i); lbShow(); };
document.getElementById('lbAll').onclick=()=>{ picked.set(lbState.id,null); syncCard(lbState.id); refresh(); lbShow(); };
document.getElementById('lb').onclick=e=>{ if(e.target.id==='lb') closeLb(); };
document.addEventListener('keydown',e=>{
  if(!lbState) return;
  if(e.key==='Escape') closeLb();
  else if(e.key==='ArrowLeft') lbStep(-1);
  else if(e.key==='ArrowRight') lbStep(1);
});
document.getElementById('go').onclick=search;
document.getElementById('tag').onkeydown=e=>{if(e.key==='Enter')search()};

// ---------- 选页弹窗：逐页缩略图，点一下就是一页 ----------
let pmId=null;
function openPm(id){
  const it=byId(id); if(!it) return;
  pmId=id;
  document.getElementById('pmTitle').textContent=it.title+'　（共 '+pageCountOf(it)+' 页）';
  document.getElementById('pm').classList.add('show');
  pmRender();
}
function closePm(){ pmId=null; document.getElementById('pm').classList.remove('show'); }
function pmRender(){
  const it=byId(pmId); if(!it){ closePm(); return; }
  const n=pageCountOf(it);
  let h='';
  for(let i=0;i<n;i++){
    h+=`<div class="cell${isPageOn(pmId,i)?' on':''}" data-i="${i}">
      <span class="no">第 ${i+1} 页</span><span class="ck">${isPageOn(pmId,i)?'✓':''}</span>
      <em class="zz">载入中</em>
      <img src="${pageUrl(it,i)}" onerror="imgRetry(this)" alt="">
    </div>`;
  }
  document.getElementById('pmBody').innerHTML=h;
  // 每张图load完就把"载入中"遮罩拿掉；已经缓存的直接拿掉
  document.querySelectorAll('#pmBody .cell img').forEach(im=>{
    const zz=im.parentElement.querySelector('.zz');
    if(im.complete && im.naturalWidth>0){ if(zz) zz.remove(); return; }
    im.onload=()=>{ if(zz) zz.remove(); };
  });
  const v=picked.get(pmId);
  const on=picked.has(pmId);
  document.getElementById('pmState').textContent = !on ? '未选（点缩略图选页）' : ((v===null||v===undefined)?'整本 '+n+' 页':'已选 '+v.length+' / '+n+' 页');
}
document.getElementById('pmBody').addEventListener('click',e=>{
  const cell=e.target.closest('.cell'); if(!cell) return;
  togglePage(pmId,+cell.dataset.i);
  pmRender();
});
document.getElementById('pmAll').onclick=()=>{ picked.set(pmId,null); syncCard(pmId); refresh(); pmRender(); };
document.getElementById('pmNone').onclick=()=>{ picked.delete(pmId); syncCard(pmId); refresh(); pmRender(); };
document.getElementById('pmBook').onclick=()=>{ picked.set(pmId,null); syncCard(pmId); refresh(); pmRender(); };
document.getElementById('pmLook').onclick=()=>{ const id=pmId; closePm(); openLb(id); };
document.getElementById('pmClose').onclick=closePm;
document.getElementById('pmDone').onclick=closePm;
document.getElementById('pm').onclick=e=>{ if(e.target.id==='pm') closePm(); };

document.getElementById('sort').onchange=render;
document.getElementById('type').onchange=render;
document.getElementById('r18').onchange=render;
document.getElementById('min').onchange=render;
document.getElementById('ai').onchange=render;
document.getElementById('reset').onclick=()=>{
  document.getElementById('type').value=''; document.getElementById('r18').value='';
  document.getElementById('ai').value='';
  document.getElementById('min').value='0'; document.getElementById('want').value='50';
  initDate(); render();
};
document.getElementById('all').onclick=()=>{sorted().forEach(i=>picked.set(i.id,null));render();refresh();};
document.getElementById('none').onclick=()=>{picked.clear();render();refresh();};
document.getElementById('add').onclick=async()=>{
  const b=document.getElementById('add'); b.disabled=true; b.textContent='入队中…';
  try{
    const payload={items:[...picked.entries()].map(([id,p])=>({id:id,pages:(p===null||p===undefined)?null:p}))};
    const r=await fetch('/api/add',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload)});
    const j=await r.json();
    let s='入队成功 '+j.ok+' 件';
    if(j.skip) s+='，已存在 '+j.skip+' 件';
    if(j.fail&&j.fail.length) s+='，失败 '+j.fail.length+' 件（'+esc(j.fail.join('；'))+'）';
    document.getElementById('tip').innerHTML=s+' · 去 <a href="'+QLINK+'" target="_blank">下载队列</a> 看进度';
  }catch(e){ document.getElementById('tip').textContent='入队失败：'+e; }
  picked.clear(); render(); refresh();
};

// ---------- 令牌 / 设置 ----------
let QLINK='http://127.0.0.1:8790/';
async function getJson(u,opt){ const r=await fetch(u,opt); return r.json(); }
function postJson(u,obj){ return getJson(u,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(obj||{})}); }
function closeAll(){ document.getElementById('maskToken').classList.remove('on'); document.getElementById('maskSet').classList.remove('on'); }
function openToken(){ document.getElementById('maskToken').classList.add('on'); document.getElementById('tkMsg').textContent=''; }
function openSet(){ document.getElementById('maskSet').classList.add('on'); }

async function loadState(){
  try{
    const j=await getJson('/api/state');
    QLINK='http://127.0.0.1:'+j.portIngest+'/';
    document.getElementById('qlink').href=QLINK;
    const chip=document.getElementById('tkChip');
    if(j.token){ chip.className='ok'; chip.textContent='令牌：已配置'+(j.user?'（'+j.user+'）':''); }
    else { chip.className=''; chip.textContent='令牌：未配置 · 点我配置'; }
    document.getElementById('setProxy').value=j.proxy||'';
    document.getElementById('setLibrary').value=j.library||'';
    document.getElementById('setExport').value=j.export||'';
    document.getElementById('setPortPicker').value=j.portPicker;
    document.getElementById('setPortIngest').value=j.portIngest;
    if(!j.token) openToken();
  }catch(e){}
}
document.getElementById('tkChip').onclick=openToken;
document.getElementById('btnSet').onclick=openSet;

// 一键获取：服务端开登录页并盯地址栏，这里只负责轮询进度
let tkTimer=null;
function tkStatus(cls,text){ const b=document.getElementById('tkWait'); b.className=cls; b.textContent=text; }
async function tkPoll(){
  try{
    const j=await getJson('/api/token/state');
    if(j.saved){ tkStatus('ok','令牌已保存'+(j.user?'，登录为 '+j.user:'')+'。可以关掉这个窗口开始选图了。'); loadState(); return; }
    if(j.waiting){ tkStatus('', j.msg||'等待登录…（登录完页面空白也别关）'); tkTimer=setTimeout(tkPoll,1500); return; }
    if(j.msg){ tkStatus('ng', j.msg); return; }
    tkStatus('ng','还没拿到授权码。可以重试，或用下面的方式二手动粘贴。');
  }catch(e){ tkTimer=setTimeout(tkPoll,2000); }
}
document.getElementById('tkAuto').onclick=async()=>{
  if(tkTimer){ clearTimeout(tkTimer); tkTimer=null; }
  tkStatus('','正在打开登录页…');
  const j=await postJson('/api/token/auto',{});
  if(j.error){ tkStatus('ng',j.error); return; }
  tkStatus('','登录页已打开，正在盯地址栏。登录后页面空白也不要关。');
  tkTimer=setTimeout(tkPoll,1200);
};
document.getElementById('tkLogin').onclick=async()=>{
  const j=await postJson('/api/token/login',{});
  if(j.error){ document.getElementById('tkMsg').className='ng'; document.getElementById('tkMsg').textContent=j.error; return; }
  window.open(j.url,'_blank');
  const m=document.getElementById('tkMsg'); m.className=''; m.textContent='已打开登录页。登录完把地址栏那一整条网址复制过来粘贴。';
};
document.getElementById('tkSave').onclick=async()=>{
  const v=document.getElementById('tkInput').value.trim();
  const m=document.getElementById('tkMsg');
  if(!v){ m.className='ng'; m.textContent='先把从浏览器复制的那条网址粘进来'; return; }
  m.className=''; m.textContent='正在换取令牌…';
  const j=await postJson('/api/token/code',{input:v});
  if(j.error){ m.className='ng'; m.textContent=j.error; return; }
  m.className='ok'; m.textContent='保存成功'+(j.user?'，已登录为 '+j.user:'')+'。可以关掉这个窗口开始选图了。';
  loadState();
};
document.getElementById('tkRawSave').onclick=async()=>{
  const v=document.getElementById('tkRaw').value.trim();
  const m=document.getElementById('tkMsg');
  if(!v){ m.className='ng'; m.textContent='先粘贴 refresh token'; return; }
  m.className=''; m.textContent='正在验证…';
  const j=await postJson('/api/token/raw',{token:v});
  if(j.error){ m.className='ng'; m.textContent=j.error; return; }
  m.className='ok'; m.textContent='保存成功'+(j.user?'，已登录为 '+j.user:'')+'。';
  loadState();
};
document.getElementById('setSave').onclick=async()=>{
  const j=await postJson('/api/settings',{
    proxy:document.getElementById('setProxy').value.trim(),
    library:document.getElementById('setLibrary').value.trim(),
    export:document.getElementById('setExport').value.trim(),
    portPicker:document.getElementById('setPortPicker').value.trim(),
    portIngest:document.getElementById('setPortIngest').value.trim()
  });
  const m=document.getElementById('setMsg');
  if(j.error){ m.className='ng'; m.textContent=j.error; return; }
  m.className='ok'; m.textContent='已保存，重启 start.bat 后生效。';
  loadState();
};
document.addEventListener('keydown',e=>{ if(e.key==='Escape') closeAll(); });

// ---------------- 热门标签 ----------------
let hotTimer=null, hotAutoOn=true, hotBusy=false;
function hotOpen(){ document.getElementById('hot').classList.add('show'); loadHot(); if(hotAutoOn) startHotTimer(); }
function hotShut(){ document.getElementById('hot').classList.remove('show'); stopHotTimer(); }
function startHotTimer(){ stopHotTimer(); hotTimer=setInterval(()=>{ if(!hotBusy) loadHot(true); },10*60*1000); }
function stopHotTimer(){ if(hotTimer){ clearInterval(hotTimer); hotTimer=null; } }
async function loadHot(silent){
  if(hotBusy) return;
  hotBusy=true;
  const tip=document.getElementById('hotTip');
  const d=(document.getElementById('hotDate').value||'').trim();
  if(!silent) tip.textContent = d ? ('正在算 '+d+' 那天上榜作品的标签…') : '正在拉 pixiv 热门标签…';
  try{
    const r=await fetch('/api/trending'+(d?('?date='+d):''));
    const j=await r.json();
    if(j.error) throw new Error(j.error);
    const list=document.getElementById('hotList');
    list.innerHTML=(j.tags||[]).map(t=>{
      const sub=t.zh||t.title||'';
      return '<div class="chip" data-tag="'+esc(t.tag)+'" title="'+esc(t.title||'')+'"><span>'+esc(t.tag)+'</span>'+
      (sub?'<span class="zh">'+esc(sub.length>14?sub.slice(0,14)+'…':sub)+'</span>':'')+
      (t.n?'<span class="n">'+t.n+'</span>':'')+'</div>';
    }).join('') || '<span style="color:#8f8bb0;font-size:12px">没拿到标签</span>';
    tip.textContent = d
      ? (d+' 上榜作品的高频标签 · 共 '+((j.tags||[]).length)+' 个 · 更新于 '+esc(j.at||'')+'（点一下连日期一起填）')
      : ('pixiv 热门标签 · 共 '+((j.tags||[]).length)+' 个 · 更新于 '+esc(j.at||'')+'（点一下就填入标签）');
  }catch(e){
    tip.textContent='拉取失败：'+e.message+'（点刷新重试）';
  }
  hotBusy=false;
}
document.getElementById('hotBtn').onclick=()=>{
  const p=document.getElementById('hot');
  if(p.classList.contains('show')) hotShut(); else hotOpen();
};
document.getElementById('hotClose').onclick=hotShut;
document.getElementById('hotRefresh').onclick=()=>loadHot();
document.getElementById('hotGo').onclick=()=>{ if(!document.getElementById('hotDate').value){ document.getElementById('hotTip').textContent='先选一天'; return; } loadHot(); };
document.getElementById('hotToday').onclick=()=>{ document.getElementById('hotDate').value=''; loadHot(); };
document.getElementById('hotDate').onchange=()=>{ if(document.getElementById('hot').classList.contains('show')) loadHot(); };
document.getElementById('hotAuto').onclick=()=>{
  hotAutoOn=!hotAutoOn;
  document.getElementById('hotAuto').textContent='自动刷新：'+(hotAutoOn?'开':'关');
  if(hotAutoOn && document.getElementById('hot').classList.contains('show')) startHotTimer(); else stopHotTimer();
};
document.getElementById('hotList').addEventListener('click',e=>{
  const c=e.target.closest('.chip'); if(!c) return;
  document.getElementById('tag').value=c.dataset.tag;
  // 看的是某一天的热门标签 -> 顺便把搜索的「从」设成那天，搜出来才对得上
  const d=(document.getElementById('hotDate').value||'').trim();
  if(/^\d{4}-\d{2}-\d{2}$/.test(d)){
    const y=d.slice(0,4), m=+d.slice(5,7), day=+d.slice(8,10);
    document.getElementById('fy').value=y;
    document.getElementById('fm').value=m;
    fillDays('fd', y, m);
    document.getElementById('fd').value=day;
  }
  hotShut();
  search();
});
document.getElementById('hot').onclick=e=>{ if(e.target.id==='hot') hotShut(); };

initDate(); loadState(); render();
</script>
</body></html>
'@

# ---------------------------------------------------------------- 请求处理
function Invoke-PickerRequest {
    param([string]$Method, [string]$RawUrl, [string]$Body)

    $u = Split-RawUrl $RawUrl
    $q = $u.query

    switch ($u.path) {
        '/' { return New-TextResponse $html 'text/html; charset=utf-8' }
        '/index.html' { return New-TextResponse $html 'text/html; charset=utf-8' }
        '/favicon.ico' { return New-TextResponse '' 'text/plain' 204 }

        # 启动脚本用它判断"起来的到底是不是我"，避免端口被别的程序占着时误判成功
        '/api/ping' { return New-JsonResponse @{ app = 'pixiv-picker'; ok = 1 } }

        '/api/state' {
            $s = Get-Settings
            $userName = [string]$script:SelfName
            if (-not $userName -and (Test-Path -LiteralPath $script:AccessPath)) {
                try { $userName = [string](Get-Content -LiteralPath $script:AccessPath -Raw -Encoding UTF8 | ConvertFrom-Json).user } catch { }
            }
            return New-JsonResponse @{
                token      = (Test-PixivTokenFile)
                user       = $userName
                proxy      = [string]$s.proxy
                library    = [string]$s.library
                export     = [string]$s.export
                portPicker = [int]$s.portPicker
                portIngest = [int]$s.portIngest
            }
        }

        # 热门标签：不带日期走官方 trend_tags；带日期就把那天的日榜作品标签按出现次数+收藏加权
        '/api/trending' {
            try {
                $date = [string]$q['date']
                if ($date -and $date -notmatch '^\d{4}-\d{2}-\d{2}$') { $date = '' }
                $now = Get-Date
                $hit = $script:TrendCache[$date]
                if ($hit -and ($now - $hit.at).TotalSeconds -lt 300) {
                    return New-TextResponse $hit.json 'application/json; charset=utf-8'
                }
                $tags = @()
                if (-not $date) {
                    $r = Invoke-PixivApi 'https://app-api.pixiv.net/v1/trending-tags/illust?filter=for_android'
                    foreach ($t in @($r.trend_tags)) {
                        $tags += [pscustomobject]@{
                            tag = [string]$t.tag; zh = [string]$t.translated_name
                            title = [string]$t.illust.title; id = [string]$t.illust.id; n = 0
                        }
                    }
                } else {
                    $r = Invoke-PixivApi ("https://app-api.pixiv.net/v1/illust/ranking?mode=day&date=$date&filter=for_android")
                    $agg = @{}
                    foreach ($it in @($r.illusts)) {
                        $bm = 0
                        [void][int]::TryParse([string]$it.total_bookmarks, [ref]$bm)
                        foreach ($t in @($it.tags)) {
                            $name = [string]$t.name
                            if (-not $name) { continue }
                            if (-not $agg.ContainsKey($name)) {
                                $agg[$name] = [pscustomobject]@{
                                    tag = $name; zh = [string]$t.translated_name
                                    title = [string]$it.title; id = [string]$it.id
                                    n = 0; bm = 0
                                }
                            }
                            $agg[$name].n = $agg[$name].n + 1
                            $agg[$name].bm = $agg[$name].bm + $bm
                        }
                    }
                    $tags = @($agg.Values | Sort-Object -Property @{Expression='n';Descending=$true}, @{Expression='bm';Descending=$true} | Select-Object -First 60 |
                              ForEach-Object { [pscustomobject]@{ tag = $_.tag; zh = $_.zh; title = $_.title; id = $_.id; n = $_.n } })
                }
                $json = (@{ tags = $tags; at = $now.ToString('HH:mm:ss'); count = $tags.Count; date = $date } | ConvertTo-Json -Depth 5 -Compress)
                $script:TrendCache[$date] = @{ at = $now; json = $json }
                return New-TextResponse $json 'application/json; charset=utf-8'
            } catch {
                Write-Log ('热门标签失败：' + $_.Exception.Message)
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/api/search' {
            $tag = [string]$q['tag']
            if (-not $tag) { return New-ErrorResponse '缺少标签' 400 }
            $want = 50
            [void][int]::TryParse([string]$q['count'], [ref]$want)
            if ($want -lt 1) { $want = 50 }
            if ($want -gt 2000) { $want = 2000 }
            $from = [string]$q['from']
            if ($from -and $from -notmatch '^\d{4}-\d{2}-\d{2}$') { $from = '' }
            $type = [string]$q['type']
            $r18 = [string]$q['r18']
            $min = 0
            [void][int]::TryParse([string]$q['min'], [ref]$min)
            if ($min -lt 0) { $min = 0 }
            $ai = [string]$q['ai']
            # 分批抓：pages=这一轮最多翻几页，scanned=之前已经翻过的页数，cap=总上限，next=上一轮给的续抓地址
            $budget = 50
            [void][int]::TryParse([string]$q['pages'], [ref]$budget)
            if ($budget -lt 1) { $budget = 50 }
            if ($budget -gt 500) { $budget = 500 }
            $scanned = 0
            [void][int]::TryParse([string]$q['scanned'], [ref]$scanned)
            if ($scanned -lt 0) { $scanned = 0 }
            $cap = 500
            [void][int]::TryParse([string]$q['cap'], [ref]$cap)
            if ($cap -lt 1) { $cap = 500 }
            $next = [string]$q['next']
            try {
                if ($scanned -ge $cap) {
                    return New-JsonResponse @{ items = @(); want = $want; capped = $true; exhausted = $false; pages = 0; scanned = $scanned; next = ''; done = $true }
                }
                $res = Search-PixivTag -Tag $tag -From $from -Want $want -Type $type -R18 $r18 -MinBookmarks $min -Ai $ai -Next $next -Scanned $scanned -PageBudget $budget -Cap $cap
                Write-Log ('搜索 ' + $tag + '，第 ' + ($scanned + 1) + '-' + $res.scanned + ' 页，本轮得 ' + @($res.items).Count + ' 件，累计翻 ' + $res.scanned + ' 页' + $(if ($ai) { '（AI=' + $ai + '）' } else { '' }))
                return New-JsonResponse @{
                    items     = @($res.items)
                    want      = $want
                    capped    = [bool]$res.capped
                    exhausted = [bool]$res.exhausted
                    pages     = [int]$res.pages
                    scanned   = [int]$res.scanned
                    next      = [string]$res.next
                    done      = [bool]($res.exhausted -or $res.capped)
                }
            } catch {
                Write-Log ('搜索失败：' + $_.Exception.Message)
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/img' {
            $target = [string]$q['u']
            if (-not $target) { return New-TextResponse 'no url' 'text/plain' 400 }
            $s = Get-Settings
            $file = Join-Path $thumbCacheDir ('t_' + [Math]::Abs($target.GetHashCode()) + '.jpg')

            # 命中缓存就直接给，省掉一次网络往返
            if (Test-ImageFile $file) { return New-FileResponse $file 'image/jpeg' }
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }

            # 没命中：起一个 curl 挂到服务循环里，多张图可以同时抓，不用一张张排队
            $part = $file + '.' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.part'
            $proxyPart = ''
            if ($s.proxy) { $proxyPart = ' -x "' + [string]$s.proxy + '"' }
            $argLine = '-sS --fail --location --connect-timeout 10 --max-time 40' +
                       ' -A "' + $script:BrowserUA + '"' +
                       ' -H "Referer: https://www.pixiv.net/"' +
                       $proxyPart +
                       ' -o "' + $part + '" "' + $target + '"'
            $proc = Start-Process -FilePath 'curl.exe' -ArgumentList $argLine -WindowStyle Hidden -PassThru

            return @{
                defer   = $true
                proc    = $proc
                part    = $part
                file    = $file
                started = (Get-Date)
                finish  = {
                    param($job)
                    $ok = $false
                    try {
                        if ($job.proc.HasExited -and $job.proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $job.part)) {
                            if ((Get-Item -LiteralPath $job.part).Length -gt 1024) {
                                Move-Item -LiteralPath $job.part -Destination $job.file -Force
                                $ok = $true
                            }
                        }
                    } catch { }
                    if (-not $ok) {
                        # 失败的东西一律不留，下次请求重新抓，避免破图被缓存钉死
                        if (Test-Path -LiteralPath $job.part) { Remove-Item -LiteralPath $job.part -Force -ErrorAction SilentlyContinue }
                        return New-TextResponse 'fail' 'text/plain; charset=utf-8' 404
                    }
                    return New-FileResponse $job.file 'image/jpeg'
                }
            }
        }

        '/api/add' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            try { $payload = $Body | ConvertFrom-Json } catch { return New-ErrorResponse '请求体不是合法 JSON' 400 }
            # 新格式 items=[{id,pages:[0]}]（pages 为 null 表示整本）；老格式 ids=[...] 继续兼容
            $entries = New-Object System.Collections.ArrayList
            if ($payload.items) {
                foreach ($it in @($payload.items)) {
                    $sel = $null
                    if ($null -ne $it.pages) {
                        $tmp = @()
                        foreach ($x in @($it.pages)) { $tmp += [int]$x }
                        if ($tmp.Count -gt 0) { $sel = $tmp }
                    }
                    [void]$entries.Add([pscustomobject]@{ id = [string]$it.id; pages = $sel })
                }
            } else {
                foreach ($id in @($payload.ids)) { [void]$entries.Add([pscustomobject]@{ id = [string]$id; pages = $null }) }
            }
            $ok = 0; $skip = 0; $fail = @()
            foreach ($e in $entries) {
                $id = $e.id
                $row = $script:SearchCache[[string]$id]
                if (-not $row) { $fail += "$id(未在本次搜索结果里，重新搜一次)"; continue }
                $allFiles = @($row.files)
                $selIdx = @()
                $wantPages = @($e.pages | Where-Object { $null -ne $_ })
                if ($wantPages.Count -gt 0) {
                    foreach ($pi in $wantPages) { if ($pi -ge 0 -and $pi -lt $allFiles.Count) { $selIdx += [int]$pi } }
                    if ($selIdx.Count -eq 0) { $fail += "$id(选中的页不存在，共 $($allFiles.Count) 页)"; continue }
                } else {
                    for ($i = 0; $i -lt $allFiles.Count; $i++) { $selIdx += $i }
                }
                $pagesArr = @()
                # no 记原图的真实页号（从 1 数）：只挑第 3 张时文件名是 _p3，不会错标成 _p0
                foreach ($pi in $selIdx) { $pagesArr += @{ url = $allFiles[$pi]; w = 0; h = 0; no = ($pi + 1) } }
                $bodyOut = @{
                    id = $row.id; title = $row.title; author = $row.author; authorId = $row.authorId
                    tags = @($row.tags); date = $row.date; r18 = [bool]$row.r18; pages = $pagesArr
                } | ConvertTo-Json -Depth 6 -Compress
                try {
                    # 必须显式送 UTF-8 字节：PS 5.1 的 Invoke-RestMethod 直接把字符串当 body 会按 ASCII 编码，日文/中文会变成 ?
                    $bytes = [Text.Encoding]::UTF8.GetBytes($bodyOut)
                    $r = Invoke-RestMethod -Uri ('http://127.0.0.1:' + $ingestPort + '/add') -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 60
                    if ($r.skip) { $skip++ } else { $ok++ }
                } catch {
                    $fail += "$id($($_.Exception.Message))"
                }
            }
            return New-JsonResponse @{ ok = $ok; skip = $skip; fail = @($fail) }
        }

        '/api/token/login' {
            $pair = New-PkcePair
            $script:Pkce = @{ verifier = $pair.verifier; challenge = $pair.challenge; time = (Get-Date) }
            # 同时写一份交接文件：浏览器把 pixiv:// 回调交给 token-grab.ps1 时，那边要拿同一个 verifier
            try { Set-PkceHandoff $pair.verifier } catch { }
            return New-JsonResponse @{ url = (Get-PixivLoginUrl $pair.challenge) }
        }

        '/api/token/auto' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            $r = Start-TokenAutoWait
            if ($r.error) { return New-ErrorResponse $r.error 500 }
            return New-JsonResponse @{ ok = 1; url = $r.url; msg = '登录页已打开，正在盯地址栏' }
        }

        '/api/token/state' {
            $w = $script:TokenWait
            # token.txt 存在就算成功——可能是本进程从地址栏抓到的，也可能是
            # pixiv:// 回调交给 token-grab.ps1 写进来的，两种都认
            if (Test-PixivTokenFile) {
                $user = ''
                try { $user = [string](Get-PixivUser) } catch { }
                if ($w) { $w.saved = $true }
                return New-JsonResponse @{
                    waiting = 0; saved = 1; user = $user
                    msg     = '令牌已保存' + $(if ($user) { '，登录为 ' + $user } else { '' })
                }
            }
            if (-not $w) { return New-JsonResponse @{ waiting = 0; saved = 0; msg = ''; user = '' } }
            return New-JsonResponse @{
                waiting = [int](-not $w.saved)
                saved   = [int]$w.saved
                msg     = [string]$w.msg
                user    = $(if ($w.saved) { [string]$script:SelfName } else { '' })
            }
        }

        '/api/token/reload' {
            # 令牌被外部改过（比如 token-grab.ps1 回调写入）时，重新加载
            $script:AccessToken = $null
            $script:AccessExp = [DateTime]::MinValue
            $script:SelfName = ''
            try {
                $script:SelfName = [string](Get-PixivUser)
                return New-JsonResponse @{ ok = 1; user = $script:SelfName }
            } catch {
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/api/token/code' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            $verifier = if ($script:Pkce) { $script:Pkce.verifier } else { Get-PkceHandoff }
            if (-not $verifier) { return New-ErrorResponse '请先点「打开 pixiv 登录页」，流程要从那一步开始' 400 }
            $input = ''
            try { $input = [string](($Body | ConvertFrom-Json).input) } catch { }
            $code = Get-CodeFromInput $input
            if (-not $code) {
                if ($input -match 'post-redirect' -or $input -match 'accounts\.pixiv\.net') {
                    return New-ErrorResponse '这是登录后的中间跳转页，授权码还没出来。回到那一页，在地址栏按一次回车（或点页面上的「继续 / 打开应用」），等地址栏变成 pixiv://account/login?code=... 再整条复制过来' 400
                }
                if ($input -match 'code_challenge') {
                    return New-ErrorResponse '这是最开头的登录入口地址，不是回调地址。要登录成功、页面跳转之后出现的 pixiv://account/login?code=... 那条' 400
                }
                return New-ErrorResponse '没从里面找到 code，要复制登录后跳出的 pixiv://account/login?code=... 整条网址（不是登录页地址）' 400
            }
            try {
                $rt = Convert-PixivCodeToRefreshToken -Code $code -Verifier $verifier
                Save-RefreshToken $rt
                Clear-PkceHandoff
                $script:SelfName = [string](Get-PixivUser)
                $script:Pkce = $null
                Write-Log ('令牌已更新：' + $script:SelfName)
                return New-JsonResponse @{ ok = 1; user = $script:SelfName }
            } catch {
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/api/token/raw' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            $rt = ''
            try { $rt = [string](($Body | ConvertFrom-Json).token) } catch { }
            if (-not $rt) { return New-ErrorResponse 'token 是空的' 400 }
            try {
                Save-RefreshToken $rt
                $script:SelfName = [string](Get-PixivUser)
                Write-Log ('令牌已更新（手动粘贴）：' + $script:SelfName)
                return New-JsonResponse @{ ok = 1; user = $script:SelfName }
            } catch {
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/api/settings' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            try { $j = $Body | ConvertFrom-Json } catch { return New-ErrorResponse '请求体不是合法 JSON' 400 }
            foreach ($k in @('proxy', 'library', 'export')) {
                $p = $j.PSObject.Properties[$k]
                if ($p) { Set-SettingsValue $k ([string]$p.Value) }
            }
            foreach ($k in @('portPicker', 'portIngest')) {
                $p = $j.PSObject.Properties[$k]
                if ($p) {
                    $n = 0
                    if ([int]::TryParse([string]$p.Value, [ref]$n) -and $n -gt 1024 -and $n -lt 65535) { Set-SettingsValue $k $n }
                }
            }
            return New-JsonResponse @{ ok = 1 }
        }
    }

    New-TextResponse 'not found' 'text/plain; charset=utf-8' 404
}

# ---------------------------------------------------------------- 启动
try {
    Write-Log ('选图端启动，端口 ' + $Port)
    if (-not $NoOpen) { Start-Process ('http://127.0.0.1:' + $Port + '/') }
    Start-MiniHttpServer -Port $Port -Handler { param($m, $u, $b) Invoke-PickerRequest -Method $m -RawUrl $u -Body $b } -Idle { Update-TokenWait }
} catch {
    Write-Log ('选图端启动失败：' + $_.Exception.Message)
    Write-Host ('选图端启动失败：' + $_.Exception.Message) -ForegroundColor Red
    Write-Host ('详情见 ' + (Join-Path $LogDir 'app.log'))
}
