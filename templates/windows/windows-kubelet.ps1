param([switch]$WaitForContainerd, [switch]$StartKubelet)

$ErrorActionPreference = 'Stop'

function Wait-Containerd {
    $ctr = Join-Path $env:ProgramFiles 'containerd\ctr.exe'
    if (!(Test-Path -LiteralPath $ctr)) { throw "Containerd CLI not found at $ctr" }
    if ((Get-Service containerd).Status -eq 'Stopped') { Start-Service containerd }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    # Containerd reports Service Running before its gRPC server is listening.
    $ErrorActionPreference = 'Continue'
    do {
        & $ctr --address '\\.\pipe\containerd-containerd' --connect-timeout 2s --timeout 2s version *> $null
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 1
    } while ($timer.Elapsed.TotalSeconds -lt 90)
    throw 'Containerd did not respond on its named pipe within 90 seconds'
}

if ($WaitForContainerd -or $StartKubelet) {
    Wait-Containerd
    if ($StartKubelet) { Start-Service kubelet }
    return
}

$headers = @{Authorization = 'Bearer Oracle'}
$instance = Invoke-RestMethod -UseBasicParsing -TimeoutSec 5 -Headers $headers -Uri 'http://169.254.169.254/opc/v2/instance/'
$name = $instance.displayName
$id = $instance.id
if ($name.Length -gt 253 -or $name -cnotmatch '^[a-z0-9](?:[-a-z0-9]*[a-z0-9])?(?:\.[a-z0-9](?:[-a-z0-9]*[a-z0-9])?)*$' -or
    $id -cnotmatch '^ocid1\.instance\.[a-z0-9-]+\.[a-z0-9-]+\.[a-z0-9]+$') {
    throw 'OCI metadata did not provide a valid CAPOCI node name and instance ID'
}

$join = Join-Path $env:SystemDrive 'run\kubeadm\kubeadm-join-config.yaml'
$config = [IO.File]::ReadAllText($join)
if (!$config.Contains('capoci-windows-node-name') -or !$config.Contains('oci://capoci-windows-instance-id')) {
    throw 'The kubeadm join config is missing CAPOCI node identity placeholders'
}
$config = $config.Replace('capoci-windows-node-name', $name).Replace('oci://capoci-windows-instance-id', "oci://$id")
[IO.File]::WriteAllText($join, $config)

Stop-Service kubelet -Force
$kubelet = Get-CimInstance -ClassName Win32_Service -Filter "Name='kubelet'"
if ($kubelet.PathName -match '(?i)kubelet\.exe"?\s+--windows-service') {
    # The native image-builder service does not read kubeadm-flags.env.
    $command = $kubelet.PathName -replace '\s+--(?:hostname-override|provider-id|cloud-provider|v|windows-priorityclass)=(?:"[^"]*"|\S+)', ''
    $command += " --hostname-override=$name --cloud-provider=external --provider-id=oci://$id --v=2 --windows-priorityclass=ABOVE_NORMAL_PRIORITY_CLASS"
    $change = Invoke-CimMethod -InputObject $kubelet -MethodName Change -Arguments @{PathName = $command}
    $updated = Get-CimInstance -ClassName Win32_Service -Filter "Name='kubelet'"
    if ($change.ReturnValue -ne 0 -or $updated.PathName -ne $command) {
        throw "Could not persist the kubelet service flags ($($change.ReturnValue))"
    }
}
$arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -StartKubelet'
$action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'CAPOCI Start Kubelet' -Action $action -Trigger $trigger -Settings $settings -User SYSTEM -RunLevel Highest -Force | Out-Null
Set-Service kubelet -StartupType Manual
Write-Output "CAPOCI configured kubelet identity for $name"
