<#
.SYNOPSIS
  57890（buddy-switch）vs 57913（workbuddy 工作台）只读对照测量：
  首屏资源清单 / 列表接口 P50/P95+字节+分页字段 / 秒级长尾分布。

.DESCRIPTION
  两侧完全同参同法：复用连接的 HttpClient、10s 超时、分位数 + 长尾率。
  - 首屏：抓 / HTML，解析 JS/CSS，逐个记录体积 / TTFB / 总耗时 / Cache-Control /
    Content-Encoding / ETag，统计首屏请求数。
  - 长尾：对 / 串行打 LongTailSamples 次，输出 >500ms / >1s / >2s 比例与最慢前 10 样本。
  - 列表：逐端点采 ListSamples 次，记录 P50/P95/P99、响应字节、是否含分页字段。
  只读、低负载；不碰 POST / 写接口 / 上游模型；本轮并发上限 1。

.PARAMETER LongTailSamples
  长尾采样次数（默认 100）。

.PARAMETER ListSamples
  列表接口每端点样本数（默认 15）。

.EXAMPLE
  pwsh ./bench-compare.ps1
#>
[CmdletBinding()]
param(
    [string]$BaseA = 'http://127.0.0.1:57890',
    [string]$LabelA = '57890 buddy-switch',
    [string]$BaseB = 'http://127.0.0.1:57913',
    [string]$LabelB = '57913 workbuddy',
    [int]$LongTailSamples = 100,
    [int]$ListSamples = 15,
    [int]$TimeoutSec = 10,
    [string]$OutDir = (Split-Path -Parent $PSScriptRoot | Join-Path -ChildPath 'results'),
    [string]$Stage = 'baseline'
)

. (Join-Path $PSScriptRoot 'bench-common.ps1')

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

# 分页字段候选（出现在响应 JSON 任意层级即标记）
$script:PaginationKeys = @('total', 'limit', 'offset', 'cursor', 'page', 'pageSize', 'pageToken', 'hasMore')

function Get-ProbeRequest {
    param([System.Net.Http.HttpClient]$Client, [string]$Url, [int]$TimeoutSec)
    $rec = [pscustomobject]@{
        TtfbMs = $null; TotalMs = $null; ElapsedMs = $null; Bytes = 0
        StatusCode = $null; IsTimeout = $false; IsError = $false; Error = $null
        CacheControl = $null; ETag = $null; ContentEncoding = $null; ContentType = $null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = $Client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $ttfb = $sw.Elapsed.TotalMilliseconds
        $body = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $sw.Stop()
        $rec.TtfbMs = [math]::Round($ttfb, 3)
        $rec.TotalMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
        $rec.ElapsedMs = $rec.TotalMs
        $rec.Bytes = $body.Length
        $rec.StatusCode = [int]$resp.StatusCode
        $cc = $resp.Headers.CacheControl
        if ($cc) { $rec.CacheControl = $cc.ToString() }
        if ($resp.Headers.ETag) { $rec.ETag = $resp.Headers.ETag.ToString() }
        $ce = $resp.Content.Headers.ContentEncoding
        if ($ce -and $ce.Count -gt 0) { $rec.ContentEncoding = $ce.ToString() }
        $ct = $resp.Content.Headers.ContentType
        if ($ct) { $rec.ContentType = $ct.ToString() }
        if (-not ($rec.StatusCode -ge 200 -and $rec.StatusCode -lt 300)) { $rec.IsError = $true }
    } catch [System.Threading.Tasks.TaskCanceledException] {
        $sw.Stop(); $rec.IsTimeout = $true; $rec.IsError = $true; $rec.Error = 'timeout'
    } catch {
        $sw.Stop(); $rec.IsError = $true; $rec.Error = $_.Exception.GetType().Name
    }
    return $rec
}

function Get-AssetManifest {
    param([string]$BaseUrl, [System.Net.Http.HttpClient]$Client, [int]$TimeoutSec)
    $index = Get-ProbeRequest -Client $Client -Url "$BaseUrl/" -TimeoutSec $TimeoutSec
    $assets = @()
    $html = ''
    try { $html = $Client.GetStringAsync("$BaseUrl/").GetAwaiter().GetResult() } catch { }
    $matches = [regex]::Matches($html, '/assets/[^"'' )]+\.(?:js|css)')
    $assetPaths = @($matches | ForEach-Object { $_.Value } | Sort-Object -Unique)
    foreach ($a in $assetPaths) {
        $r = Get-ProbeRequest -Client $Client -Url "$BaseUrl$a" -TimeoutSec $TimeoutSec
        $assets += [pscustomobject]@{
            Path = $a; Bytes = $r.Bytes; TtfbMs = $r.TtfbMs; TotalMs = $r.TotalMs
            StatusCode = $r.StatusCode; CacheControl = $r.CacheControl
            ContentEncoding = $r.ContentEncoding; ETag = $r.ETag; ContentType = $r.ContentType
        }
    }
    return [pscustomobject]@{ Index = $index; AssetPaths = $assetPaths; Assets = $assets; FirstScreenRequests = 1 + $assetPaths.Count }
}

function Find-PaginationFields {
    param($BodyObj, [int]$Depth = 0)
    $found = [System.Collections.Generic.HashSet[string]]::new()
    if ($null -eq $BodyObj -or $Depth -gt 3) { return $found }
    if ($BodyObj -is [PSCustomObject]) {
        foreach ($p in $BodyObj.PSObject.Properties) {
            if ($script:PaginationKeys -contains $p.Name) { [void]$found.Add($p.Name) }
            $sub = Find-PaginationFields -BodyObj $p.Value -Depth ($Depth + 1)
            foreach ($x in $sub) { [void]$found.Add($x) }
        }
    } elseif ($BodyObj -is [System.Collections.IList]) {
        foreach ($item in $BodyObj) {
            $sub = Find-PaginationFields -BodyObj $item -Depth ($Depth + 1)
            foreach ($x in $sub) { [void]$found.Add($x) }
        }
    }
    return $found
}

function Test-LongTail {
    param([string]$BaseUrl, [System.Net.Http.HttpClient]$Client, [int]$Samples, [int]$TimeoutSec)
    $records = @()
    for ($i = 0; $i -lt $Samples; $i++) {
        $records += Get-ProbeRequest -Client $Client -Url "$BaseUrl/" -TimeoutSec $TimeoutSec
    }
    $ok = @($records | Where-Object { -not $_.IsError })
    $lat = @($ok | ForEach-Object { $_.TotalMs })
    $n = $records.Count
    $slow500 = @($lat | Where-Object { $_ -gt 500 }).Count
    $slow1s  = @($lat | Where-Object { $_ -gt 1000 }).Count
    $slow2s  = @($lat | Where-Object { $_ -gt 2000 }).Count
    $top10 = @($lat | Sort-Object -Descending | Select-Object -First 10)
    [pscustomobject]@{
        Samples        = $n
        OkCount        = $ok.Count
        ErrorCount     = @($records | Where-Object { $_.IsError }).Count
        TimeoutCount   = @($records | Where-Object { $_.IsTimeout }).Count
        P50Ms          = if ($lat.Count) { Get-Percentile $lat 50 } else { $null }
        P95Ms          = if ($lat.Count) { Get-Percentile $lat 95 } else { $null }
        P99Ms          = if ($lat.Count) { Get-Percentile $lat 99 } else { $null }
        MaxMs          = if ($lat.Count) { ($lat | Measure-Object -Maximum).Maximum } else { $null }
        MeanMs         = if ($lat.Count) { [math]::Round(($lat | Measure-Object -Average).Average, 3) } else { $null }
        StddevMs       = $null
        Over500msCount = $slow500
        Over500msRatio = if ($n -gt 0) { [math]::Round($slow500 / $n, 4) } else { 0 }
        Over1sCount    = $slow1s
        Over1sRatio    = if ($n -gt 0) { [math]::Round($slow1s / $n, 4) } else { 0 }
        Over2sCount    = $slow2s
        Over2sRatio    = if ($n -gt 0) { [math]::Round($slow2s / $n, 4) } else { 0 }
        Top10SlowestMs = $top10
    }
}

# ---- 两侧端点清单（57890 来自代码核对；57913 来自其 JS 包正则提取 + 只读探活） ----
$listEndpointsA = @(
    '/api/accounts', '/api/sessions', '/api/accounts/list?scope=wb-cn', '/api/accounts/trash?scope=wb-cn',
    '/api/account/token-today', '/api/account/token-trend', '/api/account/usage-dim', '/api/backup/auto/list'
)
$listEndpointsB = @(
    '/api/health', '/api/accounts', '/api/accounts/credit-expiry', '/api/accounts/daily-status',
    '/api/platforms', '/api/quota', '/api/proxy/status', '/api/workbuddy/status',
    '/api/workbuddy/checkin/status', '/api/workbuddy/backups', '/api/keys', '/api/settings',
    '/api/workbuddy/permissions', '/api/workbuddy/detect'
)

function Measure-ListEndpoints {
    param([string]$BaseUrl, [string]$Side, [string[]]$Paths, [System.Net.Http.HttpClient]$Client, [int]$Samples, [int]$TimeoutSec)
    $out = @()
    foreach ($path in $Paths) {
        $url = "$BaseUrl$path"
        for ($w = 0; $w -lt 2; $w++) { [void](Get-ProbeRequest -Client $Client -Url $url -TimeoutSec $TimeoutSec) }
        $records = @()
        for ($i = 0; $i -lt $Samples; $i++) { $records += Get-ProbeRequest -Client $Client -Url $url -TimeoutSec $TimeoutSec }
        $stats = Get-Stats -Records $records
        $pagination = @()
        try {
            $bodyText = $Client.GetStringAsync($url).GetAwaiter().GetResult()
            $bodyObj = $bodyText | ConvertFrom-Json -ErrorAction Stop
            $pagination = @(Find-PaginationFields -BodyObj $bodyObj)
        } catch { }
        $out += [pscustomobject]@{
            Side = $Side; BaseUrl = $BaseUrl; Path = $path
            Samples = $stats.SampleCount; OkCount = $stats.OkCount
            P50Ms = $stats.P50Ms; P95Ms = $stats.P95Ms; P99Ms = $stats.P99Ms
            MaxMs = $stats.MaxMs; MeanMs = $stats.MeanMs; StddevMs = $stats.StddevMs
            BytesMedian = $stats.BytesMedian; ErrorRate = $stats.ErrorRate
            StatusDist = $stats.StatusDist
            PaginationFields = $pagination
            HasPagination = ($pagination.Count -gt 0)
        }
    }
    return $out
}

# ---- 执行 ----
$clientA = New-BenchHttpClient -TimeoutSec $TimeoutSec
$clientB = New-BenchHttpClient -TimeoutSec $TimeoutSec

$manifestA = Get-AssetManifest -BaseUrl $BaseA -Client $clientA -TimeoutSec $TimeoutSec
$manifestB = Get-AssetManifest -BaseUrl $BaseB -Client $clientB -TimeoutSec $TimeoutSec

$tailA = Test-LongTail -BaseUrl $BaseA -Client $clientA -Samples $LongTailSamples -TimeoutSec $TimeoutSec
$tailB = Test-LongTail -BaseUrl $BaseB -Client $clientB -Samples $LongTailSamples -TimeoutSec $TimeoutSec

$listA = Measure-ListEndpoints -BaseUrl $BaseA -Side '57890' -Paths $listEndpointsA -Client $clientA -Samples $ListSamples -TimeoutSec $TimeoutSec
$listB = Measure-ListEndpoints -BaseUrl $BaseB -Side '57913' -Paths $listEndpointsB -Client $clientB -Samples $ListSamples -TimeoutSec $TimeoutSec

$snapshot = Get-MachineSnapshot

$report = [pscustomobject]@{
    SchemaVersion = 1
    GeneratedAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz')
    Stage         = $Stage
    Method        = [pscustomobject]@{
        Client          = 'System.Net.Http.HttpClient (SocketsHttpHandler, 连接复用)'
        TimeoutSec      = $TimeoutSec
        LongTailSamples = $LongTailSamples
        ListSamples     = $ListSamples
        PercentileMethod = 'nearest-rank'
        Note            = '两侧同参同法；超时样本单独记录，不取单次失败判定；长尾率 + 分位数为准，平均值仅参考。'
    }
    Machine       = $snapshot
    SideA         = [pscustomobject]@{ Label = $LabelA; BaseUrl = $BaseA; Manifest = $manifestA; LongTail = $tailA }
    SideB         = [pscustomobject]@{ Label = $LabelB; BaseUrl = $BaseB; Manifest = $manifestB; LongTail = $tailB }
    ListEndpoints = ($listA + $listB)
}

$tag = Get-TimestampTag
$jsonPath = Join-Path $OutDir "compare-$tag.json"
$report | ConvertTo-Json -Depth 10 | Out-File -FilePath $jsonPath -Encoding utf8

# 人读摘要
$md = @()
$md += "# 57890 vs 57913 对照测量摘要 — $tag"
$md += ""
$md += "- 机器：$($snapshot.MachineName) / $($snapshot.OS)；CPU $($snapshot.CpuLoadPct)%；可用内存 $($snapshot.MemAvailableMB) MB"
$md += ""
$md += "## 一、首屏资源清单对照"
$md += ""
$md += "| 侧 | 首屏请求数 | 索引 HTML 字节 | 资源 | 字节 | TTFB(ms) | 总耗时(ms) | Cache-Control | Content-Encoding | ETag |"
$md += "|---|---:|---:|---|---:|---:|---:|---|---|---|"
foreach ($side in @(@{ L=$LabelA; M=$manifestA }, @{ L=$LabelB; M=$manifestB })) {
    $m = $side.M
    foreach ($a in $m.Assets) {
        $md += "| $($side.L) | $($m.FirstScreenRequests) | $($m.Index.Bytes) | ``$($a.Path)`` | $($a.Bytes) | $($a.TtfbMs) | $($a.TotalMs) | $($a.CacheControl) | $(if ($a.ContentEncoding) { $a.ContentEncoding } else { '无' }) | $(if ($a.ETag) { $a.ETag } else { '无' }) |"
    }
    if ($m.Assets.Count -eq 0) { $md += "| $($side.L) | $($m.FirstScreenRequests) | $($m.Index.Bytes) | （无额外资源） | - | - | - | - | - | - |" }
}
$md += ""
$md += "## 二、秒级长尾（GET /，$LongTailSamples 次串行）"
$md += ""
$md += "| 侧 | 样本 | P50(ms) | P95(ms) | P99(ms) | 最大(ms) | 均值(ms) | >500ms | >1s | >2s | 超时 |"
$md += "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
foreach ($t in @(@{ L=$LabelA; T=$tailA }, @{ L=$LabelB; T=$tailB })) {
    $x = $t.T
    $md += "| $($t.L) | $($x.Samples) | $($x.P50Ms) | $($x.P95Ms) | $($x.P99Ms) | $($x.MaxMs) | $($x.MeanMs) | $($x.Over500msCount) ($($x.Over500msRatio)) | $($x.Over1sCount) ($($x.Over1sRatio)) | $($x.Over2sCount) ($($x.Over2sRatio)) | $($x.TimeoutCount) |"
}
$md += ""
$md += "### 57890 最慢前 10 样本(ms)：$($tailA.Top10SlowestMs -join ', ')"
$md += ""
$md += "### 57913 最慢前 10 样本(ms)：$($tailB.Top10SlowestMs -join ', ')"
$md += ""
$md += "## 三、列表 / 用量接口对照"
$md += ""
$md += "| 侧 | 路径 | 样本 | P50(ms) | P95(ms) | P99(ms) | 字节(中位) | 错误率 | 分页字段 |"
$md += "|---|---|---:|---:|---:|---:|---:|---:|---|"
foreach ($e in $report.ListEndpoints) {
    $pg = if ($e.HasPagination) { ($e.PaginationFields -join ',') } else { '无（全量拉取）' }
    $md += "| $($e.Side) | ``$($e.Path)`` | $($e.Samples) | $($e.P50Ms) | $($e.P95Ms) | $($e.P99Ms) | $($e.BytesMedian) | $($e.ErrorRate) | $pg |"
}
$mdPath = Join-Path $OutDir "compare-$tag-summary.md"
$md | Out-File -FilePath $mdPath -Encoding utf8

Write-Host "JSON : $jsonPath"
Write-Host "摘要 : $mdPath"
