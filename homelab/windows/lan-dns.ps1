#Requires -Version 5.1
<#
.SYNOPSIS
  Let the home Wi-Fi/LAN (and nothing beyond it) query the lab's DNS server:
  UDP and TCP 5300 (-Port), answered by CoreDNS in WSL (zone lab.internal only).
.DESCRIPTION
  Run FROM THE MAC over SSH: homelab/mac/lan-dns.sh copies this file over and
  runs it, like lan-ingress.ps1, whose two-firewall model this repeats:

    1. Windows Defender Firewall:    Homelab-LAN-DNS-In(-TCP)    UDP+TCP -Port from the LAN subnet, Private profile
    2. Hyper-V firewall (into WSL):  Homelab-LAN-DNS-HyperV-In(-TCP) same, for the WSL VMCreatorId

  Why 5300 and not 53: with mirrored networking Windows never delivers inbound port-53
  traffic to the WSL distro (it is dropped at the transport layer, whatever the allow
  rules say; the same rules deliver 5300). macOS resolvers take a port, so Macs say
  `port 5300` (homelab/mac/dns-setup.sh). Nothing on Windows may listen on the port. This script CHECKS for that (Internet Connection Sharing /
  SharedAccess and the "Mobile hotspot" service bind 53 on 192.168.137.1 when sharing
  is on; the DNS Client does not listen). It only warns: it does not stop services.

  Idempotent (the rules are removed and recreated identically). Does NOT touch the
  other lab rules, the Hyper-V default action or WSL; -Uninstall removes exactly the
  four rules above (UDP + TCP twins). Never opens anything on Public or Domain networks.
.PARAMETER AllowFrom
  Who may query, as a CIDR. Default: this PC's own LAN subnet (as lan-ingress.ps1).
.PARAMETER Port
  UDP+TCP port CoreDNS listens on (homelab_dns_port / HOMELAB_DNS_PORT in lan.env). Default 5300.
.PARAMETER Uninstall
  Remove the two rules this script added.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\lan-dns.ps1
#>
[CmdletBinding()]
param(
  [string]  $AllowFrom,
  [int]     $Port = 5300,
  [switch]  $Uninstall
)
$ErrorActionPreference = 'Stop'
$HostRule   = 'Homelab-LAN-DNS-In'
$HvRule     = 'Homelab-LAN-DNS-HyperV-In'
$WslCreator = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'   # WSL's VMCreatorId, from Microsoft Learn

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "    ok  $m" -ForegroundColor Green }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Run this in an elevated PowerShell (over SSH as an administrator is fine).'
}

if ($Uninstall) {
  Step 'Removing what lan-dns.ps1 added'
  foreach ($n in $HostRule, "$HostRule-TCP") { Get-NetFirewallRule -Name $n -ErrorAction SilentlyContinue | Remove-NetFirewallRule }
  foreach ($n in $HvRule, "$HvRule-TCP") { Get-NetFirewallHyperVRule -Name $n -ErrorAction SilentlyContinue | Remove-NetFirewallHyperVRule }
  Ok "$HostRule(-TCP) and $HvRule(-TCP) removed (every other rule and WSL are untouched)"
  return
}

$route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
if (-not $route) { throw 'No default route: connect this PC to your network (Wi-Fi or cable) first.' }
$LanIf = $route.InterfaceIndex
if (-not $AllowFrom) {
  $ip = Get-NetIPAddress -InterfaceIndex $LanIf -AddressFamily IPv4 | Select-Object -First 1
  $bytes = ([Net.IPAddress]$ip.IPAddress).GetAddressBytes(); [array]::Reverse($bytes)
  $mask  = [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $ip.PrefixLength))
  $net   = [BitConverter]::GetBytes([BitConverter]::ToUInt32($bytes, 0) -band $mask); [array]::Reverse($net)
  $AllowFrom = "$([Net.IPAddress]::new($net))/$($ip.PrefixLength)"
}
if ($Port -lt 1 -or $Port -gt 65535) { throw "Not a port: $Port" }
if ($AllowFrom -notmatch '^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$') { throw "-AllowFrom must be a CIDR such as 192.168.0.0/24 (got '$AllowFrom')." }
if ([int]($AllowFrom.Split('/')[1]) -lt 16) { throw "-AllowFrom $AllowFrom is wider than a home network. Refusing; pass something like /24." }

# Windows must not hold 53 itself (ICS / SharedAccess would, on its own 192.168.137.1).
$udp = @(Get-NetUDPEndpoint -LocalPort $Port -ErrorAction SilentlyContinue)
$tcp = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
$busy = @($udp) + @($tcp)
if ($busy.Count -gt 0) {
  $who = ($busy | ForEach-Object { "$($_.LocalAddress):$Port pid $($_.OwningProcess) ($((Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName))" }) -join ', '
  Write-Warning "Windows already listens on ${Port}: $who. CoreDNS binds the PC's LAN address; a wildcard or LAN-address listener here would clash with it."
} else {
  Ok "nothing on Windows listens on port $Port"
}
$ics = Get-Service SharedAccess -ErrorAction SilentlyContinue
if ($ics -and $ics.Status -eq 'Running') {
  Write-Host "    note: SharedAccess (ICS) is running but holds no listener on $Port (checked; it is not what blocks 53); if Mobile hotspot or ICS sharing is turned on it will bind 53 on 192.168.137.1 only (a different address, no clash)." -ForegroundColor Yellow
}

Step "Defender Firewall: UDP+TCP $Port from $AllowFrom, Private networks only"
foreach ($n in $HostRule, "$HostRule-TCP") { Get-NetFirewallRule -Name $n -ErrorAction SilentlyContinue | Remove-NetFirewallRule }
New-NetFirewallRule -Name $HostRule -DisplayName 'Homelab LAN DNS (LAN only)' `
  -Direction Inbound -Protocol UDP -LocalPort $Port -Action Allow -RemoteAddress $AllowFrom -Profile Private | Out-Null
# A rule has one protocol: the TCP twin (large answers / truncation fallback) shares the Name prefix (-TCP).
New-NetFirewallRule -Name "$HostRule-TCP" -DisplayName 'Homelab LAN DNS TCP (LAN only)' `
  -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -RemoteAddress $AllowFrom -Profile Private | Out-Null
$netProfile = Get-NetConnectionProfile -InterfaceIndex $LanIf
if ($netProfile.NetworkCategory -ne 'Private') {
  Write-Warning "Network '$($netProfile.Name)' is $($netProfile.NetworkCategory), not Private: the rules will not apply to it."
}
Ok "rules $HostRule, $HostRule-TCP"

Step "Hyper-V firewall (WSL $WslCreator): UDP+TCP $Port, same subnet, Private profile"
Get-NetFirewallHyperVRule -Name $HvRule -ErrorAction SilentlyContinue | Remove-NetFirewallHyperVRule
Get-NetFirewallHyperVRule -Name "$HvRule-TCP" -ErrorAction SilentlyContinue | Remove-NetFirewallHyperVRule
New-NetFirewallHyperVRule -Name $HvRule -DisplayName 'Homelab LAN DNS into WSL (LAN only)' `
  -Direction Inbound -VMCreatorId $WslCreator -Protocol UDP -LocalPorts $Port `
  -RemoteAddresses $AllowFrom -Action Allow -Profiles Private | Out-Null
New-NetFirewallHyperVRule -Name "$HvRule-TCP" -DisplayName 'Homelab LAN DNS TCP into WSL (LAN only)' `
  -Direction Inbound -VMCreatorId $WslCreator -Protocol TCP -LocalPorts $Port `
  -RemoteAddresses $AllowFrom -Action Allow -Profiles Private | Out-Null
Ok "rules $HvRule, $HvRule-TCP"

Step 'checks'
Get-NetFirewallRule -Name "$HostRule*" | ForEach-Object {
  $pf = $_ | Get-NetFirewallPortFilter; $af = $_ | Get-NetFirewallAddressFilter
  Write-Host "    $($_.Name): enabled=$($_.Enabled) profile=$($_.Profile) $($pf.Protocol) $($pf.LocalPort) from $($af.RemoteAddress)"
}
Get-NetFirewallHyperVRule -Name "$HvRule*" | ForEach-Object {
  Write-Host "    $($_.Name): enabled=$($_.Enabled) profiles=$($_.Profiles) $($_.Protocol) $($_.LocalPorts) from $($_.RemoteAddresses)"
}
Write-Host "`nCoreDNS is roles/homelab (--tags dns); homelab/mac/lan-dns.sh runs both halves." -ForegroundColor Cyan
