[CmdletBinding()]
param([string]$ConfigFile)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Proxy.Support.ps1')
$baseConfig = Resolve-ProxyConfigPath $ConfigFile
$original = Read-ProxyConfig $baseConfig
$testPath = Join-Path $root "logs\test-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testPath | Out-Null

function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}

function Wait-Log([string]$Pattern, [int]$Minimum = 1) {
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($monitor.HasExited) {
            Get-Content -LiteralPath (Join-Path $testPath 'stderr.log')
            throw "Test monitor exited early ($($monitor.ExitCode)). Logs: $testPath"
        }
        if ((Test-Path -LiteralPath $runLog) -and @(Select-String -LiteralPath $runLog -Pattern $Pattern).Count -ge $Minimum) { return }
        Start-Sleep -Milliseconds 200
    } while ($deadline.Elapsed.TotalSeconds -lt 30)
    throw "Timed out waiting for '$Pattern'. Logs: $testPath"
}

function Invoke-TestRelay {
    $code = & curl.exe --disable --noproxy localhost --proxy "http://127.0.0.1:$($config.ListenPort)" --connect-timeout 3 --max-time 7 --silent --output NUL --write-out '%{http_code}' $config.ProbeUrl
    if ($LASTEXITCODE -ne 0) { return 0 }
    return [int]$code
}

$fakeUpstream = $null
$monitor = $null
$upstreamPort = Get-FreePort
$config = Get-Content -Raw -Encoding UTF8 -LiteralPath $baseConfig | ConvertFrom-Json
$config.UpstreamHost = '127.0.0.1'
$config.UpstreamPort = $upstreamPort
$config.ListenPort = Get-FreePort
while ($config.ListenPort -eq $upstreamPort) { $config.ListenPort = Get-FreePort }
$config.HeartbeatIntervalSeconds = 1
$config.RetryIntervalSeconds = 1
$config.StatisticsIntervalSeconds = 1
$config.ProbeTimeoutSeconds = 5
$testConfig = Join-Path $testPath 'proxy.json'
$runLog = Join-Path $testPath 'antigravity-proxy.log'
$config | ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath $testConfig

try {
    if (-not ('AntigravityProxyRelay' -as [type])) { Add-Type -Path (Join-Path $root 'ProxyRelay.cs') }
    $fakeUpstream = New-Object AntigravityProxyRelay -ArgumentList @($upstreamPort,$original.UpstreamAddress,$original.UpstreamPort)
    $script = Join-Path $root 'Start-AntigravityProxy.ps1'
    $monitor = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -PassThru `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$script`" -ConfigFile `"$testConfig`" -LogDirectory `"$testPath`" -MonitorOnly" `
        -RedirectStandardOutput (Join-Path $testPath 'stdout.log') -RedirectStandardError (Join-Path $testPath 'stderr.log')
    Wait-Log '\[CONNECTED\]'
    if ((Invoke-TestRelay) -ne $config.ExpectedHttpStatus) { throw 'Initial request through relay failed.' }
    $amount = '[1-9][0-9.,\p{Zs}]* (?:B|KiB|MiB|GiB)'
    Wait-Log "accepted=[1-9].*upload=$amount, download=$amount, session="

    $fakeUpstream.Dispose()
    $fakeUpstream = $null
    Wait-Log '\[OUTAGE\]'
    Wait-Log '\[RETRY\]' 2
    if ((Invoke-TestRelay) -ne 0) { throw 'Relay unexpectedly passed traffic without its upstream.' }

    $rebind = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $fakeUpstream = New-Object AntigravityProxyRelay -ArgumentList @($upstreamPort,$original.UpstreamAddress,$original.UpstreamPort)
        } catch {
            # Windows may retain the exclusive listener's port while old TCP connections expire.
            $cause = $_.Exception.GetBaseException()
            if ($cause -isnot [Net.Sockets.SocketException] -or $cause.SocketErrorCode -ne 'AddressAlreadyInUse' -or
                $rebind.Elapsed.TotalSeconds -gt 180) { throw }
            Start-Sleep -Seconds 1
        }
    } while ($null -eq $fakeUpstream)
    Wait-Log '\[RECOVERED\]'
    if ((Invoke-TestRelay) -ne $config.ExpectedHttpStatus) { throw 'Request through the recovered relay failed.' }
    $events = @(Get-Content -LiteralPath (Join-Path $testPath 'outages.jsonl') | ConvertFrom-Json)
    if ($events.Count -ne 1 -or $events[0].status -ne 'recovered' -or
        $events[0].failedAttempts -lt 1 -or $events[0].reconnectAttempts -ne ($events[0].failedAttempts + 1)) {
        throw 'Expected one recovered outage record.'
    }
    Write-Host "PASS: relay HTTPS, byte counters, no fallback during failure, automatic recovery and one outage record. Logs: $testPath"
} finally {
    if ($monitor) {
        if (-not $monitor.HasExited) { $monitor.Kill(); $monitor.WaitForExit() }
        $monitor.Dispose()
    }
    if ($fakeUpstream) { $fakeUpstream.Dispose() }
}
