# Deploys the backend's REST part to the kind cluster, in the order Compose's depends_on used to give:
#   1. the namespace
#   2. the Secret eai-secrets from .env, and the ConfigMap keycloak-realm from keycloak/eai-realm.json
#   3. eai-config and PostgreSQL; waits until PostgreSQL is ready
#   4. the migrations Job (deleted and made again); waits until it has completed
#   5. Keycloak, python-validator and java-gateway; waits until each has rolled out
# Safe to run again: "apply" changes only what differs, and Alembic does nothing when there is nothing to migrate.
# Usage (from the repository root; the images must have been pushed with scripts\k8s-images.ps1):
#   powershell -ExecutionPolicy Bypass -File scripts\k8s-deploy.ps1
param(
    [string]$Namespace = 'eai',       # a throwaway namespace can be given for a trial; the files name none
    [string]$Context = 'kind-eai'
)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$k8s = Join-Path $repo 'deploy\k8s'
$envFile = Join-Path $repo '.env'
$kc = @('--context', $Context, '-n', $Namespace)      # every kubectl call names its cluster and namespace (Stage 0, A3)
function Fail([string]$message) { Write-Host "FAILED: $message" -ForegroundColor Red; exit 1 }
function Say([string]$message) { Write-Host "== $message" -ForegroundColor Cyan }

# ---- 1. The namespace. "create --dry-run=client -o yaml | apply" turns a create command into an apply: it makes
#      the object if missing and leaves it alone if present, so the script can run again.
Say "namespace $Namespace (context $Context)"
kubectl --context $Context create namespace $Namespace --dry-run=client -o yaml | kubectl --context $Context apply -f -
if ($LASTEXITCODE -ne 0) { Fail "no cluster for context $Context? Run scripts\kind-up.ps1 first." }

# ---- 2. Secret and realm, from their one source each. --from-env-file reads KEY=value lines and skips comments.
Say 'Secret eai-secrets from .env (values are not printed)'
if (-not (Test-Path $envFile)) { Fail ".env not found in $repo" }
kubectl @kc create secret generic eai-secrets "--from-env-file=$envFile" --dry-run=client -o yaml | kubectl @kc apply -f -
if ($LASTEXITCODE -ne 0) { Fail 'Secret eai-secrets' }
Say 'ConfigMap keycloak-realm from keycloak\eai-realm.json'
$realm = Join-Path $repo 'keycloak\eai-realm.json'
kubectl @kc create configmap keycloak-realm "--from-file=$realm" --dry-run=client -o yaml | kubectl @kc apply -f -
if ($LASTEXITCODE -ne 0) { Fail 'ConfigMap keycloak-realm' }

# ---- 3. Settings and the database first: everything else needs them.
Say 'eai-config and PostgreSQL'
kubectl @kc apply -f (Join-Path $k8s 'config.yaml') -f (Join-Path $k8s 'postgres.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of config.yaml / postgres.yaml' }
kubectl @kc rollout status statefulset/postgres-db --timeout=180s
if ($LASTEXITCODE -ne 0) { Fail 'PostgreSQL did not become ready (kubectl describe pod postgres-db-0)' }

# ---- 4. Migrations. A finished Job cannot be changed, so it is deleted and made again; --ignore-not-found makes
#      the first run quiet. "wait --for=condition=complete" returns when the Job has succeeded.
Say 'migrations Job db-migrate'
kubectl @kc delete job db-migrate --ignore-not-found
kubectl @kc apply -f (Join-Path $k8s 'db-migrate.yaml')
kubectl @kc wait --for=condition=complete job/db-migrate --timeout=240s
if ($LASTEXITCODE -ne 0) {
    kubectl @kc logs job/db-migrate --all-containers --tail=30
    Fail 'the migrations Job did not complete (its last log lines are above)'
}
kubectl @kc logs job/db-migrate -c alembic --tail=5

# ---- 5. The services. Keycloak takes longest; python-validator before the gateway, whose readiness asks it.
Say 'Keycloak, python-validator, java-gateway'
# Which of the three already run (before this apply): only those need the restart further down.
$existing = @(kubectl @kc get deployment keycloak python-validator java-gateway -o name --ignore-not-found 2>$null)
kubectl @kc apply -f (Join-Path $k8s 'keycloak.yaml') -f (Join-Path $k8s 'python-validator.yaml') -f (Join-Path $k8s 'java-gateway.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of the service files' }
# Changed Secrets or ConfigMaps (and a new image under the same "dev" tag) do not restart running pods (Overview, A6).
# So the Deployments that were already running are restarted, which makes every new pod read them again and pull the
# newest image. Stage 4's Helm chart replaces this with a checksum of the configuration.
if ($existing.Count -gt 0) { kubectl @kc rollout restart @existing }
foreach ($d in 'python-validator', 'java-gateway', 'keycloak') {
    kubectl @kc rollout status deployment/$d --timeout=300s
    if ($LASTEXITCODE -ne 0) { Fail "$d did not roll out (kubectl -n $Namespace describe pod -l app=$d)" }
}

Say 'pods'
kubectl @kc get pods -o wide
Write-Host "Deployed to namespace $Namespace. Reach it with: powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1" -ForegroundColor Green
