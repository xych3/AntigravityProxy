param(
    [Parameter(Mandatory = $true)][ValidateSet('Check','Install','Remove')][string]$Mode,
    [string]$ConfigFile,
    [string]$AppExe,
    [string]$UpdaterExe
)

$ErrorActionPreference = 'Stop'
$group = 'AntigravityProxy Direct Egress'
# Retain localhost for the local relay and Electron-to-language-server RPC.
$remote = '0.0.0.0-126.255.255.255','128.0.0.0-255.255.255.255','::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Installing or removing the Antigravity firewall rules requires administrator approval.'
    }
}

if ($Mode -eq 'Remove') {
    Assert-Administrator
    Get-NetFirewallRule -PolicyStore PersistentStore -Group $group -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule
    return
}

. (Join-Path $PSScriptRoot 'Proxy.Support.ps1')
if (-not $AppExe) { $AppExe = (Read-ProxyConfig (Resolve-ProxyConfigPath $ConfigFile)).AppExe }
if (-not $UpdaterExe) { $UpdaterExe = Join-Path $env:LOCALAPPDATA 'antigravity-updater\installer.exe' }
Assert-AppInstallation $AppExe
$paths = @(Get-ChildItem -LiteralPath (Split-Path -Parent $AppExe) -Filter '*.exe' -File -Recurse |
    Select-Object -ExpandProperty FullName) + $UpdaterExe
$profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
if ($profiles.Count -ne 3 -or ($profiles | Where-Object { $_.Enabled -ne 'True' -or $_.AllowLocalFirewallRules -eq 'False' })) {
    throw 'Windows Firewall must be enabled and accept local rules for all three profiles.'
}

if ($Mode -eq 'Install') { Assert-Administrator }
$sha = [Security.Cryptography.SHA256]::Create()
try {
    foreach ($path in $paths) {
        $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($path.ToLowerInvariant()))
        $name = 'AntigravityProxy-' + [BitConverter]::ToString($hash, 0, 12).Replace('-', '')
        if ($Mode -eq 'Install') {
            $rule = Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction SilentlyContinue
            $display = "Antigravity proxy only ($([IO.Path]::GetFileName($path)))"
            $arguments = @{
                Name = $name; PolicyStore = 'PersistentStore'
                Profile = 'Any'; Direction = 'Outbound'; Action = 'Block'; Enabled = 'True'
                Program = $path; LocalAddress = 'Any'; RemoteAddress = $remote; Protocol = 'Any'
                LocalPort = 'Any'; RemotePort = 'Any'; InterfaceAlias = 'Any'; InterfaceType = 'Any'; Service = 'Any'
            }
            if ($rule) {
                if ($rule.Group -ne $group) { throw "An unrelated Windows Firewall rule already uses the name $name." }
                Set-NetFirewallRule @arguments -NewDisplayName $display | Out-Null
            } else {
                New-NetFirewallRule @arguments -DisplayName $display -Group $group | Out-Null
            }
        }

        $active = Get-NetFirewallRule -PolicyStore ActiveStore -Name $name -ErrorAction SilentlyContinue
        if (-not $active -or $active.Enabled -ne 'True' -or $active.Action -ne 'Block' -or
            $active.Direction -ne 'Outbound' -or $active.Profile -ne 'Any' -or $active.Group -ne $group) {
            throw "Active outbound firewall rule missing or disabled for $path"
        }
        $program = ($active | Get-NetFirewallApplicationFilter).Program
        $addresses = $active | Get-NetFirewallAddressFilter
        $ports = $active | Get-NetFirewallPortFilter
        if ($program -ne $path -or (Compare-Object $remote @($addresses.RemoteAddress)) -or
            $addresses.LocalAddress -ne 'Any' -or $ports.Protocol -ne 'Any' -or
            $ports.LocalPort -ne 'Any' -or $ports.RemotePort -ne 'Any' -or
            ($active | Get-NetFirewallInterfaceFilter).InterfaceAlias -ne 'Any' -or
            ($active | Get-NetFirewallInterfaceTypeFilter).InterfaceType -ne 'Any' -or
            ($active | Get-NetFirewallServiceFilter).Service -ne 'Any') {
            throw "Unexpected firewall rule filters for $path"
        }
    }
} finally { $sha.Dispose() }
