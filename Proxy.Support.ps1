function Resolve-ProxyConfigPath([string]$Path) {
    if (-not $Path) {
        $local = Join-Path $PSScriptRoot 'proxy.local.json'
        $Path = if (Test-Path -LiteralPath $local -PathType Leaf) { $local } else { Join-Path $PSScriptRoot 'proxy.config.json' }
    }
    return (Resolve-Path -LiteralPath $Path).ProviderPath
}

function Assert-AppInstallation([string]$AppExe) {
    if (-not (Test-Path -LiteralPath $AppExe -PathType Leaf) -or [IO.Path]::GetFileName($AppExe) -ne 'Antigravity.exe') {
        throw "Antigravity executable not found: $AppExe"
    }
}

function Get-InstalledAppProcess([string]$AppExe) {
    $session = (Get-Process -Id $PID).SessionId
    $paths = $AppExe, (Join-Path (Split-Path -Parent $AppExe) 'resources\bin\language_server.exe')
    Get-Process -Name Antigravity,language_server -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $session -and $_.Path -in $paths }
}

function Test-InstalledAppWindow([Diagnostics.Process[]]$Processes) {
    foreach ($process in $Processes) {
        try {
            $process.Refresh()
            if (-not $process.HasExited -and $process.MainWindowHandle -ne [IntPtr]::Zero) { return $true }
        } catch {
            if (-not $process.HasExited) { throw }
        }
    }
    return $false
}

function Request-InstalledAppExit([string]$AppExe) {
    $hasWindow = $false
    foreach ($process in (Get-InstalledAppProcess $AppExe)) {
        try {
            if (-not $process.HasExited -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
                $hasWindow = $true
                $null = $process.CloseMainWindow()
            }
        } catch {
            if (-not $process.HasExited) { throw }
        }
    }
    return $hasWindow
}

function Wait-InstalledAppExit([string]$AppExe, [int]$TimeoutSeconds) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (-not (Get-InstalledAppProcess $AppExe)) { return $true }
        if ($clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { return $false }
        Start-Sleep -Milliseconds 250
    } while ($true)
}

function Stop-InstalledAppProcess([string]$AppExe, [hashtable]$ConfirmedStartTimes) {
    $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $targets = @(Get-InstalledAppProcess $AppExe)
    try {
        if ($ConfirmedStartTimes -and (Test-InstalledAppWindow $targets)) {
            throw 'An Antigravity window reopened. The background exit was canceled.'
        }
        foreach ($process in $targets) {
            if ($process.HasExited) { continue }
            try {
                # Hold the original handle while verifying ownership and terminating it.
                $null = $process.Handle
                if ($ConfirmedStartTimes -and $ConfirmedStartTimes[$process.Id] -ne $process.StartTime) {
                    throw 'The Antigravity process list changed. The background exit was canceled.'
                }
                $instance = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$($process.Id)"
                if ($process.HasExited) { continue }
                $owner = Invoke-CimMethod -InputObject $instance -MethodName GetOwnerSid
                if ($owner.ReturnValue -ne 0 -or $owner.Sid -ne $userSid -or $instance.ExecutablePath -ne $process.Path) {
                    throw "Cannot verify ownership of Antigravity process $($process.Id)."
                }
            } catch {
                if (-not $process.HasExited) { throw }
            }
        }
        if ($ConfirmedStartTimes -and (Test-InstalledAppWindow @(Get-InstalledAppProcess $AppExe))) {
            throw 'An Antigravity window reopened. The background exit was canceled.'
        }
        foreach ($process in $targets) {
            try { if (-not $process.HasExited) { $process.Kill() } }
            catch { if (-not $process.HasExited) { throw } }
        }
    } finally {
        foreach ($process in $targets) { $process.Dispose() }
    }
}

function Read-ProxyConfig([string]$Path) {
    try { $c = Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json }
    catch { throw "Cannot parse proxy configuration at '$Path'. Check the JSON syntax and encoding." }
    if ($c -isnot [pscustomobject]) { throw 'Proxy configuration must be a JSON object.' }
    $ranges = [ordered]@{
        UpstreamPort=@(1,65535); ListenPort=@(1,65535)
        ExpectedHttpStatus=@(200,299); ProbeTimeoutSeconds=@(1,3600)
        HeartbeatIntervalSeconds=@(1,3600); RetryIntervalSeconds=@(1,3600); StatisticsIntervalSeconds=@(1,3600)
        LogMaxBytes=@(4096,104857600); OutageLogMaxBytes=@(4096,104857600)
    }
    $known = @('AppExe','UpstreamHost','ProbeUrl') + @($ranges.Keys)
    if ($c.PSObject.Properties.Name | Where-Object { $_ -notin $known }) {
        throw 'Unrecognized proxy configuration setting. Use proxy.config.json as the template.'
    }
    foreach ($key in $ranges.Keys) {
        $min, $max = $ranges[$key]
        $value = $c.$key
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt $min -or $value -gt $max) {
            throw "$key must be a JSON integer between $min and $max."
        }
    }
    if ($c.AppExe -isnot [string] -or -not $c.AppExe.Trim()) { throw 'AppExe must be an executable path.' }
    $app = [Environment]::ExpandEnvironmentVariables($c.AppExe)
    if ($app -notmatch '^(?:[a-zA-Z]:[\\/]|\\\\)' -or [IO.Path]::GetFileName($app) -ne 'Antigravity.exe') {
        throw 'AppExe must resolve to an absolute path ending in Antigravity.exe.'
    }
    $c.AppExe = [IO.Path]::GetFullPath($app)
    $ip = $null
    if ($c.UpstreamHost -eq 'localhost') { $ip = [Net.IPAddress]::Loopback }
    elseif ($c.UpstreamHost -isnot [string] -or -not [Net.IPAddress]::TryParse($c.UpstreamHost, [ref]$ip) -or
        -not [Net.IPAddress]::IsLoopback($ip)) {
        throw 'UpstreamHost must be localhost or a loopback IP address.'
    }
    if ($c.UpstreamPort -eq $c.ListenPort) {
        throw 'UpstreamPort and ListenPort must be different.'
    }
    $probe = $null
    if ($c.ProbeUrl -isnot [string] -or -not [Uri]::TryCreate($c.ProbeUrl, [UriKind]::Absolute, [ref]$probe) -or
        $probe.Scheme -ne 'https' -or $probe.IsLoopback -or $probe.UserInfo -or $probe.Query -or $probe.Fragment) {
        throw 'ProbeUrl must be a non-loopback HTTPS URL without credentials, a query string, or a fragment.'
    }
    $c | Add-Member -NotePropertyMembers @{
        UpstreamAddress = $ip.ToString()
        UpstreamUrl = [UriBuilder]::new('http', $ip.ToString(), [int]$c.UpstreamPort).Uri.AbsoluteUri
        RelayUrl = "http://127.0.0.1:$($c.ListenPort)"
    } -PassThru
}

# Keep the newest complete UTF-8 records within the configured byte limit.
function Add-BoundedRecord([string]$Path, [string]$Record, [long]$Limit, [switch]$TrimOnly) {
    $bytes = [byte[]]@()
    if (-not $TrimOnly) { $bytes = [Text.Encoding]::UTF8.GetBytes($Record + "`n") }
    if ($bytes.Length -gt $Limit) { throw 'A single record exceeds the log limit.' }
    $length = if ([IO.File]::Exists($Path)) { ([IO.FileInfo]$Path).Length } else { 0 }
    if ($length + $bytes.Length -le $Limit) {
        if ($TrimOnly) {
            if (-not [IO.File]::Exists($Path)) { [IO.File]::WriteAllBytes($Path, [byte[]]@()) }
            return
        }
        $stream = [IO.File]::Open($Path, 'Append', 'Write', 'Read')
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        return
    }

    $old = [IO.File]::ReadAllBytes($Path)
    $budget = [Math]::Max(0, [long]($Limit * 0.9) - $bytes.Length)
    $start = [Math]::Max(0, $old.LongLength - $budget)
    if ($start -gt 0) { while ($start -lt $old.LongLength -and $old[$start - 1] -ne 10) { $start++ } }
    $temporary = $Path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        try {
            $stream.Write($old, [int]$start, [int]($old.LongLength - $start))
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        [IO.File]::Replace($temporary, $Path, [NullString]::Value)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Format-Bytes([long]$Value) {
    if ($Value -ge 1GB) { return ('{0:N2} GiB' -f ($Value / 1GB)) }
    if ($Value -ge 1MB) { return ('{0:N2} MiB' -f ($Value / 1MB)) }
    if ($Value -ge 1KB) { return ('{0:N1} KiB' -f ($Value / 1KB)) }
    return ('{0:N0} B' -f $Value)
}

function New-ProxyProbe($Config) {
    Add-Type -AssemblyName System.Net.Http
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.Proxy = [Net.WebProxy]::new($Config.UpstreamUrl, $false)
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($Config.ProbeTimeoutSeconds)
    $client.DefaultRequestHeaders.ConnectionClose = $true
    return $client
}

function Test-Upstream($Client, $Config) {
    try {
        $response = $Client.GetAsync($Config.ProbeUrl, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            if ([int]$response.StatusCode -eq $Config.ExpectedHttpStatus) { return $null }
            return "Expected HTTP $($Config.ExpectedHttpStatus), received $([int]$response.StatusCode)."
        } finally { $response.Dispose() }
    } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [OperationCanceledException]) { return "HTTPS probe timed out after $($Config.ProbeTimeoutSeconds)s." }
        return ($cause.Message -replace '[\r\n]+', ' ')
    }
}

function Start-ProxiedApp($Config) {
    if (-not ('AntigravityAppConsole' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'Proxy.AppConsole.cs') }
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Config.AppExe
    $info.WorkingDirectory = Split-Path -Parent $Config.AppExe
    $info.UseShellExecute = $false
    $info.Arguments = "--proxy-server=`"$($Config.RelayUrl)`" --proxy-bypass-list=`"localhost;127.0.0.1;[::1]`" --disable-quic --force-webrtc-ip-handling-policy=disable_non_proxied_udp"
    foreach ($key in 'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY') {
        $info.EnvironmentVariables[$key] = $Config.RelayUrl
    }
    $info.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
    $info.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
    return [AntigravityAppConsole]::Start($info)
}
