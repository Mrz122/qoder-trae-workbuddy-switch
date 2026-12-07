<#
.SYNOPSIS
  buddy-switch 管理面（http://127.0.0.1:57890）只读 GET 端点串行采样基线。

.DESCRIPTION
  - 复用连接的 System.Net.Http.HttpClient（避免 Invoke-WebRequest 每次 2~5ms 固定开销）。
  - 每个端点先做 Warmup 次预热（不计入统计），再串行采 Samples 次；输出
    min/P50/P95/P99/max/均值/标准差/字节/错误码分布。
  - 输出统一 JSON schema，便于改动前后对比；同时生成一份人读摘要 Markdown。
  - 只读、低负载：不调用任何 POST / 写接口 / 上游大模型。

.PARAMETER Samples
  每端点统计样本数（默认 15；/api/status 单次要数秒，自动封顶 8 次以控负载）。

.PARAMETER Warmup
  每端点预热次数，不计入统计（默认 2，覆盖连接冷首击）。

.PARAMETER TimeoutSec
  单次请求超时（默认 15 秒）。

.PARAMETER Stage
  阶段标记，写入结果（baseline / after-change / regression）。

.PARAMETER ReferenceIWR
  额外用 Invoke-WebRequest 在轻量端点上采 5 次作为客户端开销参照（默认关）。

.PARAMETER OtherClientsOpen
  测量时是否有浏览器/客户端页面开着（前端轮询会污染测量），记入结果备注。

.EXAMPLE
  pwsh ./bench-endpoints.ps1 -Stage baseline
#>
[CmdletBinding()]
param(
    [string]$BaseUrl = 'http://127.0.0.1:57890',
    [int]$Samples = 15,
    [int]$Warmup = 2,
    [int]$TimeoutSec = 15,
    [string]$OutDir = (Split-Path -Parent $PSScriptRoot | Join-Path -ChildPath 'results'),
    [string]$Stage = 'baseline',
    [switch]$ReferenceIWR,
    [string]$OtherClientsOpen = 'unknown'
)

. (Join-Path $PSScriptRoot 'bench-common.ps1')

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

$tag = Get-TimestampTag
$client = New-BenchHttpClient -TimeoutSec $TimeoutSec
$assets = Get-HashedAssets -BaseUrl $BaseUrl -Client $client

# 定时器分辨率参照：1000 次空 Stopwatch 读数的中位数（ns -> ms）。
$timerTicks = @()
for ($i = 0; $i -lt 1000; $i++) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $sw.Stop()
    $timerTicks += $sw.Elapsed.TotalMilliseconds
}
$timerResolutionMs = Get-Percentile $timerTicks 50

$manifest = Get-BenchManifest
$results = @()

foreach ($entry in $manifest) {
    $endpoint = $entry.Endpoint
    # 运行时替换哈希资源占位符
    if ($endpoint -eq '/assets/INDEX-JS') { $endpoint = $assets.IndexJs }
    if ($endpoint -eq '/assets/INDEX-CSS') { $endpoint = $assets.IndexCss }
    if (-not $endpoint) {
        $results += [pscustomobject]@{
            Endpoint = $entry.Endpoint; Skipped = $true; Reason = '未能从首页解析到哈希资源'
        }
        continue
    }

    $url = Resolve-FullUrl -BaseUrl $BaseUrl -Endpoint $endpoint -Query $entry.Query

    # 重端点（进程枚举）控样本量，避免本轮低负载窗口被拉长。
    $n = $Samples
    $note = $null
    if ($entry.Endpoint -eq '/api/status') {
        $n = [math]::Min($Samples, 8)
        $note = '重端点（进程枚举）；样本数已封顶，并发行为留待空载窗口评估'
    }

    # 预热（剔除首击 / 连接冷态）
    for ($w = 0; $w -lt $Warmup; $w++) {
        [void](Invoke-BenchRequest -Client $client -Url $url -TimeoutSec $TimeoutSec)
    }

    $records = @()
    for ($i = 0; $i -lt $n; $i++) {
        $records += Invoke-BenchRequest -Client $client -Url $url -TimeoutSec $TimeoutSec
    }

    $stats = Get-Stats -Records $records

    # 抓首个成功响应的关键响应头（缓存 / 类型 / 编码）
    $firstOk = $records | Where-Object { -not $_.IsError } | Select-Object -First 1
    $headers = [pscustomobject]@{ CacheControl = $null; ContentType = $null; ContentEncoding = $null }
    if ($firstOk) {
        try {
            $probe = $client.GetAsync($url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $headers.CacheControl = $probe.Headers.CacheControl.ToString()
            $ct = $probe.Content.Headers.ContentType
            if ($ct) { $headers.ContentType = $ct.ToString() }
            $ce = $probe.Content.Headers.ContentEncoding.ToString()
            if ($ce) { $headers.ContentEncoding = $ce }
            [void]$probe.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        } catch { }
    }

    $results += [pscustomobject]@{
        Skipped        = $false
        Endpoint       = $endpoint
        Category       = $entry.Category
        Role           = $entry.Role
        Weight         = $entry.Weight
        Query          = $entry.Query
        Samples        = $stats.SampleCount
        OkCount        = $stats.OkCount
        ErrorCount     = $stats.ErrorCount
        TimeoutCount   = $stats.TimeoutCount
        ErrorRate      = $stats.ErrorRate
        MinMs          = $stats.MinMs
        P50Ms          = $stats.P50Ms
        P95Ms          = $stats.P95Ms
        P99Ms          = $stats.P99Ms
        MaxMs          = $stats.MaxMs
        MeanMs         = $stats.MeanMs
        StddevMs       = $stats.StddevMs
        BytesMedian    = $stats.BytesMedian
        BytesMin       = $stats.BytesMin
        BytesMax       = $stats.BytesMax
        StatusDist     = $stats.StatusDist
        Headers        = $headers
        Note           = $note
    }
}

# 契约探针：只记录状态码与错误形状，不参与耗时统计。
$probes = @()
foreach ($probe in Get-ContractProbes) {
    $url = Resolve-FullUrl -BaseUrl $BaseUrl -Endpoint $probe.Endpoint -Query $probe.Query
    $rec = Invoke-BenchRequest -Client $client -Url $url -TimeoutSec $TimeoutSec
    $bodySnippet = $null
    if ($rec.IsError -and $rec.StatusCode) {
        try {
            $b = $client.GetStringAsync($url).GetAwaiter().GetResult()
            $bodySnippet = $b.Substring(0, [math]::Min(200, $b.Length))
        } catch { }
    }
    $probes += [pscustomobject]@{
        Endpoint     = $probe.Endpoint
        Query        = $probe.Query
        ExpectStatus = $probe.Expect
        ActualStatus  = $rec.StatusCode
        IsMatch      = ($rec.StatusCode -eq $probe.Expect)
        Reason       = $probe.Reason
        BodySnippet  = $bodySnippet
    }
}

# 客户端开销参照：IWR 在轻量端点上采 5 次（仅作差值参照，不进基线统计）。
$overhead = [pscustomobject]@{
    TimerResolutionMs = $timerResolutionMs
    IwrReferenceMedianMs = $null
    HttpClientReferenceMedianMs = $null
    Note = 'HttpClient 复用连接后的本机开销通常 <1ms；Invoke-WebRequest 每次固定 2~5ms 进程/序列化开销，对 2~5ms 轻接口为数量级误差，基线一律以 HttpClient 数据为准。'
}
if ($ReferenceIWR) {
    $refUrl = Resolve-FullUrl -BaseUrl $BaseUrl -Endpoint '/api/backup/auto/list'
    $iwrLat = @()
    for ($i = 0; $i -lt 5; $i++) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try { [void](Invoke-WebRequest -Uri $refUrl -UseBasicParsing -TimeoutSec $TimeoutSec) } catch { }
        $sw.Stop()
        $iwrLat += $sw.Elapsed.TotalMilliseconds
    }
    $overhead.IwrReferenceMedianMs = Get-Percentile $iwrLat 50

    $hcLat = @()
    for ($i = 0; $i -lt 5; $i++) {
        $r = Invoke-BenchRequest -Client $client -Url $refUrl -TimeoutSec $TimeoutSec
        if (-not $r.IsError) { $hcLat += $r.ElapsedMs }
    }
    if ($hcLat.Count) { $overhead.HttpClientReferenceMedianMs = Get-Percentile $hcLat 50 }
}

$snapshot = Get-MachineSnapshot

$report = [pscustomobject]@{
    SchemaVersion = 1
    GeneratedAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz')
    Stage         = $Stage
    BaseUrl       = $BaseUrl
    Concurrency   = 1
    Method        = [pscustomobject]@{
        Client            = 'System.Net.Http.HttpClient (SocketsHttpHandler, 连接复用)'
        Warmup            = $Warmup
        Samples           = $Samples
        TimeoutSec        = $TimeoutSec
        ExcludeFirstHit   = $true
        PercentileMethod  = 'nearest-rank'
        OtherClientsOpen  = $OtherClientsOpen
    }
    Machine       = $snapshot
    Overhead      = $overhead
    Endpoints     = $results
    ContractProbes = $probes
}

$jsonPath = Join-Path $OutDir "baseline-$tag.json"
$report | ConvertTo-Json -Depth 9 | Out-File -FilePath $jsonPath -Encoding utf8

# 人读摘要 Markdown
$md = @()
$md += "# 串行采样基线摘要 — $tag"
$md += ""
$md += "- 阶段：$Stage；BaseUrl：$BaseUrl；并发：1（串行）"
$md += "- 机器：$($snapshot.MachineName) / $($snapshot.OS)；CPU 负载：$($snapshot.CpuLoadPct)%；可用内存：$($snapshot.MemAvailableMB) MB"
$md += "- 服务进程：PID $($snapshot.ServicePid)，启动于 $($snapshot.ServiceStart)；活动连接：$($snapshot.ActiveConns)"
$md += "- 测量时其他页面/客户端是否打开：$OtherClientsOpen"
$md += ""
$md += "| 端点 | 类别 | 样本 | P50(ms) | P95(ms) | P99(ms) | 最大(ms) | 均值(ms) | 标准差 | 字节(中位) | 错误率 | 状态码 |"
$md += "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|"
foreach ($r in $results) {
    if ($r.Skipped) { continue }
    $dist = ($r.StatusDist.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
    $md += "| ``$($r.Endpoint)`` | $($r.Role) | $($r.Samples) | $($r.P50Ms) | $($r.P95Ms) | $($r.P99Ms) | $($r.MaxMs) | $($r.MeanMs) | $($r.StddevMs) | $($r.BytesMedian) | $($r.ErrorRate) | $dist |"
}
$md += ""
$md += "## 契约探针（不计时）"
$md += ""
$md += "| 端点 | Query | 期望 | 实际 | 匹配 | 说明 |"
$md += "|---|---|---:|---:|---|---|"
foreach ($p in $probes) {
    $md += "| ``$($p.Endpoint)`` | $($p.Query) | $($p.ExpectStatus) | $($p.ActualStatus) | $($p.IsMatch) | $($p.Reason) |"
}
$mdPath = Join-Path $OutDir "baseline-$tag-summary.md"
$md | Out-File -FilePath $mdPath -Encoding utf8

Write-Host "JSON : $jsonPath"
Write-Host "摘要 : $mdPath"
$report.Endpoints | Format-Table Endpoint, Samples, P50Ms, P95Ms, P99Ms, MaxMs, ErrorRate -AutoSize
