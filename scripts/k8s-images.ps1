# Builds the backend's images from their Dockerfiles and pushes them to the local registry, where the cluster pulls
# them from (Stage 0). The cluster never sees the images in Docker Desktop's own list; only the registry.
#   localhost:5001/eai-java-gateway:dev        from 01-java-ingestion-service
#   localhost:5001/eai-python-validator:dev    from 02-python-transformation-api
#   localhost:5001/eai-kafka-connect:dev       from deploy/kafka-connect (Stage 2: Strimzi's Kafka image + Debezium)
#   localhost:5001/eai-usage-service:dev       from 03-java-usage-service (Stage 3)
#   localhost:5001/eai-notification-service:dev from 04-python-notification-service (Stage 3)
# The tag "dev" is reused for every build, and the services' pods ask for the newest copy each time they start
# (imagePullPolicy: Always). The Kafka Connect pod is made by Strimzi, which uses IfNotPresent: a node that already
# holds eai-kafka-connect:dev keeps using its copy (Stage 2, Part A, A6). Stage 4 replaces all this with one tag per
# commit, as CI does on a real project.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-images.ps1
param(
    [string]$Registry = 'localhost:5001',   # a name inside image names, read by Docker's engine (Stage 0, Part A)
    [string]$Tag = 'dev'
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }

# Each line: the image's name in the registry, and the folder holding its Dockerfile.
$images = @(
    @{ Name = 'eai-java-gateway';     Folder = '01-java-ingestion-service' },
    @{ Name = 'eai-python-validator'; Folder = '02-python-transformation-api' },
    @{ Name = 'eai-kafka-connect';    Folder = 'deploy\kafka-connect' },
    @{ Name = 'eai-usage-service';    Folder = '03-java-usage-service' },
    @{ Name = 'eai-notification-service'; Folder = '04-python-notification-service' }
)
foreach ($image in $images) {
    $ref = "$Registry/$($image.Name):$Tag"
    Write-Host "== build $ref" -ForegroundColor Cyan
    # The same build Compose does, under the registry's name. Docker reuses cached layers from earlier builds.
    docker build -t $ref (Join-Path $repo $image.Folder)
    if ($LASTEXITCODE -ne 0) { Fail "docker build of $ref" }
    Write-Host "== push $ref" -ForegroundColor Cyan
    docker push $ref
    if ($LASTEXITCODE -ne 0) { Fail "docker push of $ref (is the registry running? scripts\kind-up.ps1)" }
}
# The registry's own list, through its address on this machine (127.0.0.1, not localhost).
$catalog = (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$($Registry.Split(':')[1])/v2/_catalog").Content
Write-Host "Registry now holds: $catalog" -ForegroundColor Green
