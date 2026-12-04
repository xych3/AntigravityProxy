[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'Proxy.Support.ps1')
$testPath = Join-Path $root "logs\unit-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testPath | Out-Null

foreach ($path in (Get-ChildItem -Path $root,$PSScriptRoot -Filter '*.ps1' -File).FullName) {
    $tokens = $null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors) { throw ($errors | Out-String) }
}

$defaultFile = Join-Path $root 'proxy.config.json'
$config = Read-ProxyConfig $defaultFile
if ($config.UpstreamAddress -ne '127.0.0.1' -or $config.UpstreamPort -ne 10808 -or
    $config.RelayUrl -ne 'http://127.0.0.1:18089') { throw 'Unexpected default proxy settings.' }

function Save-TestConfig($Overrides) {
    $candidate = Get-Content -LiteralPath $defaultFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($key in $Overrides.Keys) { $candidate | Add-Member -NotePropertyName $key -NotePropertyValue $Overrides[$key] -Force }
    $path = Join-Path $testPath 'proxy.local.json'
    $candidate | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    return $path
}

$ipv6 = Read-ProxyConfig (Save-TestConfig @{ UpstreamHost = '::1' })
$ipv6Url = [Uri]$ipv6.UpstreamUrl
$ipv6Address = [Net.IPAddress]::Parse($ipv6Url.Host.Trim([char[]]'[]'))
if (-not $ipv6Address.Equals([Net.IPAddress]::IPv6Loopback) -or $ipv6Url.Port -ne 10808) {
    throw 'IPv6 loopback was not normalized.'
}
foreach ($case in @(
    @{ UpstreamHost = '192.0.2.1' }
    @{ UpstreamPort = '10808' }
    @{ ListenPort = 18089.5 }
    @{ ListenPort = 10808 }
    @{ ProbeUrl = 'https://localhost/probe' }
    @{ ProbeUrl = 'https://example.invalid/probe?example=value' }
    @{ AppExe = 'relative\Antigravity.exe' }
    @{ LogMaxBytes = 10 }
    @{ UnrecognizedSetting = $true }
)) {
    $file = Save-TestConfig $case
    $rejected = $false
    try { Read-ProxyConfig $file | Out-Null }
    catch { $rejected = $true }
    if (-not $rejected) { throw "Invalid configuration accepted: $($case.Keys)." }
}

$decimalSeparator = [Globalization.CultureInfo]::CurrentCulture.NumberFormat.NumberDecimalSeparator
foreach ($case in @(
    @{ Bytes = 0; Expected = '0 B' }
    @{ Bytes = 1023; Expected = ('{0:N0} B' -f 1023) }
    @{ Bytes = 1KB; Expected = "1${decimalSeparator}0 KiB" }
    @{ Bytes = 1536; Expected = "1${decimalSeparator}5 KiB" }
    @{ Bytes = 1MB; Expected = "1${decimalSeparator}00 MiB" }
    @{ Bytes = 1GB; Expected = "1${decimalSeparator}00 GiB" }
)) {
    if ((Format-Bytes $case.Bytes) -ne $case.Expected) { throw "Unexpected traffic display for $($case.Bytes) bytes." }
}

$log = Join-Path $testPath 'bounded.log'
$unicode = [string][char]0x4e2d + [char]0x6587
foreach ($i in 1..100) { Add-BoundedRecord $log ("{0:D3} {1}" -f $i, ($unicode * 40)) 4096 }
$records = @(Get-Content -LiteralPath $log -Encoding UTF8)
if ((Get-Item -LiteralPath $log).Length -gt 4096 -or $records.Count -ge 100 -or
    @($records | Where-Object { $_ -notmatch "^\d{3} ($unicode){40}$" }).Count -gt 0 -or
    $records[-1] -ne ('100 ' + ($unicode * 40))) { throw 'UTF-8 log compaction retained an invalid record.' }

Add-Type -Path (Join-Path $root 'ProxyRelay.cs')
Add-Type -Path (Join-Path $root 'Proxy.AppConsole.cs')
$child = @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::WriteLine('ordinary application output')
foreach ($i in 1..2) {
    [Console]::Error.WriteLine('12:00:01.001 > wsl:get-state failed: Error: wsl.exe --list --verbose failed: Command failed')
    [Console]::Error.WriteLine('Windows Subsystem for Linux has not been installed.')
    [Console]::Error.WriteLine('    at async Session.<anonymous> (node:electron/js2c/browser_init:1:1)')
}
[Console]::Error.WriteLine('12:00:01.002 > wsl:get-state failed: Error: wsl.exe --list --verbose failed: Command failed')
[Console]::Error.WriteLine('Access is denied.')
[Console]::Error.WriteLine('12:00:01.003 > TLS certificate error')
'@
$info = [Diagnostics.ProcessStartInfo]::new()
$info.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$info.Arguments = '-NoProfile -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
$savedOut, $savedError = [Console]::Out, [Console]::Error
$output, $errors = [IO.StringWriter]::new(), [IO.StringWriter]::new()
$app = $null
try {
    [Console]::SetOut($output)
    [Console]::SetError($errors)
    $app = [AntigravityAppConsole]::Start($info)
    if (-not $app.WaitForExit(10000)) { $app.Kill(); throw 'Application output test timed out.' }
    $app.WaitForExit()
    if ($app.ExitCode -ne 0) { throw 'Application output test process failed.' }
} finally {
    if ($app) { $app.Dispose() }
    [Console]::SetOut($savedOut)
    [Console]::SetError($savedError)
}
if ([regex]::Matches($output.ToString(), 'WSL is not installed').Count -ne 1 -or
    $output.ToString() -notmatch 'ordinary application output' -or
    $errors.ToString() -match '12:00:01\.001' -or
    $errors.ToString() -notmatch 'Access is denied' -or
    $errors.ToString() -notmatch 'TLS certificate error') { throw 'Application output filter verification failed.' }

Write-Host 'PASS: PowerShell syntax, C# compilation, config validation, traffic units, UTF-8 bounded logs, and application output.'
