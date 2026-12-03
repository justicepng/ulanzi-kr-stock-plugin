# Mirabox KR/Global Stock & Macro Local Realtime Relay Server (v1.3.3, Port 18765)
# Zero-dependency Windows PowerShell HTTP relay with single-instance mutex, self-healing listener, and logging

$ErrorActionPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http

# Single-instance guard (safe for 5-minute Task Scheduler watchdog)
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\MiraboxKRStockRelayMutex", [ref]$createdNew)
if (-not $createdNew) {
    exit 0
}

$logPath = Join-Path $env:TEMP "krstock-relay.log"
function Write-RelayLog {
    param([string]$Message)
    try {
        if ((Test-Path $logPath) -and ((Get-Item $logPath).Length -gt 204800)) {
            Clear-Content -Path $logPath -ErrorAction SilentlyContinue
        }
        $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Add-Content -Path $logPath -Value "[$ts] $Message" -Encoding UTF8
    } catch {}
}

$port = 18765
$prefix = "http://127.0.0.1:$port/"

$handler = New-Object System.Net.Http.HttpClientHandler
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
$client = New-Object System.Net.Http.HttpClient($handler)
$client.Timeout = [TimeSpan]::FromSeconds(5)
$client.DefaultRequestHeaders.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36")
$client.DefaultRequestHeaders.Add("Referer", "https://m.stock.naver.com/")
$client.DefaultRequestHeaders.Add("Origin", "https://m.stock.naver.com")
$client.DefaultRequestHeaders.Add("Accept", "application/json, text/plain, */*")
$client.DefaultRequestHeaders.Add("Accept-Language", "ko-KR,ko;q=0.9,en-US;q=0.8,en;q=0.7")
$client.DefaultRequestHeaders.Add("Sec-Fetch-Site", "same-origin")
$client.DefaultRequestHeaders.Add("Sec-Fetch-Mode", "cors")
$client.DefaultRequestHeaders.Add("Sec-Fetch-Dest", "empty")

$etfCacheJson = $null
$etfCacheTime = [DateTime]::MinValue
$quoteCache = @{}
$quoteCacheTtlSec = 5

$globalMap = @{
    # 해외 지수 선물
    "NQCV1"     = "NQ=F"
    "NQ=F"      = "NQ=F"
    "ESCV1"     = "ES=F"
    "ES=F"      = "ES=F"
    "YMCV1"     = "YM=F"
    "YM=F"      = "YM=F"
    "RTYCV1"    = "RTY=F"
    "RTY=F"     = "RTY=F"
    # 해외 지수
    ".IXIC"     = "^IXIC"
    ".NDX"      = "^NDX"
    ".INX"      = "^GSPC"
    ".DJI"      = "^DJI"
    ".SOX"      = "^SOX"
    # 환율 & 달러인덱스
    "FX_USDKRW" = "KRW=X"
    "USDKRW"    = "KRW=X"
    "KRW=X"     = "KRW=X"
    "DX-Y.NYB"  = "DX-Y.NYB"
    "DXY"       = "DX-Y.NYB"
    "USDX"      = "DX-Y.NYB"
    "JPY=X"     = "JPY=X"
    "USDJPY"    = "JPY=X"
    "EURUSD=X"  = "EURUSD=X"
    "EURUSD"    = "EURUSD=X"
    # 원자재 (WTI, 브렌트유, 천연가스, 금, 은, 구리)
    "CL=F"      = "CL=F"
    "CLCV1"     = "CL=F"
    "WTI"       = "CL=F"
    "BZ=F"      = "BZ=F"
    "LCOCV1"    = "BZ=F"
    "BRENT"     = "BZ=F"
    "NG=F"      = "NG=F"
    "NGCV1"     = "NG=F"
    "GC=F"      = "GC=F"
    "GCCV1"     = "GC=F"
    "GOLD"      = "GC=F"
    "SI=F"      = "SI=F"
    "SICV1"     = "SI=F"
    "SILVER"    = "SI=F"
    "HG=F"      = "HG=F"
    "HGCV1"     = "HG=F"
    "COPPER"    = "HG=F"
    # 채권 금리 / 변동성 / 크립토
    "^TNX"      = "^TNX"
    "US10Y"     = "^TNX"
    "TNX"       = "^TNX"
    "^TYX"      = "^TYX"
    "US30Y"     = "^TYX"
    "TYX"       = "^TYX"
    "^VIX"      = "^VIX"
    "VIX"       = "^VIX"
    "BTC-USD"   = "BTC-USD"
    "BTC"       = "BTC-USD"
}

function Fetch-UrlText {
    param(
        [string]$Url,
        [bool]$UseEucKr = $false
    )
    $resp = $client.GetAsync($Url).GetAwaiter().GetResult()
    if (-not $resp.IsSuccessStatusCode) {
        throw "HTTP $([int]$resp.StatusCode)"
    }
    $bytes = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    if ($UseEucKr) {
        return [System.Text.Encoding]::GetEncoding(949).GetString($bytes)
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Fetch-ValidNaverQuote {
    param([string[]]$Urls)
    $lastErr = "no data"
    foreach ($u in $Urls) {
        try {
            $body = Fetch-UrlText -Url $u
            if ($body -match '"closePrice"\s*:') {
                return $body
            }
            $lastErr = "missing closePrice"
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw $lastErr
}

function Fetch-YahooQuote {
    param([string]$Symbol)
    $enc = [Uri]::EscapeDataString($Symbol)
    $urls = @(
        "https://query1.finance.yahoo.com/v8/finance/chart/${enc}?range=1d&interval=1m",
        "https://query2.finance.yahoo.com/v8/finance/chart/${enc}?range=1d&interval=1m"
    )
    $lastErr = "no yahoo data"
    foreach ($u in $urls) {
        try {
            $body = Fetch-UrlText -Url $u
            if ($body -match '"regularMarketPrice"\s*:') {
                return $body
            }
            $lastErr = "missing regularMarketPrice"
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw $lastErr
}

function Send-JsonResponse {
    param(
        $Response,
        [int]$StatusCode,
        [string]$JsonBody
    )
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "application/json; charset=utf-8"
    $Response.Headers.Add("Access-Control-Allow-Origin", "*")
    $Response.Headers.Add("Access-Control-Allow-Methods", "GET, OPTIONS")
    $Response.Headers.Add("Access-Control-Allow-Headers", "*")
    $Response.Headers.Add("Cache-Control", "no-store, no-cache, must-revalidate")
    $buf = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
    $Response.ContentLength64 = $buf.Length
    $Response.OutputStream.Write($buf, 0, $buf.Length)
    $Response.OutputStream.Close()
}

function Handle-HttpContext {
    param($ctx)
    $req = $ctx.Request
    $res = $ctx.Response

    if ($req.HttpMethod -eq "OPTIONS") {
        Send-JsonResponse -Response $res -StatusCode 200 -JsonBody "{}"
        return
    }

    $path = $req.Url.AbsolutePath.ToLowerInvariant()

    if ($path -eq "/health") {
        Send-JsonResponse -Response $res -StatusCode 200 -JsonBody '{"ok":true,"version":"1.3.3"}'
        return
    }

    if ($path -eq "/quote") {
        $code = $req.QueryString["code"]
        if ([string]::IsNullOrWhiteSpace($code)) {
            Send-JsonResponse -Response $res -StatusCode 400 -JsonBody '{"error":"missing code"}'
            return
        }
        $code = $code.Trim()
        $upper = $code.ToUpperInvariant()
        $now = [DateTime]::UtcNow
        if ($quoteCache.ContainsKey($upper)) {
            $entry = $quoteCache[$upper]
            if (($now - $entry.Time).TotalSeconds -lt $quoteCacheTtlSec) {
                Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $entry.Body
                return
            }
        }
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

        try {
            # 1) 국내 지수 / 국내 선물
            if ($upper -in @("KOSPI", "KOSDAQ", "KPI200", "KQI150", "FUT")) {
                $urls = @(
                    "https://m.stock.naver.com/api/index/$upper/basic?_t=$ts",
                    "https://polling.finance.naver.com/api/realtime/domestic/index/$upper?_t=$ts"
                )
                $body = Fetch-ValidNaverQuote -Urls $urls
                $quoteCache[$upper] = @{ Body = $body; Time = [DateTime]::UtcNow }
                Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
                return
            }

            # 2) 매핑된 해외 선물/지수/환율/매크로 지표
            if ($globalMap.ContainsKey($upper)) {
                $ySym = $globalMap[$upper]
                $body = Fetch-YahooQuote -Symbol $ySym
                $quoteCache[$upper] = @{ Body = $body; Time = [DateTime]::UtcNow }
                Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
                return
            }

            # 3) 국내 주식/ETF (6자리이며 숫자 포함)
            if ($code -match '^[0-9A-Za-z]{6}$' -and $code -match '\d') {
                $enc = [Uri]::EscapeDataString($code)
                $urls = @(
                    "https://m.stock.naver.com/api/stock/$enc/basic?_t=$ts",
                    "https://polling.finance.naver.com/api/realtime/domestic/stock/$enc?_t=$ts"
                )
                $body = Fetch-ValidNaverQuote -Urls $urls
                $quoteCache[$upper] = @{ Body = $body; Time = [DateTime]::UtcNow }
                Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
                return
            }

            # 4) 그 외 미국 개별주식/ETF/선물 티커 (예: QQQM, SCHD, NVDA 등)
            $body = Fetch-YahooQuote -Symbol $upper
            $quoteCache[$upper] = @{ Body = $body; Time = [DateTime]::UtcNow }
            Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
        } catch {
            $msg = $_.Exception.Message -replace '"', '\"'
            Write-RelayLog "Quote error [$upper]: $msg"
            Send-JsonResponse -Response $res -StatusCode 502 -JsonBody "{`"error`":`"$msg`"}"
        }
        return
    }

    if ($path -eq "/search") {
        $q = $req.QueryString["q"]
        if ([string]::IsNullOrWhiteSpace($q)) {
            Send-JsonResponse -Response $res -StatusCode 200 -JsonBody '{"items":[]}'
            return
        }
        try {
            $enc = [Uri]::EscapeDataString($q.Trim())
            $u = "https://m.stock.naver.com/front-api/search/autoComplete?query=$enc&target=stock,index"
            $body = Fetch-UrlText -Url $u
            Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
        } catch {
            $msg = $_.Exception.Message -replace '"', '\"'
            Send-JsonResponse -Response $res -StatusCode 502 -JsonBody "{`"error`":`"$msg`"}"
        }
        return
    }

    if ($path -eq "/etf") {
        $now = [DateTime]::UtcNow
        if ($null -ne $etfCacheJson -and ($now - $etfCacheTime).TotalMinutes -lt 10) {
            Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $etfCacheJson
            return
        }
        try {
            $u = "https://finance.naver.com/api/sise/etfItemList.nhn"
            $body = Fetch-UrlText -Url $u -UseEucKr $true
            $etfCacheJson = $body
            $etfCacheTime = $now
            Send-JsonResponse -Response $res -StatusCode 200 -JsonBody $body
        } catch {
            $msg = $_.Exception.Message -replace '"', '\"'
            Send-JsonResponse -Response $res -StatusCode 502 -JsonBody "{`"error`":`"$msg`"}"
        }
        return
    }

    Send-JsonResponse -Response $res -StatusCode 404 -JsonBody '{"error":"not found"}'
}

# Self-healing HttpListener loop (recovers automatically after sleep/resume or network reset)
try {
    while ($true) {
        $listener = $null
        try {
            $listener = New-Object System.Net.HttpListener
            $listener.Prefixes.Add($prefix)
            $listener.Start()
            Write-RelayLog "Relay v1.3.3 started on $prefix (PID: $PID)"

            while ($listener.IsListening) {
                $ctx = $listener.GetContext()
                try {
                    Handle-HttpContext -ctx $ctx
                } catch {
                    Write-RelayLog "Request handling error: $($_.Exception.Message)"
                    try { $ctx.Response.Abort() } catch {}
                }
            }
        } catch {
            Write-RelayLog "Listener interrupted (restarting in 2s): $($_.Exception.Message)"
        } finally {
            if ($null -ne $listener) {
                try { $listener.Stop() } catch {}
                try { $listener.Close() } catch {}
            }
        }
        Start-Sleep -Seconds 2
    }
} finally {
    try { $mutex.ReleaseMutex() } catch {}
    try { $mutex.Dispose() } catch {}
}
