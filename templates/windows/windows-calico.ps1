param([switch]$CheckReady, [switch]$WaitReady)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$adapterName = 'Ethernet 2'
$gateDir = Join-Path $env:ProgramData 'CAPOCI\Calico'
$addressFile = Join-Path $gateDir 'secondary-ip'

function Test-CalicoReady {
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('G')
    $calicoBoot = (Get-ItemProperty 'HKLM:\Software\Tigera\Calico' -Name LastBootTime -ErrorAction SilentlyContinue).LastBootTime
    if ($calicoBoot -ne $boot) { return $false }

    $address = [IO.File]::ReadAllText($addressFile)
    $networks = Get-HnsNetwork
    $external = @($networks | Where-Object {
        $_.Name -eq 'External' -and $_.NetworkAdapterName -eq $adapterName -and $_.ManagementIP -eq $address
    })
    $overlay = @($networks | Where-Object {
        $_.Name -eq 'Calico' -and $_.Type -eq 'Overlay' -and $_.ManagementIP -eq $address
    })
    if ($external.Count -ne 1 -or $overlay.Count -ne 1) { return $false }
    $null = & (Join-Path $gateDir 'windows-calico-network.ps1') -CheckReady -AdapterName $adapterName -Overlay $overlay[0]
    return ($LASTEXITCODE -eq 0)
}

if ($WaitReady -or $CheckReady) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (Test-CalicoReady) { exit 0 }
        if (!$WaitReady) { exit 1 }
        Start-Sleep -Seconds 2
    } while ($timer.Elapsed.TotalSeconds -lt 90)
    exit 1
}

# The route to IMDS identifies the primary even when both VNICs use physical NIC 0.
$headers = @{Authorization = 'Bearer Oracle'}
# OCI's first-boot setup can disable the second VNIC, then removes this helper during cleanup.
$ociSetupHelper = Join-Path $env:windir 'Panther\Specialize-Helper.ps1'
for ($attempt = 0; $attempt -lt 180; $attempt++) {
    if (Test-Path -LiteralPath $ociSetupHelper) {
        if ($attempt -eq 0) { Write-Output 'Waiting for OCI Windows setup to finish' }
        Start-Sleep -Seconds 5
        continue
    }
    $source = @(Find-NetRoute -RemoteIPAddress '169.254.169.254' | Where-Object IPAddress)
    $vnics = Invoke-RestMethod -UseBasicParsing -TimeoutSec 5 -Headers $headers -Uri 'http://169.254.169.254/opc/v2/vnics/'
    if ($source.Count -ne 1 -or @($vnics | Where-Object privateIp -eq $source[0].IPAddress).Count -ne 1) {
        throw 'Could not identify the OCI primary VNIC from the IMDS route'
    }
    $secondary = @($vnics | Where-Object privateIp -ne $source[0].IPAddress)
    if ($secondary.Count -gt 1) { throw 'Windows Calico bootstrap expects exactly one secondary VNIC' }
    if ($secondary.Count -eq 1) {
        $mac = $secondary[0].macAddr -replace '[:-]', ''
        $adapters = @(Get-NetAdapter -IncludeHidden | Where-Object { ($_.MacAddress -replace '[:-]', '') -eq $mac })
        if ($adapters.Count -gt 1) { $adapters = @($adapters | Where-Object HardwareInterface) }
        if ($adapters.Count -eq 1) { break }
    }
    Start-Sleep -Seconds 5
}
if (Test-Path -LiteralPath $ociSetupHelper) { throw 'OCI Windows setup did not finish' }
if ($secondary.Count -ne 1 -or $adapters.Count -ne 1) { throw 'The secondary OCI VNIC did not appear in Windows' }
$vnic = $secondary[0]
$adapter = $adapters[0]
if ($adapter.Status -in @('Disabled', 'Not Present')) {
    $device = @(Get-PnpDevice -PresentOnly -Class Net | Where-Object FriendlyName -eq $adapter.InterfaceDescription)
    if ($device.Count -ne 1 -or $device[0].Problem -ne 'CM_PROB_DISABLED') {
        throw "Cannot enable secondary adapter $($adapter.InterfaceDescription)"
    }
    Enable-PnpDevice -InstanceId $device[0].InstanceId -Confirm:$false
}
if ($adapter.Name -ne $adapterName) {
    Rename-NetAdapter -Name $adapter.Name -NewName $adapterName
}

$assigned = @(Get-NetIPAddress -IPAddress $vnic.privateIp -ErrorAction SilentlyContinue)
if ($assigned.Count -eq 0) {
    $prefix = [int]($vnic.subnetCidrBlock.Split('/')[1])
    Set-NetIPInterface -InterfaceAlias $adapterName -AddressFamily IPv4 -Dhcp Disabled
    New-NetIPAddress -InterfaceAlias $adapterName -IPAddress $vnic.privateIp -PrefixLength $prefix | Out-Null
} elseif ($assigned.Count -ne 1 -or $assigned[0].InterfaceAlias -notin @($adapterName, "vEthernet ($adapterName)")) {
    throw "Secondary IP $($vnic.privateIp) is assigned to an unexpected adapter"
}
for ($attempt = 0; $attempt -lt 15; $attempt++) {
    $preferred = Get-NetIPAddress -IPAddress $vnic.privateIp -AddressState Preferred -ErrorAction SilentlyContinue
    if ($preferred) { break }
    Start-Sleep -Seconds 2
}
if (!$preferred) { throw "Secondary IP $($vnic.privateIp) is unavailable" }

$gateBin = Join-Path $gateDir 'bin'
New-Item -ItemType Directory -Path $gateBin -Force | Out-Null
& icacls.exe $gateDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /T | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not secure the Calico startup gate directory' }
Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $gateDir 'windows-calico.ps1') -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'windows-calico-network.ps1') -Destination $gateDir -Force
[IO.File]::WriteAllText($addressFile, $vnic.privateIp)
& (Join-Path $gateDir 'windows-calico-network.ps1') -Vnic $vnic

# Compile a small console shim with Windows PowerShell. The operator owns the real CNI binary.
$shim = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading.Tasks;

internal static class CalicoStartupGate
{
    private static int Retry()
    {
        Console.WriteLine("{\"code\":11,\"msg\":\"CAPOCI Calico network is not ready for this Windows boot\"}");
        return 1;
    }

    public static int Main()
    {
        string shimDirectory = AppDomain.CurrentDomain.BaseDirectory;
        if (Environment.GetEnvironmentVariable("CNI_COMMAND") == "ADD")
        {
            string script = Path.Combine(Path.GetDirectoryName(shimDirectory.TrimEnd('\\')), "windows-calico.ps1");
            string powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            var check = new ProcessStartInfo(powershell, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -WaitReady");
            check.UseShellExecute = false;
            check.RedirectStandardOutput = true;
            check.RedirectStandardError = true;
            using (var process = Process.Start(check))
            {
                var output = process.StandardOutput.ReadToEndAsync();
                var errors = process.StandardError.BaseStream.CopyToAsync(Console.OpenStandardError());
                if (!process.WaitForExit(95000))
                {
                    process.Kill();
                    return Retry();
                }
                Task.WaitAll(output, errors);
                if (process.ExitCode != 0) return Retry();
            }
        }

        foreach (string directory in (Environment.GetEnvironmentVariable("CNI_PATH") ?? "").Split(Path.PathSeparator))
        {
            if (!Path.IsPathRooted(directory)) continue;
            if (String.Equals(Path.GetFullPath(directory).TrimEnd('\\', '/'), shimDirectory.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase)) continue;
            string realPlugin = Path.Combine(directory, "calico.exe");
            if (!File.Exists(realPlugin)) continue;
            var start = new ProcessStartInfo(realPlugin);
            start.UseShellExecute = false;
            start.RedirectStandardInput = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            using (var plugin = Process.Start(start))
            {
                var output = plugin.StandardOutput.BaseStream.CopyToAsync(Console.OpenStandardOutput());
                var errors = plugin.StandardError.BaseStream.CopyToAsync(Console.OpenStandardError());
                using (var input = plugin.StandardInput.BaseStream)
                    Console.OpenStandardInput().CopyTo(input);
                Task.WaitAll(output, errors);
                plugin.WaitForExit();
                return plugin.ExitCode;
            }
        }
        Console.WriteLine("{\"code\":11,\"msg\":\"CAPOCI could not find the operator-installed Calico CNI binary\"}");
        return 1;
    }
}
'@
$gateExe = Join-Path $gateBin 'calico.exe'
if (!(Test-Path -LiteralPath $gateExe)) {
    Add-Type -TypeDefinition $shim -Language CSharp -OutputAssembly $gateExe -OutputType ConsoleApplication
}

$containerd = Join-Path $env:ProgramFiles 'containerd\containerd.exe'
$config = Join-Path $env:ProgramFiles 'containerd\config.toml'
$contents = [IO.File]::ReadAllText($config)
$criCni = [regex]'(?ms)^[ \t]*\[plugins\.[''"]io\.containerd\.cri\.v1\.runtime[''"]\.cni\][^\r\n]*\r?\n.*?(?=^[ \t]*\[|\z)'
$section = $criCni.Match($contents)
$pattern = '(?m)^(?<indent>[ \t]*)bin_dir(?:s[ \t]*=[ \t]*\[(?<dirs>[^\r\n]+)\]|[ \t]*=[ \t]*(?<dirs>"[^"\r\n]+"|''[^''\r\n]+''))[ \t]*(?=\r?$)'
$dirs = [regex]::Match($section.Value, $pattern)
if (!$dirs.Success) { throw 'Missing CRI CNI bin_dir or single-line bin_dirs' }

$path = $gateBin.Replace('\', '/')
if (!$dirs.Groups['dirs'].Value.TrimStart().StartsWith("'$path',")) {
    if ((Get-Service kubelet).Status -eq 'Running') { throw 'Install the Windows Calico startup gate before kubeadm joins the node' }
    $newLine = $dirs.Groups['indent'].Value + "bin_dirs = ['$path', " + $dirs.Groups['dirs'].Value + ']'
    $offset = $section.Index + $dirs.Index
    $updated = $contents.Remove($offset, $dirs.Length).Insert($offset, $newLine)
    $pending = "$config.capoci-pending"
    [IO.File]::WriteAllText($pending, $updated)
    $dump = & $containerd --config $pending config dump
    if ($LASTEXITCODE -ne 0 -or !($dump -match '^\s*bin_dirs\s*=')) { throw 'containerd must support bin_dirs' }
    $backup = "$config.capoci-original"
    [IO.File]::Replace($pending, $config, $backup)
    try {
        Restart-Service containerd
    } catch {
        Copy-Item -LiteralPath $backup -Destination $config -Force
        Start-Service containerd
        throw
    }
}
Write-Output "CAPOCI configured $adapterName ($($vnic.privateIp)) and installed the Calico startup gate"
