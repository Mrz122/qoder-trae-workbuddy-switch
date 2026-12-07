<#
.SYNOPSIS
  buddy-switch 管理面并发梯度压测（只读 GET；本轮实跑并发 ≤4）。

.DESCRIPTION
  - 并发梯度 1 / 2 / 4 / 8 / 16。本轮另一路诊断正在同时采样，避免互相污染：
    * EnabledLevels（本轮实跑）默认 1,2,4；
    * 8 / 16 仍在 AllLevels 中定义，标记 skipped=true，待空载窗口单独执行。
  - 实现方式：按梯度分批发射 HttpClient.GetAsync 异步任务（.NET 任务，不在
    线程池线程上执行 PowerShell 脚本块，规避 Runspace 限制）；批次内并发即梯度值。
  - 每个梯度按目标端点轮询发 RequestsPerLevel 次；输出吞吐（req/s）、
    P50/P95/P99、错误率与状态码分布。
  - 目标端点全部为本地只读 GET；/api/status（进程枚举重端点）不进并发集，
    其并发行为留待空载窗口评估（见方案文档风险章节）。
  - 不调用任何 POST / 写接口 / 上游大模型。

.PARAMETER EnabledLevels
  本轮实际执行的并发梯度（默认 1,2,4）。

.PARAMETER RequestsPerLevel
  每梯度请求总数（默认 24，低负载口径）。

.PARAMETER TimeoutSec
  单次请求超时（默认 15 秒）。

.EXAMPLE
  pwsh ./bench-concurrency.ps1 -Stage baseline
#>
[CmdletBinding()]
param(
    [string]$BaseUrl = 'http://127.0.0.1:57890',
    [int[]]$EnabledLevels = @(1, 2, 4),
    [int[]]$AllLevels = @(1, 2, 4, 8, 16),
    [int]$RequestsPerLevel = 24,
    [int]$TimeoutSec = 15,
    [string]$OutDir = (Split-Path -Parent $PSScriptRoot | Join-Path -ChildPath 'results'),
    [string]$Stage = 'baseline',
    [string]$OtherClientsOpen = 'unknown'
)

. (Join-Path $PSScriptRoot 'bench-common.ps1')

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

$tag = Get-TimestampTag
$client = New-BenchHttpClient -TimeoutSec $TimeoutSec

# 并发目标：本地只读、无上游调用、非重进程枚举端点。
$targetPaths = @(
    '/api/sessions',
    '/api/accounts',
    '/api/accounts/list?scope=wb-cn',
    '/api/accounts/trash?scope=wb-cn',
    '/api/account/token-today',
    '/api/account/token-trend',
    '/api/account/usage-dim',
    '/api/backup/auto/list',
    '/api/logs/runtime'
)
$targets = $targetPaths | ForEach-Object {
    $parts = $_ -split '\?', 2
    [pscustomobject]@{ Url = Resolve-FullUrl -BaseUrl $BaseUrl -Endpoint $parts[0] -Query ($parts.Count -gt 1 ? $parts[1] : $null) }
}

$levelReports = @()

foreach ($level in $AllLevels) {
    $enabled = $EnabledLevels -contains $level

    if (-not $enabled) {
        $levelReports += [pscustomobject]@{
            Level        = $level
            Enabled      = $false
            Skipped      = $true
            Reason       = '待空载窗口单独执行：本轮另一路诊断同时采样，>4 并发会互相污染数据'
        }
        continue
    }

    $all = [System.Collections.ArrayList]::new()
    $wall = [System.Diagnostics.Stopwatch]::StartNew()
    $idx = 0
    while ($idx -lt $RequestsPerLevel) {
        $batchN = [math]::Min($level, $RequestsPerLevel - $idx)
        $batchUrls = @()
        for ($b = 0; $b -lt $batchN; $b++) { $batchUrls += $targets[$idx % $targets.Count].Url; $idx++ }

        # 发射异步任务（.NET Task，回调不在 PS 线程运行）
        $tasks = @()
        $starts = @()
        foreach ($u in $batchUrls) {
            $starts += [System.Diagnostics.Stopwatch]::GetTimestamp()
            $tasks += $client.GetAsync($u, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead)
        }
        try {
            [void][System.Threading.Tasks.Task]::WhenAll($tasks).GetAwaiter().GetResult()
        } catch {
            # 单个任务异常会在下面逐条判定；WhenAll 聚合异常不中断批次。
        }

        for ($j = 0; $j -lt $batchN; $j++) {
            $rec = [pscustomobject]@{
                ElapsedMs = $null; StatusCode = $null; Bytes = 0
                IsTimeout = $false; IsError = $false; Error = $null
            }
            $t = $tasks[$j]
            if ($t.IsFaulted) {
                $rec.IsError = $true
                $rec.Error = if ($t.Exception.InnerException -is [System.Threading.Tasks.TaskCanceledException]) { 'timeout' } else { $t.Exception.InnerException.GetType().Name }
                $rec.IsTimeout = $rec.Error -eq 'timeout'
            } else {
                try {
                    $resp = $t.Result
                    $body = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                    $rec.StatusCode = [int]$resp.StatusCode
                    $rec.Bytes = $body.Length
                    if (-not ($rec.StatusCode -ge 200 -and $rec.StatusCode -lt 300)) { $rec.IsError = $true }
                } catch {
                    $rec.IsError = $true
                    $rec.Error = $_.Exception.GetType().Name
                }
            }
            $elapsed = ([System.Diagnostics.Stopwatch]::GetTimestamp() - $starts[$j]) / [System.Diagnostics.Stopwatch]::Frequency * 1000.0
            $rec.ElapsedMs = [math]::Round($elapsed, 3)
            [void]$all.Add($rec)
        }
    }
    $wall.Stop()

    $stats = Get-Stats -Records @($all)
    $wallSec = $wall.Elapsed.TotalSeconds
    $levelReports += [pscustomobject]@{
        Level         = $level
        Enabled       = $true
        Skipped       = $false
        TotalRequests = $stats.SampleCount
        WallClockMs   = [math]::Round($wall.Elapsed.TotalMilliseconds, 2)
        ThroughputRps = if ($wallSec -gt 0) { [math]::Round($stats.SampleCount / $wallSec, 2) } else { $null }
        P50Ms         = $stats.P50Ms
        P95Ms         = $stats.P95Ms
        P99Ms         = $stats.P99Ms
        MaxMs         = $stats.MaxMs
        MeanMs        = $stats.MeanMs
        StddevMs      = $stats.StddevMs
        ErrorRate     = $stats.ErrorRate
        ErrorCount    = $stats.ErrorCount
        TimeoutCount  = $stats.TimeoutCount
        StatusDist    = $stats.StatusDist
    }
}

$snapshot = Get-MachineSnapshot

$report = [pscustomobject]@{
    SchemaVersion = 1
    GeneratedAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz')
    Stage         = $Stage
    BaseUrl       = $BaseUrl
    Method        = [pscustomobject]@{
        Client           = 'System.Net.Http.HttpClient (SocketsHttpHandler, 连接复用)'
        RequestsPerLevel = $RequestsPerLevel
        TimeoutSec       = $TimeoutSec
        Targets          = $targetPaths
        Excluded         = @('/api/status（进程枚举重端点，并发行为留待空载窗口）', '所有 POST / 写接口 / 上游大模型')
        OtherClientsOpen = $OtherClientsOpen
    }
    Machine       = $snapshot
    Levels        = $levelReports
}

$jsonPath = Join-Path $OutDir "concurrency-$tag.json"
$report | ConvertTo-Json -Depth 9 | Out-File -FilePath $jsonPath -Encoding utf8

$md = @()
$md += "# 并发梯度基线摘要 — $tag"
$md += ""
$md += "- 阶段：$Stage；BaseUrl：$BaseUrl；每梯度请求数：$RequestsPerLevel"
$md += "- 机器：$($snapshot.MachineName) / $($snapshot.OS)；CPU 负载：$($snapshot.CpuLoadPct)%；可用内存：$($snapshot.MemAvailableMB) MB"
$md += ""
$md += "| 并发 | 状态 | 请求数 | 耗时(ms) | 吞吐(req/s) | P50(ms) | P95(ms) | P99(ms) | 最大(ms) | 错误率 | 状态码 |"
$md += "|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---|"
foreach ($l in $levelReports) {
    if ($l.Skipped) {
        $md += "| $($l.Level) | 跳过 | - | - | - | - | - | - | - | - | $($l.Reason) |"
        continue
    }
    $dist = ($l.StatusDist.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
    $md += "| $($l.Level) | 实跑 | $($l.TotalRequests) | $($l.WallClockMs) | $($l.ThroughputRps) | $($l.P50Ms) | $($l.P95Ms) | $($l.P99Ms) | $($l.MaxMs) | $($l.ErrorRate) | $dist |"
}
$mdPath = Join-Path $OutDir "concurrency-$tag-summary.md"
$md | Out-File -FilePath $mdPath -Encoding utf8

Write-Host "JSON : $jsonPath"
Write-Host "摘要 : $mdPath"
$levelReports | Format-Table Level, Enabled, TotalRequests, ThroughputRps, P50Ms, P95Ms, P99Ms, ErrorRate -AutoSize
