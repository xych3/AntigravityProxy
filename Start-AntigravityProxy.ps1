[CmdletBinding()]
param(
    [string]$ConfigFile,
    [string]$LogDirectory,
    [switch]$Check,
    [switch]$MonitorOnly,
    [switch]$NoElevation,
    [switch]$RestartExisting,
    [switch]$ForceRestartExisting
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
$appOpenMessage = 'Antigravity is already running. Exit it from the app menu, or use -RestartExisting.'
$restartRequested = $RestartExisting -or $ForceRestartExisting
$canConfirmExit = -not [Console]::IsInputRedirected

function Write-Event([string]$Kind, [string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Kind, $Message
    $color = switch ($Kind) {
        { $_ -in 'CONNECTED','RECOVERED' } { 'Green' }
        { $_ -in 'OUTAGE','RETRY','ERROR','WAIT','WARN' } { 'Yellow' }
        'STATS' { 'Cyan' }
        default { 'Gray' }
    }
    Write-Host $line -ForegroundColor $color
    try { Add-BoundedRecord $logPath $line $config.LogMaxBytes }
    catch { Write-Warning "Cannot write run log: $($_.Exception.GetBaseException().Message)" }
}

function Wait-AppWindowsClosed([string]$AppExe) {
    if (-not (Test-InstalledAppWindow @(Get-InstalledAppProcess $AppExe))) { return }
    Write-Event 'WAIT' 'Close the Antigravity window. The launcher will then check for background processes.'
    do { Start-Sleep -Milliseconds 500 }
    while (Test-InstalledAppWindow @(Get-InstalledAppProcess $AppExe))
}

function Confirm-BackgroundAppExit([string]$AppExe) {
    $remaining = @(Get-InstalledAppProcess $AppExe)
    if (-not $remaining.Count) { return $true }
    if (-not $canConfirmExit -or (Test-InstalledAppWindow $remaining)) { return $false }

    $confirmed = @{}
    $labels = foreach ($process in $remaining) {
        try {
            if ($process.HasExited) { continue }
            $confirmed[$process.Id] = $process.StartTime
            '{0} (PID {1})' -f $process.ProcessName, $process.Id
        } catch {
            if (-not $process.HasExited) { throw }
        }
    }
    if (-not $confirmed.Count) { return (Wait-InstalledAppExit $AppExe 0) }

    Write-Event 'WAIT' ('Background Antigravity processes: ' + ($labels -join ', '))
    $answer = Read-Host 'Type EXIT to terminate these processes, or press Enter to keep them running'
    if ($answer -ine 'EXIT') { return $false }
    try {
        Stop-InstalledAppProcess $AppExe -ConfirmedStartTimes $confirmed
        return (Wait-InstalledAppExit $AppExe 5)
    } catch {
        Write-Event 'WARN' $_.Exception.GetBaseException().Message
        return $false
    }
}

function Prepare-AppLaunch([string]$AppExe) {
    if (-not (Get-InstalledAppProcess $AppExe)) { return $true }
    if (-not $restartRequested) {
        if (-not $canConfirmExit) {
            Write-Event 'WAIT' $appOpenMessage
            return $false
        }
        Wait-AppWindowsClosed $AppExe
        if (Wait-InstalledAppExit $AppExe 2) { return $true }
        return (Confirm-BackgroundAppExit $AppExe)
    }

    Write-Event 'APP' 'Requesting a normal exit from Antigravity.'
    $exitTimeout = if (Request-InstalledAppExit $AppExe) { 20 } else { 2 }
    if (Wait-InstalledAppExit $AppExe $exitTimeout) { return $true }
    if (-not $ForceRestartExisting) {
        Write-Event 'WAIT' 'Antigravity is still running. Exit it from the app menu. For a stuck process, use -ForceRestartExisting.'
        return $false
    }

    Write-Event 'WARN' 'Forcing the remaining Antigravity processes from this installation to exit.'
    try { Stop-InstalledAppProcess $AppExe }
    catch {
        Write-Event 'ERROR' $_.Exception.GetBaseException().Message
        return $false
    }
    return (Wait-InstalledAppExit $AppExe 5)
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
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [IO.IOException] -and ($cause.HResult -band 0xFFFF) -in 32,33) {
            Write-Host '[WAIT] The proxy launcher is already running for this log directory.' -ForegroundColor Yellow
            exit 1
        }
        throw
    }
    Add-BoundedRecord $logPath '' $config.LogMaxBytes -TrimOnly
    Add-BoundedRecord $outagePath '' $config.OutageLogMaxBytes -TrimOnly
    if (-not $MonitorOnly) {
        Assert-AppInstallation $config.AppExe
        if (-not $restartRequested) {
            if (-not $canConfirmExit -and (Get-InstalledAppProcess $config.AppExe)) {
                Write-Event 'WAIT' $appOpenMessage
                exit 1
            }
            if ($canConfirmExit) { Wait-AppWindowsClosed $config.AppExe }
        }
    }
    if (-not ('AntigravityProxyRelay' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'ProxyRelay.cs') }
    $relay = New-Object AntigravityProxyRelay -ArgumentList @([int]$config.ListenPort, $config.UpstreamAddress, $config.UpstreamPort)
    Write-Event 'START' "$($config.RelayUrl) -> $($config.UpstreamUrl)"

    if (-not $MonitorOnly) {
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
    $nextWindowCheck = 0.0
    $windowSeen = $false
    $closedSince = $null
    $backgroundPrompted = $false

    while ($true) {
        if ($relay.Completion.IsCompleted) {
            $relay.Completion.GetAwaiter().GetResult()
            throw 'The loopback relay stopped unexpectedly.'
        }
        $elapsed = $clock.Elapsed.TotalSeconds
        if ($app -and $elapsed -ge $nextWindowCheck) {
            $nextWindowCheck = $elapsed + 1
            $remaining = @(Get-InstalledAppProcess $config.AppExe)
            if ($app.HasExited -and (-not $remaining.Count -or -not $canConfirmExit)) { break }

            if ($canConfirmExit -and (Test-InstalledAppWindow $remaining)) {
                $windowSeen = $true
                $closedSince = $null
                $backgroundPrompted = $false
            } elseif ($canConfirmExit -and ($windowSeen -or $app.HasExited)) {
                if ($null -eq $closedSince) { $closedSince = $elapsed }
                if (-not $backgroundPrompted -and $elapsed - $closedSince -ge 2) {
                    $backgroundPrompted = $true
                    if (Confirm-BackgroundAppExit $config.AppExe) {
                        if ($app.HasExited) { break }
                    } else {
                        Write-Event 'WAIT' 'Antigravity processes are still running. The proxy will stay on.'
                    }
                }
            }
        }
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
                    if (-not (Prepare-AppLaunch $config.AppExe)) {
                        Write-Event 'WAIT' 'Antigravity is still running. A new instance was not started.'
                        exit 1
                    }
                    $app = Start-ProxiedApp $config
                    Write-Event 'APP' "Antigravity started (PID $($app.Id))."
                }
            }
        }
        if ($elapsed -ge $nextStatsAt) {
            $session = if ($healthy) { $elapsed - $connectedAt } else { 0.0 }
            $nextStatsAt = $elapsed + $config.StatisticsIntervalSeconds
            Write-Event 'STATS' ('online={0}, healthy-sessions={1}, recovered={2}, probes={3}, accepted={4}, active={5}, relay-errors={6}, upload={7}, download={8}, session={9}, total-online={10}' -f
                $healthy,$connections,$recoveries,$attempts,$relay.Accepted,$relay.Active,$relay.Failed,
                (Format-Bytes $relay.Uploaded),(Format-Bytes $relay.Downloaded),([TimeSpan]::FromSeconds([Math]::Floor($session))),
                ([TimeSpan]::FromSeconds([Math]::Floor($onlineSeconds + $session))))
        }
        Start-Sleep -Milliseconds 400
    }
    if ($app.HasExited) { Write-Event 'APP' "Antigravity exited (code $($app.ExitCode))." }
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
            elseif ($relay) { Write-Event 'STOP' 'Local relay stopped.' }
        } finally { $lock.Dispose() }
    }
}
