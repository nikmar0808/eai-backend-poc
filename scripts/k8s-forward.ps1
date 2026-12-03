# Opens the same addresses on this machine that the Compose stack publishes, by kubectl port-forward, so that every
# existing script (get-token.ps1, Invoke-RestMethod lines, psql through Docker) works unchanged against the cluster:
#   127.0.0.1:8081 -> java-gateway   127.0.0.1:8082 -> python-validator
#   127.0.0.1:8180 -> keycloak:8080  127.0.0.1:5432 -> postgres-db
# Each forward runs as a hidden kubectl process; their process numbers are kept in a file in %TEMP%, so -Stop can end
# exactly those. A forward follows ONE pod: when that pod is replaced, the forward stops working; run this again.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1          # (re)open all four
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1 -Stop    # close them
# The Compose stack must be stopped: it publishes the same ports.
param(
    [string]$Namespace = 'eai',
    [string]$Context = 'kind-eai',
    [switch]$Stop
)
$ErrorActionPreference = 'Continue'
$pidFile = Join-Path $env:TEMP "eai-port-forward-$Namespace.txt"
$forwards = @(
    @{ Service = 'java-gateway';     Local = 8081; Remote = 8081 },
    @{ Service = 'python-validator'; Local = 8082; Remote = 8082 },
    @{ Service = 'keycloak';         Local = 8180; Remote = 8080 },
    @{ Service = 'postgres-db';      Local = 5432; Remote = 5432 }
)

# Close forwards opened earlier by this script (always first, so that running it again replaces them).
if (Test-Path $pidFile) {
    foreach ($id in Get-Content $pidFile) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Remove-Item $pidFile
    Write-Host 'earlier port-forwards closed'
}
if ($Stop) { exit 0 }

$kubectl = (Get-Command kubectl).Source
foreach ($f in $forwards) {
    # --address 127.0.0.1: listen on IPv4 loopback only, never on the network.
    $p = Start-Process -FilePath $kubectl -PassThru -WindowStyle Hidden -ArgumentList @(
        '--context', $Context, '-n', $Namespace, 'port-forward', "service/$($f.Service)",
        "$($f.Local):$($f.Remote)", '--address', '127.0.0.1')
    Add-Content -Path $pidFile -Value $p.Id
}
Start-Sleep -Seconds 3
# Check each port by opening a TCP connection to it, as a client would.
foreach ($f in $forwards) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { $client.Connect('127.0.0.1', $f.Local); Write-Host "127.0.0.1:$($f.Local) -> $($f.Service):$($f.Remote)  open" -ForegroundColor Green }
    catch { Write-Host "127.0.0.1:$($f.Local) -> $($f.Service):$($f.Remote)  NOT open" -ForegroundColor Red }
    finally { $client.Close() }
}
