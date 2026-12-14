#Requires -Version 5.1
<#
  ingest.ps1 —— 下载/处理/导出端（默认 http://127.0.0.1:8790）

  收选图端发来的作品 -> 下原图 -> 生成看图档(长边 1600)与缩略图(长边 400)
  -> 落进图片库 -> 需要时分批导出到你指定的文件夹。

  这里刻意没有"上传到服务器"这类功能：只在你本机读写文件。
#>

param(
    [int]$Port = 0,
    [string]$Library = '',
    [string]$Export = '',
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

Add-Type -AssemblyName System.Drawing

$settings = Get-Settings
# 允许从命令行临时指定库目录/导出目录（老版采集器就是这么把库指到 04-库数据的），不写回 settings.json
if ($Library) {
    $script:SettingsOverride['library'] = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Library)
}
if ($Export) {
    $script:SettingsOverride['export'] = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Export)
}
if ($Library -or $Export) { $settings = Get-Settings }
if ($Port -le 0) { $Port = [int]$settings.portIngest }
Initialize-LibraryDirs | Out-Null

$script:LibraryDir = [string](Get-Settings).library
$script:QueueFile = Join-Path $script:LibraryDir 'queue.json'
$script:ExportedFile = Join-Path $script:LibraryDir 'exported.json'
$script:Queue = @()
$script:LastJob = ''
$script:CurrentDownload = $null
# 下载原图用的 UA：i.pximg.net 不认空 UA，直接 403
$script:BrowserUA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'

function Save-Queue {
    $tmp = $script:QueueFile + '.tmp'
    @{ version = 1; items = @($script:Queue) } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:QueueFile -Force
}

function Load-Queue {
    if (Test-Path -LiteralPath $script:QueueFile) {
        try {
            $j = Get-Content -LiteralPath $script:QueueFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.items) { $script:Queue = @($j.items) }
        } catch {
            Write-Log ('queue.json 读不出来，已当作空队列：' + $_.Exception.Message)
            $script:Queue = @()
        }
    }
}

function Get-ExportedMap {
    $map = @{}
    if (Test-Path -LiteralPath $script:ExportedFile) {
        try {
            $j = Get-Content -LiteralPath $script:ExportedFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $j.PSObject.Properties | ForEach-Object { $map[$_.Name] = $_.Value }
        } catch { }
    }
    $map
}

function Save-ExportedMap {
    param($Map)
    ($Map | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $script:ExportedFile -Encoding UTF8
}

# ---------------------------------------------------------------- 下载
function Get-UrlExtension {
    param([string]$Url)
    try {
        $path = ([uri]$Url).AbsolutePath
        $ext = [IO.Path]::GetExtension($path).ToLower()
        if ($ext -in @('.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp')) { return $ext }
    } catch { }
    '.jpg'
}

function Start-RemoteDownload {
    # 用独立进程跑 curl：主循环可以继续接请求，不会因为一张大图把入队/状态接口卡住
    # 注意：Start-Process 的参数是按空格拼接的，带空格的 UA / 路径必须自己加引号
    param([string]$Url, [string]$Target)
    $s = Get-Settings
    # 每次都用全新的 .part 名字：万一上一轮的 curl 还攥着旧文件（下载超时被杀时很常见），
    # 复用一个固定名字会直接报「正由另一进程使用」把整个作品打成 failed
    $partial = $Target + '.' + (Get-Date).ToString('HHmmssfff') + '.' + [guid]::NewGuid().ToString('N').Substring(0, 4) + '.part'
    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue }

    $proxyPart = ''
    if ($s.proxy) { $proxyPart = ' -x "' + [string]$s.proxy + '"' }
    # --connect-timeout：连不上（被墙、代理挂了）15 秒就认输，不然队列看着像死了
    # --speed-limit/--speed-time：连上了但长时间几乎没数据（代理卡死/被限速）也算失败，
    #   否则一张图能把整个队列拖 15 分钟（这是「卡在某一件不动」的典型原因）
    # --max-time 900：原图动辄 20MB，慢代理只有几十 KB/s，给足总时长
    $argLine = '-sS --fail --location --connect-timeout 15 --speed-limit 1024 --speed-time 30 --max-time 900' +
               ' -A "' + $script:BrowserUA + '"' +
               ' -H "Referer: https://www.pixiv.net/"' +
               $proxyPart +
               ' -o "' + $partial + '"' +
               ' "' + $Url + '"'

    # 把 curl 自己的报错留着：下载失败时能看到到底是 403、超时还是代理挂了
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
    if (-not $psi.FileName) { $psi.FileName = 'curl.exe' }
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # 先挂异步读取，避免 curl 输出多时把管道塞满卡死
    $errTask = $proc.StandardError.ReadToEndAsync()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    [pscustomobject]@{ proc = $proc; partial = $partial; target = $Target; errFile = $null; outFile = $null; errTask = $errTask; outTask = $outTask }
}

function Save-ResizedJpeg {
    param([string]$Source, [string]$Target, [int]$LongEdge, [int]$Quality)
    $img = [System.Drawing.Image]::FromFile($Source)
    try {
        $w = $img.Width; $h = $img.Height
        if ($w -le 0 -or $h -le 0) { throw '图片尺寸异常' }
        $long = [Math]::Max($w, $h)
        $scale = 1.0
        if ($long -gt $LongEdge) { $scale = $LongEdge / [double]$long }
        $nw = [int][Math]::Round($w * $scale); if ($nw -lt 1) { $nw = 1 }
        $nh = [int][Math]::Round($h * $scale); if ($nh -lt 1) { $nh = 1 }
        $bmp = New-Object System.Drawing.Bitmap($nw, $nh, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        try {
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try {
                $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
                $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
                $g.Clear([System.Drawing.Color]::White)
                $g.DrawImage($img, 0, 0, $nw, $nh)
            } finally { $g.Dispose() }
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
                Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
            $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
            $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [int64]$Quality)
            $bmp.Save($Target, $codec, $ep)
        } finally { $bmp.Dispose() }
    } finally { $img.Dispose() }
}

function Get-PagePaths {
    param($Item, [int]$Index)
    $s = Get-Settings
    $page = @($Item.pages)[$Index]
    $url = [string]$page.url
    if (-not $url) { throw '这一页没有图片地址' }
    $ext = Get-UrlExtension $url
    # no = 原图里的真实页号（只挑了某一页时，文件名别错标成 _p0）
    $no = $Index
    if ($null -ne $page.no -and "$($page.no)" -ne '') { $no = [int]$page.no }
    $stem = [string]$Item.id + '_p' + $no
    [pscustomobject]@{
        url   = $url
        stem  = $stem
        orig  = (Join-Path (Join-Path $s.library 'orig') ($stem + $ext))
        view  = (Join-Path (Join-Path $s.library 'view') ($stem + '.jpg'))
        thumb = (Join-Path (Join-Path $s.library 'thumb') ($stem + '.jpg'))
    }
}

function Complete-OnePage {
    param($Item, [int]$Index)
    $s = Get-Settings
    $paths = Get-PagePaths -Item $Item -Index $Index
    try {
        Save-ResizedJpeg -Source $paths.orig -Target $paths.view -LongEdge ([int]$s.viewEdge) -Quality ([int]$s.jpegViewQuality)
        Save-ResizedJpeg -Source $paths.orig -Target $paths.thumb -LongEdge ([int]$s.thumbEdge) -Quality ([int]$s.jpegThumbQuality)
    } catch {
        # 解码不了（极少见格式）就退而求其次，两份都塞原图，至少不丢内容
        Copy-Item -LiteralPath $paths.orig -Destination $paths.view -Force
        Copy-Item -LiteralPath $paths.orig -Destination $paths.thumb -Force
        Write-Log ("$($Item.id) p$Index 生成缩略图失败，已用原图顶替：" + $_.Exception.Message)
    }
}

function Step-Queue {
    # 状态机：一次只推进"一页"，且下载交给独立进程，主循环不等它
    if ($script:CurrentDownload) {
        $d = $script:CurrentDownload
        if (-not $d.proc.HasExited) { return $false }      # 还在下，先回去接请求

        $script:CurrentDownload = $null
        $item = $script:Queue | Where-Object { [string]$_.id -eq $d.id } | Select-Object -First 1
        if (-not $item) { return $true }

        try {
            # 用 .NET 进程对象才能稳定拿到 curl 的退出码：Start-Process -PassThru 在 5.1 下常常读成空值
            $ex = $null
            try { [void]$d.proc.WaitForExit(); $ex = [int]$d.proc.ExitCode } catch { $ex = $null }
            if ($null -eq $ex) { throw '下载进程状态未知（读不到 curl 退出码）' }
            if ($ex -ne 0) { throw ('下载失败 curl exit=' + $ex) }
            if (-not (Test-Path -LiteralPath $d.partial)) { throw '没有生成下载文件' }
            if ((Get-Item -LiteralPath $d.partial).Length -lt 128) { throw '下载到的文件是空的' }
            Move-Item -LiteralPath $d.partial -Destination $d.orig -Force
            if ($d.errFile -and (Test-Path -LiteralPath $d.errFile)) { Remove-Item -LiteralPath $d.errFile -Force -ErrorAction SilentlyContinue }
            if ($d.outFile -and (Test-Path -LiteralPath $d.outFile)) { Remove-Item -LiteralPath $d.outFile -Force -ErrorAction SilentlyContinue }
            Complete-OnePage -Item $item -Index ([int]$d.index)
            $item.got = [int]$d.index + 1
            $item.lastError = ''
            $item.failCount = 0
            $total = @($item.pages).Count
            if ([int]$item.got -ge $total) { $item.status = 'done'; $script:LastJob = '完成：' + $item.id }
            else { $script:LastJob = "下载中：$($item.id) $($item.got)/$total" }
        } catch {
            if ($d.partial -and (Test-Path -LiteralPath $d.partial)) { Remove-Item -LiteralPath $d.partial -Force -ErrorAction SilentlyContinue }
            # 把 curl 自己的报错带上，不然只能看到 exit code
            $curlMsg = ''
            if ($d.errTask) {
                try { $curlMsg = ([string]$d.errTask.Result -replace '\s+', ' ').Trim() } catch { }
            }
            if ($d.errFile -and (Test-Path -LiteralPath $d.errFile)) {
                try { $curlMsg = ((Get-Content -LiteralPath $d.errFile -Raw -ErrorAction SilentlyContinue) -replace '\s+', ' ').Trim() } catch { }
                Remove-Item -LiteralPath $d.errFile -Force -ErrorAction SilentlyContinue
            }
            if ($d.outFile -and (Test-Path -LiteralPath $d.outFile)) { Remove-Item -LiteralPath $d.outFile -Force -ErrorAction SilentlyContinue }
            $item.failCount = [int]$item.failCount + 1
            $item.lastError = [string]$_.Exception.Message
            if ($curlMsg) { $item.lastError = $item.lastError + ' | ' + $curlMsg }
            if ([int]$item.failCount -ge 3) { $item.status = 'failed' } else { $item.status = 'pending' }
            $script:LastJob = "失败：$($item.id) p$($d.index)（$($item.lastError)）"
            Write-Log $script:LastJob
        }
        Save-Queue
        return $true
    }

    $item = $script:Queue | Where-Object { $_.status -eq 'pending' -or $_.status -eq 'working' } | Select-Object -First 1
    if (-not $item) { return $false }

    $total = @($item.pages).Count
    $index = [int]$item.got
    if ($index -ge $total) {
        $item.status = 'done'
        $script:LastJob = '完成：' + $item.id
        Save-Queue
        return $true
    }

    $item.status = 'working'
    Save-Queue
    try {
        $paths = Get-PagePaths -Item $item -Index $index
        $d = Start-RemoteDownload -Url $paths.url -Target $paths.orig
        $script:CurrentDownload = [pscustomobject]@{
            id      = [string]$item.id
            index   = $index
            proc    = $d.proc
            partial = $d.partial
            orig    = $d.target
        }
        $script:LastJob = "下载中：$($item.id) $($index + 1)/$total"
    } catch {
        $item.failCount = [int]$item.failCount + 1
        $item.lastError = [string]$_.Exception.Message
        if ([int]$item.failCount -ge 3) { $item.status = 'failed' } else { $item.status = 'pending' }
        Write-Log ("启动下载失败 $($item.id) p$index：" + $item.lastError)
        Save-Queue
    }
    $true
}

# ---------------------------------------------------------------- 导出
function Get-SafeName {
    param([string]$Text)
    $t = [string]$Text
    $t = $t -replace '[\\/:*?"<>|\r\n\t]', '_'
    $t = $t -replace '\s+', ' '
    $t = $t.Trim().TrimEnd('.')
    if (-not $t) { $t = 'untitled' }
    if ($t.Length -gt 60) { $t = $t.Substring(0, 60) }
    $t
}

function Invoke-ExportWorks {
    param([string]$Dest, [bool]$IncludeExported)

    $s = Get-Settings
    if (-not $Dest) { $Dest = $s.export }
    if (-not [IO.Path]::IsPathRooted($Dest)) { $Dest = Join-Path (Get-AppDir) $Dest }
    if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Force -Path $Dest | Out-Null }

    $exported = Get-ExportedMap
    $targets = @($script:Queue | Where-Object {
        $_.status -eq 'done' -and ($IncludeExported -or -not $exported.ContainsKey([string]$_.id))
    })

    $copiedWorks = 0; $copiedFiles = 0; $fail = @(); $rows = @()

    foreach ($item in $targets) {
        try {
            $folderName = [string]$item.id + '_' + (Get-SafeName $item.title)
            $folder = Join-Path $Dest $folderName
            if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }

            $fileRows = @()
            foreach ($sub in @('orig', 'view', 'thumb')) {
                $srcDir = Join-Path $s.library $sub
                if (-not (Test-Path -LiteralPath $srcDir)) { continue }
                $dstDir = Join-Path $folder $sub
                if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }

                $files = Get-ChildItem -LiteralPath $srcDir -File -Filter ([string]$item.id + '_p*')
                foreach ($f in $files) {
                    $dst = Join-Path $dstDir $f.Name
                    Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
                    $copiedFiles++
                    $pageNo = 0
                    if ($f.BaseName -match '_p(\d+)$') { $pageNo = [int]$matches[1] }
                    $fileRows += [pscustomobject]@{
                        作品ID   = [string]$item.id
                        标题     = [string]$item.title
                        作者     = [string]$item.author
                        作者ID   = [string]$item.authorId
                        投稿日期 = [string]$item.date
                        R18      = $(if ($item.r18) { '是' } else { '否' })
                        页码     = ($pageNo + 1)
                        类型     = $sub
                        文件     = $dst
                    }
                }
            }

            $info = [pscustomobject]@{
                id       = [string]$item.id
                title    = [string]$item.title
                author   = [string]$item.author
                authorId = [string]$item.authorId
                tags     = @($item.tags)
                date     = [string]$item.date
                r18      = [bool]$item.r18
                pages    = @($item.pages).Count
                source   = 'https://www.pixiv.net/artworks/' + [string]$item.id
                exportedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            }
            ($info | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Join-Path $folder 'info.json') -Encoding UTF8

            $rows += $fileRows
            $exported[[string]$item.id] = [pscustomobject]@{ dest = $folder; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
            $copiedWorks++
        } catch {
            $fail += ("$($item.id) " + $_.Exception.Message)
            Write-Log ('导出失败 ' + $item.id + '：' + $_.Exception.Message)
        }
    }

    if ($rows.Count -gt 0) {
        $csv = Join-Path $Dest '作品清单.csv'
        $header = '作品ID,标题,作者,作者ID,投稿日期,R18,页码,类型,文件'
        $lines = New-Object System.Collections.ArrayList
        foreach ($r in $rows) {
            $vals = @($r.作品ID, $r.标题, $r.作者, $r.作者ID, $r.投稿日期, $r.R18, $r.页码, $r.类型, $r.文件) |
                ForEach-Object { '"' + ([string]$_).Replace('"', '""') + '"' }
            [void]$lines.Add(($vals -join ','))
        }
        if (-not (Test-Path -LiteralPath $csv)) { [void]$lines.Insert(0, $header) }
        Add-Content -LiteralPath $csv -Value ($lines -join "`r`n") -Encoding UTF8
    }

    Save-ExportedMap $exported
    @{
        ok    = $copiedWorks
        files = $copiedFiles
        fail  = @($fail)
        dest  = $Dest
    }
}

# ---------------------------------------------------------------- 选择文件夹
function Show-FolderDialog {
    param([string]$Title, [string]$Start)
    $shell = New-Object -ComObject Shell.Application
    $folder = $shell.BrowseForFolder(0, $Title, 0x00000001, $Start)
    if ($folder -and $folder.Self) { return [string]$folder.Self.Path }
    ''
}

# ---------------------------------------------------------------- 页面
$html = @'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>pixiv 下载队列</title>
<style>
*{box-sizing:border-box}
body{margin:0;background:#14131c;color:#eee;font:14px/1.5 system-ui,"Microsoft YaHei",sans-serif}
header{position:sticky;top:0;z-index:9;background:#1d1b29;padding:12px 16px;border-bottom:1px solid #2e2b40}
h1{font-size:16px;margin:0 0 10px}
.bar{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
button{background:#6c63ff;color:#fff;border:0;padding:8px 14px;border-radius:8px;cursor:pointer;font-size:13px}
button.ghost{background:#2b2842}
button:disabled{opacity:.5;cursor:default}
input[type=text]{background:#26243a;border:1px solid #3b3757;color:#fff;padding:8px 12px;border-radius:8px;font-size:13px}
#dest{width:min(420px,50vw)}
.stat{color:#9d99b8;font-size:12px}
#list{padding:16px;display:flex;flex-direction:column;gap:10px}
.row{display:flex;gap:12px;background:#1e1c2b;border:1px solid #2b2842;border-radius:10px;padding:10px;align-items:center}
.row img{width:64px;height:64px;object-fit:cover;border-radius:8px;background:#2a2740;flex:none}
.row .info{flex:1;min-width:0}
.row .tt{font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.row .au{font-size:12px;color:#9d99b8}
.row .st{font-size:12px;margin-top:3px}
.row .err{color:#ff8a8a;font-size:12px;margin-top:3px;word-break:break-all}
.s-pending{color:#9d99b8}.s-working{color:#ffce56}.s-done{color:#5ce27a}.s-failed{color:#ff6b6b}
a{color:#8b83ff}
#msg{font-size:12px;color:#9d99b8;margin-left:auto}
.empty{color:#9d99b8;padding:24px}
</style></head><body>
<header>
  <h1>下载队列 · 处理完可以导出到任意文件夹</h1>
  <div class="bar">
    <span class="stat" id="counts">读取中…</span>
    <button id="btnRetry" class="ghost">重试失败的</button>
    <input id="dest" type="text" placeholder="导出到…（留空=软件目录下的 export）">
    <button id="btnBrowse" class="ghost">浏览…</button>
    <button id="btnExport">导出</button>
    <label class="stat"><input type="checkbox" id="chkAll"> 包含已导出过的</label>
    <button id="btnLib" class="ghost">打开图片库</button>
    <span id="msg"></span>
  </div>
</header>
<div id="list"></div>
<script>
async function getJson(u,opt){ const r=await fetch(u,opt); return r.json(); }
function postJson(u,obj){ return getJson(u,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(obj||{})}); }
function esc(s){return (s||'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]))}
const LABEL={pending:'待下载',working:'下载中',done:'已完成',failed:'失败'};
async function load(){
  let j;
  try{ j=await getJson('/api/status'); }catch(e){ return; }
  document.getElementById('counts').textContent='共 '+j.total+' 件 · 完成 '+j.done+' · 待处理 '+j.waiting+' · 失败 '+j.failed;
  if(!document.getElementById('dest').value && j.export) document.getElementById('dest').placeholder='留空= '+j.export;
  const list=document.getElementById('list');
  if(!j.items.length){ list.innerHTML='<div class="empty">队列是空的。去选图页挑几张，点「入队下载」。</div>'; return; }
  list.innerHTML=j.items.map(it=>`
    <div class="row">
      <img src="/thumb?id=${it.id}&p=0" onerror="this.style.visibility='hidden'">
      <div class="info">
        <div class="tt">${esc(it.title)}</div>
        <div class="au">${esc(it.author)} · ${it.date} · ${it.total}页${it.r18?' · R-18':''}</div>
        <div class="st s-${it.status}">${LABEL[it.status]||it.status}${it.total>1?' · '+it.got+'/'+it.total:''}</div>
        ${it.lastError?'<div class="err">'+esc(it.lastError)+'</div>':''}
      </div>
    </div>`).join('');
}
document.getElementById('btnRetry').onclick=async()=>{ const j=await postJson('/api/retry',{}); document.getElementById('msg').textContent='已重置 '+j.ok+' 件'; load(); };
document.getElementById('btnBrowse').onclick=async()=>{
  document.getElementById('msg').textContent='等对话框…';
  const j=await getJson('/api/pick-folder');
  document.getElementById('msg').textContent='';
  if(j.path) document.getElementById('dest').value=j.path;
};
document.getElementById('btnExport').onclick=async()=>{
  const btn=document.getElementById('btnExport'); btn.disabled=true; btn.textContent='导出中…';
  const j=await postJson('/api/export',{dest:document.getElementById('dest').value.trim(),all:document.getElementById('chkAll').checked});
  btn.disabled=false; btn.textContent='导出';
  if(j.error){ document.getElementById('msg').textContent='导出失败：'+j.error; return; }
  let s='已导出 '+j.ok+' 件作品 / '+j.files+' 个文件 → '+j.dest;
  if(j.fail&&j.fail.length) s+='（失败 '+j.fail.length+' 件）';
  if(j.ok===0) s='没有新的可导出作品（勾上「包含已导出过的」可重新导出）';
  document.getElementById('msg').textContent=s;
  load();
};
document.getElementById('btnLib').onclick=()=>postJson('/api/open',{which:'library'});
setInterval(load,2000); load();
</script></body></html>
'@

# ---------------------------------------------------------------- 请求处理
function Invoke-IngestRequest {
    param([string]$Method, [string]$RawUrl, [string]$Body)

    $u = Split-RawUrl $RawUrl
    $q = $u.query

    switch ($u.path) {
        '/' { return New-TextResponse $html 'text/html; charset=utf-8' }
        '/favicon.ico' { return New-TextResponse '' 'text/plain' 204 }

        '/api/status' {
            $items = @($script:Queue | ForEach-Object {
                [pscustomobject]@{
                    id        = [string]$_.id
                    title     = [string]$_.title
                    author    = [string]$_.author
                    date      = [string]$_.date
                    r18       = [bool]$_.r18
                    status    = [string]$_.status
                    got       = [int]$_.got
                    total     = @($_.pages).Count
                    lastError = [string]$_.lastError
                }
            })
            $done = @($script:Queue | Where-Object { $_.status -eq 'done' }).Count
            $failed = @($script:Queue | Where-Object { $_.status -eq 'failed' }).Count
            $items = @($items | Sort-Object @{ Expression = { if ($_.status -eq 'working') { 0 } elseif ($_.status -eq 'failed') { 1 } elseif ($_.status -eq 'pending') { 2 } else { 3 } } }, @{ Expression = 'id'; Descending = $true })
            return New-JsonResponse @{
                total   = $script:Queue.Count
                done    = $done
                failed  = $failed
                waiting = ($script:Queue.Count - $done - $failed)
                export  = [string](Get-Settings).export
                job     = $script:LastJob
                items   = $items
            }
        }

        '/thumb' {
            $id = [string]$q['id']
            $p = 0
            [void][int]::TryParse([string]$q['p'], [ref]$p)
            if ($id -notmatch '^\d+$') { return New-TextResponse 'bad id' 'text/plain' 400 }
            $s = Get-Settings
            foreach ($ext in @('.jpg', '.png', '.webp')) {
                $f = Join-Path (Join-Path $s.library 'thumb') ($id + '_p' + $p + $ext)
                if (Test-Path -LiteralPath $f) { return New-FileResponse $f (Get-ContentTypeByExt $f) }
            }
            return New-TextResponse 'no thumb' 'text/plain' 404
        }

        '/add' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            try { $p = $Body | ConvertFrom-Json } catch { return New-ErrorResponse '请求体不是合法 JSON' 400 }
            $id = [string]$p.id
            if ($id -notmatch '^\d+$') { return New-ErrorResponse '作品 id 不对' 400 }
            $exist = $script:Queue | Where-Object { [string]$_.id -eq $id } | Select-Object -First 1
            if ($exist) { return New-JsonResponse @{ ok = 0; skip = 1; id = $id } }

            $pages = @()
            foreach ($pg in @($p.pages)) {
                # 兼容几种不太规范的上游写法：url 是数组、或用空格把多个地址挤在一个字符串里
                $rawList = @()
                if ($pg.url -is [array]) { $rawList = @($pg.url) }
                elseif ($pg.url) { $rawList = @(([string]$pg.url) -split '\s+') }
                foreach ($u in $rawList) {
                    if ($u) { $pages += [pscustomobject]@{ url = [string]$u; w = [int]$pg.w; h = [int]$pg.h; no = [int]$pg.no } }
                }
            }
            if ($pages.Count -eq 0) { return New-ErrorResponse '没有可下载的文件地址' 400 }

            $item = [pscustomobject]@{
                id        = $id
                title     = [string]$p.title
                author    = [string]$p.author
                authorId  = [string]$p.authorId
                tags      = @($p.tags)
                date      = [string]$p.date
                r18       = [bool]$p.r18
                pages     = $pages
                got       = 0
                status    = 'pending'
                failCount = 0
                lastError = ''
                added     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            }
            $script:Queue = @($script:Queue) + $item
            Save-Queue
            Write-Log ('入队 ' + $id + ' ' + $item.title)
            return New-JsonResponse @{ ok = 1; skip = 0; id = $id }
        }

        '/api/retry' {
            $n = 0
            foreach ($it in $script:Queue) {
                if ($it.status -eq 'failed') { $it.status = 'pending'; $it.failCount = 0; $it.lastError = ''; $n++ }
            }
            if ($n -gt 0) { Save-Queue }
            return New-JsonResponse @{ ok = $n }
        }

        '/api/export' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            $dest = ''
            $all = $false
            try {
                $j = $Body | ConvertFrom-Json
                $dest = [string]$j.dest
                if ($j.PSObject.Properties['all']) { $all = [bool]$j.all }
            } catch { }
            try {
                $r = Invoke-ExportWorks -Dest $dest -IncludeExported $all
                Write-Log ('导出 ' + $r.ok + ' 件 -> ' + $r.dest)
                return New-JsonResponse $r
            } catch {
                return New-ErrorResponse $_.Exception.Message 500
            }
        }

        '/api/pick-folder' {
            try {
                $s = Get-Settings
                $start = [string]$s.export
                if (-not (Test-Path -LiteralPath $start)) { $start = [string]$s.library }
                $p = Show-FolderDialog -Title '选择导出到的文件夹' -Start $start
                return New-JsonResponse @{ path = $p }
            } catch {
                return New-ErrorResponse ('打开选择框失败：' + $_.Exception.Message + '（可以直接在输入框里粘路径）') 500
            }
        }

        '/api/open' {
            if ($Method -ne 'POST') { return New-ErrorResponse 'need POST' 400 }
            $which = 'library'
            try { $which = [string](($Body | ConvertFrom-Json).which) } catch { }
            $s = Get-Settings
            $target = if ($which -eq 'export') { [string]$s.export } else { [string]$s.library }
            if (Test-Path -LiteralPath $target) { Start-Process explorer.exe $target }
            return New-JsonResponse @{ ok = 1; path = $target }
        }
    }

    New-TextResponse 'not found' 'text/plain; charset=utf-8' 404
}

# ---------------------------------------------------------------- 启动
Load-Queue
Save-Queue
Write-Log ('下载端启动，端口 ' + $Port + '，库目录 ' + $script:LibraryDir)

try {
    if (-not $NoOpen) { Start-Process ('http://127.0.0.1:' + $Port + '/') }
    Start-MiniHttpServer -Port $Port `
        -Handler { param($m, $u, $b) Invoke-IngestRequest -Method $m -RawUrl $u -Body $b } `
        -Idle { Step-Queue } `
        -IdleIntervalMs 100
} catch {
    Write-Log ('下载端启动失败：' + $_.Exception.Message)
    Write-Host ('下载端启动失败：' + $_.Exception.Message) -ForegroundColor Red
    Write-Host ('详情见 ' + (Join-Path $LogDir 'app.log'))
}
