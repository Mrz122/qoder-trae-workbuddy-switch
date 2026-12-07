# bench-common.ps1
# 性能基线 / 压测共享模块：HttpClient 复用、机器负载快照、统计量、端点清单。
# 仅用于只读 GET 端点；不包含任何 POST / 写操作 / 上游大模型调用。
# PowerShell 7+（pwsh 7.6 验证）。

Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# 端点清单（路由与参数均来自代码核对，2026-12-07 实测探活）：
#   - 路由表：crates\buddy-switch-server\src\api.rs
#   - scope 合法值：crates\buddy-switch-core\src\modules\product.rs::resolve_scope_param
#     合法取值 wb-cn / wb-global / trae-cn / trae-global / qoder-cn / qoder-global（fail-closed）
#   - /api/vscode-sessions 需要 client(vscode|codebuddy-ide) + uid，缺省 400（契约探针，不计时）
#   - 所有 POST 端点一律不进压测清单（改数据 / 触发真实动作 / 可能计费）。
# ---------------------------------------------------------------------------

function Get-BenchManifest {
    <# 只读 GET 基线端点清单。assets 哈希文件名在运行时从首页 HTML 解析，避免硬编码过期。 #>
    return @(
        [pscustomobject]@{ Endpoint = '/';                       Category = 'static';    Role = 'first-screen'; Query = $null;     Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/assets/INDEX-JS';       Category = 'static';    Role = 'first-screen'; Query = $null;     Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/assets/INDEX-CSS';     Category = 'static';    Role = 'first-screen'; Query = $null;     Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/api/status';            Category = 'api';       Role = 'first-screen'; Query = 'region=cn'; Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/api/sessions';          Category = 'api';       Role = 'first-screen'; Query = $null;     Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/api/accounts';         Category = 'api';       Role = 'first-screen'; Query = $null;     Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/api/accounts/list';     Category = 'api';       Role = 'first-screen'; Query = 'scope=wb-cn'; Weight = 'P0' }
        [pscustomobject]@{ Endpoint = '/api/accounts/trash';    Category = 'api';       Role = 'light-read';   Query = 'scope=wb-cn'; Weight = 'P1' }
        [pscustomobject]@{ Endpoint = '/api/account/token-today';  Category = 'api';    Role = 'light-read';   Query = $null;     Weight = 'P1' }
        [pscustomobject]@{ Endpoint = '/api/account/token-trend';  Category = 'api';    Role = 'light-read';   Query = $null;     Weight = 'P1' }
        [pscustomobject]@{ Endpoint = '/api/account/usage-dim';   Category = 'api';    Role = 'light-read';   Query = $null;     Weight = 'P1' }
        [pscustomobject]@{ Endpoint = '/api/backup/auto/list';    Category = 'api';    Role = 'light-read';   Query = $null;     Weight = 'P1' }
        [pscustomobject]@{ Endpoint = '/api/logs/runtime';        Category = 'api';    Role = 'light-read';   Query = $null;     Weight = 'P1' }
    )
}

function Get-ContractProbes {
    <# 契约探针：只记录状态码 / 错误形状，不纳入耗时统计。 #>
    return @(
        [pscustomobject]@{ Endpoint = '/api/vscode-sessions';        Query = $null;          Expect = 400; Reason = '缺 client+uid，fail-closed 400' }
        [pscustomobject]@{ Endpoint = '/api/accounts/list';         Query = 'scope=bad';    Expect = 400; Reason = '非法 scope，fail-closed 400，错误文案须列出合法取值' }
    )
}

function New-BenchHttpClient {
    param([int]$TimeoutSec = 15)

    # 复用连接池的 HttpClient：SocketsHttpHandler 保活连接，避免每次请求重连。
    # 对比 Invoke-WebRequest：后者每次调用有 2~5ms 固定进程/序列化开销，对 2~5ms 轻接口是数量级误差。
    $handler = New-Object System.Net.Http.SocketsHttpHandler
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::None
    $handler.PooledConnectionLifetime = [TimeSpan]::FromMinutes(10)
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    $client.DefaultRequestHeaders.ConnectionClose = $false
    return $client
}

function Resolve-FullUrl {
    param([string]$BaseUrl, [string]$Endpoint, [string]$Query)
    $url = "$BaseUrl$Endpoint"
    if ($Query) { $url += "?$Query" }
    return $url
}

function Get-HashedAssets {
    <# 从首页 HTML 解析带内容哈希的 JS/CSS 资源路径。 #>
    param([string]$BaseUrl, [System.Net.Http.HttpClient]$Client)
    $out = @{ IndexJs = $null; IndexCss = $null }
    try {
        $html = $Client.GetStringAsync("$BaseUrl/").GetAwaiter().GetResult()
        $js = [regex]::Match($html, '/assets/[^"'' ]+\.js')
        $css = [regex]::Match($html, '/assets/[^"'' ]+\.css')
        if ($js.Success) { $out.IndexJs = $js.Value }
        if ($css.Success) { $out.IndexCss = $css.Value }
    } catch {
        Write-Warning "解析首页静态资源失败：$($_.Exception.Message)"
    }
    return $out
}

function Invoke-BenchRequest {
    <# 发一次 GET，返回耗时(ms)/状态码/字节/异常。只做读取，不写任何东西。 #>
    param(
        [System.Net.Http.HttpClient]$Client,
        [string]$Url,
        [int]$TimeoutSec = 15
    )
    $record = [pscustomobject]@{
        ElapsedMs   = $null
        StatusCode = $null
        Bytes       = 0
        IsTimeout   = $false
        IsError     = $false
        Error       = $null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = $Client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $sw.Stop()
        $record.ElapsedMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 3)
        $record.StatusCode = [int]$resp.StatusCode
        $record.Bytes = $body.Length
        if (-not ($record.StatusCode -ge 200 -and $record.StatusCode -lt 300)) { $record.IsError = $true }
    } catch [System.Threading.Tasks.TaskCanceledException] {
        $sw.Stop()
        $record.IsTimeout = $true
        $record.IsError = $true
        $record.Error = 'timeout'
    } catch {
        $sw.Stop()
        $record.IsError = $true
        $record.Error = $_.Exception.GetType().Name
    }
    return $record
}

function Get-Percentile {
    <# 最近秩法（nearest-rank）百分位。$Values 已为数值数组。 #>
    param([double[]]$Values, [double]$Percentile)
    if ($Values.Count -eq 0) { return $null }
    $sorted = $Values | Sort-Object
    $rank = [math]::Ceiling($Percentile / 100.0 * $sorted.Count)
    if ($rank -lt 1) { $rank = 1 }
    if ($rank -gt $sorted.Count) { $rank = $sorted.Count }
    return [math]::Round($sorted[$rank - 1], 3)
}

function Get-Stats {
    <# 由样本记录集合计算分位 / 均值 / 标准差 / 错误分布。 #>
    param([object[]]$Records)

    $ok = @($Records | Where-Object { -not $_.IsError })
    $lat = @($ok | ForEach-Object { $_.ElapsedMs })
    $bytes = @($ok | ForEach-Object { $_.Bytes })

    $statusDist = @{}
    foreach ($r in $Records) {
        $key = if ($null -eq $r.StatusCode) { 'EXC' } else { "$($r.StatusCode)" }
        if ($statusDist.ContainsKey($key)) { $statusDist[$key]++ } else { $statusDist[$key] = 1 }
    }

    $n = @($Records).Count
    $errCount = @($Records | Where-Object { $_.IsError }).Count
    $timeoutCount = @($Records | Where-Object { $_.IsTimeout }).Count

    $mean = if ($lat.Count -gt 0) { [math]::Round(($lat | Measure-Object -Average).Average, 3) } else { $null }
    $stddev = $null
    if ($lat.Count -ge 2) {
        $avg = ($lat | Measure-Object -Average).Average
        $sumSq = ($lat | ForEach-Object { [math]::Pow($_ - $avg, 2) } | Measure-Object -Sum).Sum
        $stddev = [math]::Round([math]::Sqrt($sumSq / ($lat.Count - 1)), 3)
    }

    return [pscustomobject]@{
        SampleCount    = $n
        OkCount        = $ok.Count
        ErrorCount     = $errCount
        TimeoutCount   = $timeoutCount
        ErrorRate      = if ($n -gt 0) { [math]::Round($errCount / $n, 4) } else { 0 }
        MinMs          = if ($lat.Count) { Get-Percentile $lat 0 } else { $null }
        P50Ms          = if ($lat.Count) { Get-Percentile $lat 50 } else { $null }
        P95Ms          = if ($lat.Count) { Get-Percentile $lat 95 } else { $null }
        P99Ms          = if ($lat.Count) { Get-Percentile $lat 99 } else { $null }
        MaxMs          = if ($lat.Count) { Get-Percentile $lat 100 } else { $null }
        MeanMs         = $mean
        StddevMs       = $stddev
        BytesMedian    = if ($bytes.Count) { Get-Percentile $bytes 50 } else { $null }
        BytesMin       = if ($bytes.Count) { ($bytes | Measure-Object -Minimum).Minimum } else { $null }
        BytesMax       = if ($bytes.Count) { ($bytes | Measure-Object -Maximum).Maximum } else { $null }
        StatusDist     = $statusDist
    }
}

function Get-MachineSnapshot {
    <# 采集测量时机的机器负载快照；失败项留空，不阻断采样。 #>
    param([int]$ServicePid = 21784)

    $snap = [ordered]@{
        Timestamp       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz')
        OS              = [System.Environment]::OSVersion.VersionString
        MachineName     = $env:COMPUTERNAME
        CpuLoadPct      = $null
        MemAvailableMB  = $null
        ServicePid      = $null
        ServiceStart    = $null
        ListenEndpoints = @()
        ActiveConns     = $null
        Note            = $null
    }

    try {
        $cpu = (Get-Counter '\Processor(_Total)\% Processor Time' -ErrorAction Stop).CounterSamples.CookedValue
        $snap.CpuLoadPct = [math]::Round($cpu, 2)
    } catch { $snap.CpuLoadPct = 'unavailable' }

    try {
        $mem = (Get-Counter '\Memory\Available MBytes' -ErrorAction Stop).CounterSamples.CookedValue
        $snap.MemAvailableMB = [math]::Round($mem, 1)
    } catch { $snap.MemAvailableMB = 'unavailable' }

    $proc = Get-Process -Id $ServicePid -ErrorAction SilentlyContinue
    if ($proc) {
        $snap.ServicePid = $proc.Id
        $snap.ServiceStart = $proc.StartTime.ToString('yyyy-MM-ddTHH:mm:ss')
    }

    try {
        $listen = Get-NetTCPConnection -LocalPort 57890 -State Listen -ErrorAction Stop
        $snap.ListenEndpoints = @($listen | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort) pid=$($_.OwningProcess)" })
        $conns = Get-NetTCPConnection -LocalPort 57890 -ErrorAction Stop | Where-Object { $_.State -ne 'Listen' }
        $snap.ActiveConns = @($conns).Count
    } catch { }

    return [pscustomobject]$snap
}

function Get-TimestampTag {
    return (Get-Date).ToString('yyyyMMdd-HHmmss')
}
