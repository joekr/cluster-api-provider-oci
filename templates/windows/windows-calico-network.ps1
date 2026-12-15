param([switch]$CheckReady, [string]$AdapterName, [object]$Overlay, [object]$Vnic,
    [switch]$GetInstance, [switch]$DiscoverVnic)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Get-OciMetadata([string]$Resource) {
    $headers = @{Authorization = 'Bearer Oracle'}
    for ($attempt = 0; ; $attempt++) {
        try {
            return Invoke-RestMethod -UseBasicParsing -TimeoutSec 5 -Headers $headers -Uri "http://169.254.169.254/opc/v2/$Resource/"
        } catch {
            $status = [int]$_.Exception.Response.StatusCode
            if ($attempt -eq 3 -or ($status -notin @(0, 404, 429) -and ($status -lt 500 -or $status -ge 600))) { throw }
            Start-Sleep -Seconds 2
        }
    }
}

if ($GetInstance) {
    Get-OciMetadata 'instance'
    return
}

if ($DiscoverVnic) {
    # OCI's first-boot setup can disable the second VNIC, then removes this helper during cleanup.
    $ociSetupHelper = Join-Path $env:windir 'Panther\Specialize-Helper.ps1'
    for ($attempt = 0; $attempt -lt 180; $attempt++) {
        if (Test-Path -LiteralPath $ociSetupHelper) {
            if ($attempt -eq 0) { Write-Host 'Waiting for OCI Windows setup to finish' }
        } else {
            # The route to IMDS identifies the primary even when both VNICs use physical NIC 0.
            $source = @(Find-NetRoute -RemoteIPAddress '169.254.169.254' | Where-Object IPAddress)
            $vnics = Get-OciMetadata 'vnics'
            if ($source.Count -ne 1 -or @($vnics | Where-Object privateIp -eq $source[0].IPAddress).Count -ne 1) {
                throw 'Could not identify the OCI primary VNIC from the IMDS route'
            }
            $secondary = @($vnics | Where-Object privateIp -ne $source[0].IPAddress)
            if ($secondary.Count -gt 1) { throw 'Windows Calico bootstrap expects exactly one secondary VNIC' }
            if ($secondary.Count -eq 1) {
                $mac = $secondary[0].macAddr -replace '[:-]', ''
                $adapters = @(Get-NetAdapter -IncludeHidden | Where-Object { ($_.MacAddress -replace '[:-]', '') -eq $mac })
                if ($adapters.Count -gt 1) { $adapters = @($adapters | Where-Object HardwareInterface) }
                if ($adapters.Count -eq 1) { return @{Vnic = $secondary[0]; Adapter = $adapters[0]} }
            }
        }
        Start-Sleep -Seconds 5
    }
    if (Test-Path -LiteralPath $ociSetupHelper) { throw 'OCI Windows setup did not finish' }
    throw 'The secondary OCI VNIC did not appear in Windows'
}

$networkFile = Join-Path $PSScriptRoot 'secondary-network.json'
$peerCidrs = @('${WINDOWS_CALICO_VXLAN_PEER_CIDRS:=10.0.0.0/29,10.0.64.0/20}' -split ',' | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
if (!$CheckReady) {
    if (!$Vnic.virtualRouterIp -or !$Vnic.subnetCidrBlock) { throw 'OCI IMDS did not provide the secondary VNIC routing details' }
    $network = $Vnic | Select-Object privateIp, subnetCidrBlock, virtualRouterIp | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($networkFile, $network)
    if ($peerCidrs | Where-Object { $_ -notmatch '^(?:\d{1,3}\.){3}\d{1,3}/(?:[1-9]|[12]\d|3[0-2])$' }) {
        throw 'WINDOWS_CALICO_VXLAN_PEER_CIDRS must contain IPv4 subnet CIDRs'
    }
    $rule = 'CAPOCI-Calico-VXLAN'
    $sources = @($peerCidrs + $Vnic.subnetCidrBlock | Sort-Object -Unique)
    $existing = Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue
    if ($existing) {
        $existing | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress $sources | Out-Null
    } else {
        New-NetFirewallRule -Name $rule -DisplayName 'CAPOCI Calico VXLAN' -Direction Inbound -Action Allow `
            -Protocol UDP -LocalPort 4789 -RemoteAddress $sources | Out-Null
    }
    return
}

$endpoint = @(Get-HnsEndpoint | Where-Object { $_.Name -eq 'Calico_ep' -and $_.VirtualNetworkName -eq 'Calico' })
if ($endpoint.Count -ne 1) { exit 1 }
$Vnic = [IO.File]::ReadAllText($networkFile) | ConvertFrom-Json
$address = @(Get-NetIPAddress -IPAddress $Vnic.privateIp -AddressFamily IPv4 -AddressState Preferred -ErrorAction SilentlyContinue |
    Where-Object InterfaceAlias -eq "vEthernet ($AdapterName)")
if ($address.Count -ne 1 -or !($Overlay.Policies | Where-Object Type -eq 'HostRoute')) { exit 1 }
$podBlocks = @($Overlay.Subnets | ForEach-Object AddressPrefix | Where-Object { $_ -match '^\d{1,3}(?:\.\d{1,3}){3}/\d{1,2}$' })
if (!$podBlocks.Count) { exit 1 }

# HNS rebuilds the adapter and drops its active routes on reboot.
$prefixes = @($peerCidrs | Where-Object { $_ -ne $Vnic.subnetCidrBlock }) + $podBlocks
foreach ($prefix in ($prefixes | Sort-Object -Unique)) {
    $route = @{
        PolicyStore = 'ActiveStore'
        DestinationPrefix = $prefix
        InterfaceIndex = $address[0].InterfaceIndex
        NextHop = $Vnic.virtualRouterIp
    }
    if (!(Get-NetRoute @route -ErrorAction SilentlyContinue)) {
        # Another CNI ADD may install the same route concurrently.
        New-NetRoute @route -RouteMetric 1 -ErrorAction SilentlyContinue | Out-Null
        if (!(Get-NetRoute @route -ErrorAction SilentlyContinue)) { throw "Could not restore route $prefix through $($Vnic.virtualRouterIp)" }
    }
}
exit 0
