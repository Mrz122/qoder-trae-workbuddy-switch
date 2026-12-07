<#
.SYNOPSIS
  实验 E · 隔离性双向压制：重探测持续并发压制期间，观察轻请求 `/` 是否被拖慢。

.DESCRIPTION
  两侧同法：并发 HeavyConcurrency 持续打重端点（57890 `/api/status?region=cn`、
  57913 `/api/workbuddy/status`），主线程每 LightIntervalMs 打一次 `/` 并记录耗时；
  实验前/中/后采集目标进程线程数、CPU 秒数、内存，以及整机 CPU 负载。
  只读 GET；不重启、不压 POST、不调上游模型。

.PARAMETER DurationSec
  压制持续秒数（默认 25）。

.PARAMETER HeavyConcurrency
  重端点并发在飞任务数（默认 4）。

.PARAMETER LightIntervalMs
  轻请求 `/` 采样间隔（默认 300ms）。

.EXAMPLE
  pwsh ./bench-isolation.ps1
#>
[CmdletBinding()]
param(
    [int]$DurationSec = 25,
    [int]$HeavyConcurrency = 4,
    [int]$LightIntervalMs = 300,
    [int]$TimeoutSec = 15,
    [string]$OutDir = (Split-Path -Parent $PSScriptRoot | Join-Path -ChildPath 'results')
)

. (Join-Path $PSScriptRoot 'bench-common.ps1')

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

$sides = @(
    [ordered]@{ Key = '57890'; Base = 'http://127.0.0.1:57890'; Heavy = '/api/status?region=cn'; Pid = 21784 }
    [ordered]@{ Key = '57913'; Base = 'http://127.0.0.1:57890'.Replace('57890','57913'); Heavy = '/api/workbuddy/status'; Pid = 18380 }
)

function Get-ProcSnap {
    param([int]$TargetPid)
    $p = Get-Process -Id $TargetPid -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    [pscustomobject]@{
        Threads   = $p.Threads.Count
        CpuSec    = [math]::Round($p.CPU, 2)
        WorkingMB = [math]::Round($p.WorkingSet64 / 1MB, 1)
    }
}

function Get-CpuNow {
    try { return [math]::Round((Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples.CookedValue, 2) }
    catch { return $null }
}

function Invoke-One {
    param([System.Net.Http.HttpClient]$Client, [string]$Url)
    $rec = [pscustomobject]@{ ElapsedMs = $null; StatusCode = $null; Bytes = 0; IsTimeout = $false; IsError = $false; Error = $null }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = $Client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $sw.Stop()
        $rec.ElapsedMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
        $rec.StatusCode = [int]$resp.StatusCode
        $rec.Bytes = $body.Length
        if (-not ($rec.StatusCode -ge 200 -and $rec.StatusCode -lt 300)) { $rec.IsError = $true }
    } catch [System.Threading.Tasks.TaskCanceledException] {
        $sw.Stop(); $rec.IsTimeout = $true; $rec.IsError = $true; $rec.Error = 'timeout'
    } catch {
        $sw.Stop(); $rec.IsError = $true; $rec.Error = $_.Exception.GetType().Name
    }
    return $rec
}

function Summarize {
    param([object[]]$Records)
    $ok = @($Records | Where-Object { -not $_.IsError })
    $lat = @($ok | ForEach-Object { $_.ElapsedMs })
    $statusDist = @{}
    foreach ($r in $Records) {
        $k = if ($null -eq $r.StatusCode) { 'EXC' } else { "$($r.StatusCode)" }
        if ($statusDist.ContainsKey($k)) { $statusDist[$k]++ } else { $statusDist[$k] = 1 }
    }
    [pscustomobject]@{
        Samples    = @($Records).Count
        OkCount    = $ok.Count
        ErrorCount = @($Records | Where-Object { $_.IsError }).Count
        ErrorRate  = if (@($Records).Count -gt 0) { [math]::Round(@($Records | Where-Object { $_.IsError }).Count / @($Records).Count, 4) } else { 0 }
        P50Ms      = if ($lat.Count) { Get-Percentile $lat 50 } else { $null }
        P95Ms      = if ($lat.Count) { Get-Percentile $lat 95 } else { $null }
        P99Ms      = if ($lat.Count) { Get-Percentile $lat 99 } else { $null }
        MaxMs      = if ($lat.Count) { ($lat | Measure-Object -Maximum).Maximum } else { $null }
        MeanMs     = if ($lat.Count) { [math]::Round(($lat | Measure-Object -Average).Average, 3) } else { $null }
        StatusDist = $statusDist
    }
}

$results = [ordered]@{}

foreach ($side in $sides) {
    $client = New-BenchHttpClient -TimeoutSec $TimeoutSec
    $heavyUrl = "$($side.Base)$($side.Heavy)"
    $lightUrl = "$($side.Base)/"

    $procStart = Get-ProcSnap -TargetPid $side.Pid
    $cpuStart = Get-CpuNow
    $cpuMid = $null

    # 预热一次轻请求（不计入）
    [void](Invoke-One -Client $client -Url $lightUrl)

    $heavyRecords = [System.Collections.ArrayList]::new()
    $lightRecords = [System.Collections.ArrayList]::new()
    $pending = [System.Collections.Generic.List[System.Threading.Tasks.Task]]::new()
    $pendingStart = [System.Collections.Generic.List[long]]::new()

    # 初始填满在飞重任务
    for ($i = 0; $i -lt $HeavyConcurrency; $i++) {
        $pending.Add($client.GetAsync($heavyUrl, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead))
        $pendingStart.Add([System.Diagnostics.Stopwatch]::GetTimestamp())
    }

    $swTotal = [System.Diagnostics.Stopwatch]::StartNew()
    $lastLight = [System.Diagnostics.Stopwatch]::GetTimestamp()
    $midTaken = $false
    $procMid = $null

    while ($swTotal.Elapsed.TotalSeconds -lt $DurationSec) {
        $now = [System.Diagnostics.Stopwatch]::GetTimestamp()

        # 轻请求节拍
        if (($now - $lastLight) / [System.Diagnostics.Stopwatch]::Frequency * 1000 -ge $LightIntervalMs) {
            $lastLight = $now
            [void]$lightRecords.Add((Invoke-One -Client $client -Url $lightUrl))
        }

        # 回收完成的重任务并补齐（不读 body，避免主程被重响应阻塞）
        for ($k = $pending.Count - 1; $k -ge 0; $k--) {
            if ($pending[$k].IsCompleted) {
                $t = $pending[$k]
                $elapsed = ([System.Diagnostics.Stopwatch]::GetTimestamp() - $pendingStart[$k]) / [System.Diagnostics.Stopwatch]::Frequency * 1000.0
                $rec = [pscustomobject]@{ ElapsedMs = [math]::Round($elapsed, 3); StatusCode = $null; Bytes = 0; IsTimeout = $false; IsError = $false; Error = $null }
                try { $rec.StatusCode = [int]$t.Result.StatusCode } catch { $rec.IsError = $true; $rec.Error = $_.Exception.GetType().Name }
                [void]$heavyRecords.Add($rec)
                $pending.RemoveAt($k)
                $pendingStart.RemoveAt($k)
            }
        }
        while ($pending.Count -lt $HeavyConcurrency) {
            $pending.Add($client.GetAsync($heavyUrl, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead))
            $pendingStart.Add([System.Diagnostics.Stopwatch]::GetTimestamp())
        }

        # 中段快照
        if (-not $midTaken -and $swTotal.Elapsed.TotalSeconds -ge ($DurationSec / 2)) {
            $procMid = Get-ProcSnap -TargetPid $side.Pid
            $cpuMid = Get-CpuNow
            $midTaken = $true
        }

        Start-Sleep -Milliseconds 40
    }

    # 收尾：排空在飞重任务（短超时）
    foreach ($t in $pending) {
        try { [void]$t.Wait(2000) } catch { }
    }

    $procEnd = Get-ProcSnap -TargetPid $side.Pid
    $cpuEnd = Get-CpuNow

    $results[$side.Key] = [ordered]@{
        Key       = $side.Key
        BaseUrl   = $side.Base
        HeavyEndpoint = $side.Heavy
        LightEndpoint = '/'
        Pid       = $side.Pid
        Heavy     = Summarize -Records @($heavyRecords)
        Light     = Summarize -Records @($lightRecords)
        Process   = [pscustomobject]@{
            Start   = $procStart
            Mid     = $procMid
            End     = $procEnd
            CpuSecDelta = if ($procStart -and $procEnd) { [math]::Round($procEnd.CpuSec - $procStart.CpuSec, 2) } else { $null }
        }
        MachineCpuPct = [pscustomobject]@{ Start = $cpuStart; Mid = $cpuMid; End = $cpuEnd }
    }
}

$report = [pscustomobject]@{
    SchemaVersion = 1
    GeneratedAt   = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz')
    Experiment    = 'E · 隔离性双向压制'
    Method        = [pscustomobject]@{
        DurationSec       = $DurationSec
        HeavyConcurrency  = $HeavyConcurrency
        LightIntervalMs   = $LightIntervalMs
        TimeoutSec        = $TimeoutSec
        Note              = '重端点持续并发压制；轻请求 / 每 300ms 一次；进程线程/CPU 与整机负载分段采样。只读 GET。'
    }
    Results       = $results
}

$tag = Get-TimestampTag
$jsonPath = Join-Path $OutDir "isolation-$tag.json"
$report | ConvertTo-Json -Depth 9 | Out-File -FilePath $jsonPath -Encoding utf8
Write-Host "JSON : $jsonPath"

foreach ($k in $results.Keys) {
    $r = $results[$k]
    "[$k] heavy n=$($r.Heavy.Samples) P50=$($r.Heavy.P50Ms) P95=$($r.Heavy.P95Ms) max=$($r.Heavy.MaxMs) err=$($r.Heavy.ErrorRate)"
    "[$k] light  n=$($r.Light.Samples) P50=$($r.Light.P50Ms) P95=$($r.Light.P95Ms) max=$($r.Light.MaxMs) err=$($r.Light.ErrorRate)"
    "[$k] proc start=$($r.Process.Start.Threads)t/$($r.Process.Start.CpuSec)s mid=$($r.Process.Mid.Threads)t end=$($r.Process.End.Threads)t cpuDelta=$($r.Process.CpuSecDelta)s"
}
