[CmdletBinding()]
param(
    [string]$ConfigFile,
    [string]$LogDirectory,
    [switch]$Check,
    [switch]$MonitorOnly,
    [switch]$NoElevation
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Proxy.Support.ps1')
if (-not $LogDirectory) { $LogDirectory = Join-Path $PSScriptRoot 'logs' }
$ConfigFile = Resolve-ProxyConfigPath $ConfigFile
$config = Read-ProxyConfig $ConfigFile
$firewallScript = Join-Path $PSScriptRoot 'Proxy.Firewall.ps1'
$updaterExe = Join-Path $env:LOCALAPPDATA 'antigravity-updater\installer.exe'
$guard = @{ AppExe = $config.AppExe; UpdaterExe = $updaterExe }
$relay = $null
$probe = $null
$app = $null
$lock = $null
$outage = $null

function Write-Event([string]$Kind, [string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Kind, $Message
    $color = switch ($Kind) {
        { $_ -in 'CONNECTED','RECOVERED' } { 'Green' }
        { $_ -in 'OUTAGE','RETRY','ERROR','WAIT' } { 'Yellow' }
        'STATS' { 'Cyan' }
        default { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
    try { Add-BoundedRecord $logPath $line $config.LogMaxBytes }
    catch { Write-Warning "Cannot write run log: $($_.Exception.GetBaseException().Message)" }
}

try {
    $probe = New-ProxyProbe $config
    if ($Check) {
        $upstreamFailure = Test-Upstream $probe $config
        $guardFailure = $null
        try { & $firewallScript -Mode Check @guard }
        catch { $guardFailure = $_.Exception.Message }
        [pscustomobject]@{
            Application = $config.AppExe
            Relay = $config.RelayUrl
            Upstream = $config.UpstreamUrl
            ExpectedHttpStatus = $config.ExpectedHttpStatus
            Probe = if ($upstreamFailure) { $upstreamFailure } else { 'OK' }
            Firewall = if ($guardFailure) { $guardFailure } else { 'OK' }
        } | Format-List
        if ($upstreamFailure -or $guardFailure) { exit 1 }
        return
    }

    $LogDirectory = (New-Item -ItemType Directory -Path $LogDirectory -Force).FullName
    $logPath = Join-Path $LogDirectory 'antigravity-proxy.log'
    $outagePath = Join-Path $LogDirectory 'outages.jsonl'
    try { $lock = [IO.File]::Open((Join-Path $LogDirectory '.proxy.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "Cannot lock $LogDirectory. Check for another proxy launcher using this log directory." }
    Add-BoundedRecord $logPath '' $config.LogMaxBytes -TrimOnly
    Add-BoundedRecord $outagePath '' $config.OutageLogMaxBytes -TrimOnly
    if (-not ('AntigravityProxyRelay' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'ProxyRelay.cs') }
    $relay = New-Object AntigravityProxyRelay -ArgumentList @([int]$config.ListenPort, $config.UpstreamAddress, $config.UpstreamPort)
    Write-Event 'START' "$($config.RelayUrl) -> $($config.UpstreamUrl)"

    if (-not $MonitorOnly) {
        Assert-AppInstallation $config.AppExe
        $existing = Get-Process -Name Antigravity -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $config.AppExe }
        if ($existing) { throw 'Antigravity is already running. Exit it normally before launching through this script.' }
        try { & $firewallScript -Mode Check @guard }
        catch {
            if ($NoElevation) { throw }
            Write-Event 'WAIT' 'Windows administrator approval is required to install Antigravity-only outbound firewall rules.'
            $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$firewallScript`" -Mode Install -AppExe `"$($config.AppExe)`" -UpdaterExe `"$updaterExe`""
            $installer = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
                -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -PassThru -Wait
            try {
                if ($installer.ExitCode -ne 0) { throw "Firewall install failed (exit $($installer.ExitCode))." }
            } finally { $installer.Dispose() }
            & $firewallScript -Mode Check @guard
        }
        Write-Event 'FIREWALL' 'Direct outbound traffic is blocked for the installed Antigravity executables.'
    }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $nextProbeAt = 0.0
    $nextStatsAt = $config.StatisticsIntervalSeconds
    $lastHealthyAt = $null
    $connectedAt = 0.0
    $onlineSeconds = 0.0
    $attempts = 0
    $connections = 0
    $healthy = $false
    $recoveries = 0

    while ($null -eq $app -or -not $app.HasExited) {
        if ($relay.Completion.IsCompleted) {
            $relay.Completion.GetAwaiter().GetResult()
            throw 'The loopback relay stopped unexpectedly.'
        }
        $elapsed = $clock.Elapsed.TotalSeconds
        if ($elapsed -ge $nextProbeAt) {
            $attempts++
            $failure = Test-Upstream $probe $config
            $detectedAt = [DateTimeOffset]::UtcNow
            $elapsed = $clock.Elapsed.TotalSeconds
            if ($failure) {
                if ($healthy) {
                    $onlineSeconds += $elapsed - $connectedAt
                    $outage = [ordered]@{
                        id = [Guid]::NewGuid().ToString('N'); status = 'recovered'
                        relay = $config.RelayUrl; upstream = $config.UpstreamUrl
                        detectedAt = $detectedAt.ToString('o'); lastHealthyAt = $lastHealthyAt.ToString('o')
                        firstReason = $failure; lastReason = $failure; reconnectAttempts = 0; failedAttempts = 0
                    }
                    $outageStartedAt = $elapsed
                    Write-Event 'OUTAGE' $failure
                } elseif ($outage) {
                    $outage.reconnectAttempts++
                    $outage.failedAttempts++
                    $outage.lastReason = $failure
                }
                $healthy = $false
                $nextProbeAt = $elapsed + $config.RetryIntervalSeconds
                Write-Event 'RETRY' "$failure Retrying in $($config.RetryIntervalSeconds)s."
            } else {
                $lastHealthyAt = $detectedAt
                $nextProbeAt = $elapsed + $config.HeartbeatIntervalSeconds
                if (-not $healthy) {
                    $connectedAt = $elapsed
                    $connections++
                    Write-Event 'CONNECTED' "HTTPS through $($config.UpstreamUrl) returned $($config.ExpectedHttpStatus)."
                }
                $healthy = $true
                if ($outage) {
                    $outage.reconnectAttempts++
                    $outage.recoveredAt = $detectedAt.ToString('o')
                    $outage.durationSeconds = [Math]::Round($elapsed - $outageStartedAt, 3)
                    $record = $outage | ConvertTo-Json -Compress
                    try { Add-BoundedRecord $outagePath $record $config.OutageLogMaxBytes }
                    catch {
                        Write-Event 'WARN' 'Cannot write the outage log. Recovery details follow in the run log.'
                        Write-Event 'OUTAGE-RECORD' $record
                    }
                    $recoveries++
                    Write-Event 'RECOVERED' ('Outage {0}: {1:N1}s, attempts={2}, failed={3}.' -f $outage.id,$outage.durationSeconds,$outage.reconnectAttempts,$outage.failedAttempts)
                    $outage = $null
                }
                if (-not $MonitorOnly -and $null -eq $app) {
                    $app = Start-ProxiedApp $config
                    Write-Event 'APP' "Antigravity started (PID $($app.Id))."
                }
            }
        }
        if ($elapsed -ge $nextStatsAt) {
            $session = if ($healthy) { $elapsed - $connectedAt } else { 0.0 }
            $nextStatsAt = $elapsed + $config.StatisticsIntervalSeconds
            Write-Event 'STATS' ('online={0}, healthy-sessions={1}, recovered={2}, probes={3}, accepted={4}, active={5}, relay-errors={6}, upload={7} B, download={8} B, session={9}, total-online={10}' -f
                $healthy,$connections,$recoveries,$attempts,$relay.Accepted,$relay.Active,$relay.Failed,
                $relay.Uploaded,$relay.Downloaded,([TimeSpan]::FromSeconds([Math]::Floor($session))),
                ([TimeSpan]::FromSeconds([Math]::Floor($onlineSeconds + $session))))
        }
        Start-Sleep -Milliseconds 400
    }
    Write-Event 'APP' "Antigravity exited (code $($app.ExitCode))."
} catch {
    if ($lock) { Write-Event 'ERROR' $_.Exception.GetBaseException().Message }
    throw
} finally {
    if ($relay) { $relay.Dispose() }
    if ($app) { $app.Dispose() }
    if ($probe) { $probe.Dispose() }
    if ($lock) {
        try {
            if ($outage) { Write-Event 'STOP' "Stopped during outage $($outage.id) after $($outage.reconnectAttempts) reconnect attempts." }
            else { Write-Event 'STOP' 'Local relay stopped.' }
        } finally { $lock.Dispose() }
    }
}
