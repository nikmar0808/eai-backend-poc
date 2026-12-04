# Deploys the backend to the kind cluster, in the order Compose's depends_on used to give:
#   1. the namespace
#   2. the Secret eai-secrets from .env, and the ConfigMap keycloak-realm from keycloak/eai-realm.json
#   3. eai-config and PostgreSQL; waits until PostgreSQL is ready
#   4. the migrations Job (deleted and made again); waits until it has completed
#   5. Keycloak, python-validator and java-gateway; waits until each has rolled out
#   Stage 2, the event side (needs the Strimzi operator: scripts\k8s-strimzi.ps1):
#   6. Kafka and its topics; waits until the operator reports them Ready
#   7. the Job debezium-db-setup (Debezium's database user and publication); waits until it has completed
#   8. the schema registry, then the Job schema-register; waits for both
#   9. Kafka Connect and the outbox connector; waits until both are Ready
#   Stage 3, the two consumers:
#  10. usage-service's database and user (Job usage-db-setup), then usage-service; waits until it has rolled out
#  11. Debezium's rights on that database (Job debezium-usage-setup), then the second connector; waits until Ready
#  12. notification-service's database and user (Job notification-db-setup), its migrations (Job
#      notification-db-migrate), then notification-service; waits until it has rolled out
#  13. the nightly outbox clean-up (CronJob outbox-clean-up)
# Safe to run again: "apply" changes only what differs; the Jobs are made again and do nothing new.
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
# A Job cannot be changed once made: delete it, make it again from its file, wait until it completes, show its log.
function Run-Job([string]$name, [string]$file, [int]$seconds) {
    kubectl @kc delete job $name --ignore-not-found
    kubectl @kc apply -f (Join-Path $k8s $file)
    kubectl @kc wait --for=condition=complete job/$name --timeout="$($seconds)s"
    if ($LASTEXITCODE -ne 0) {
        kubectl @kc logs job/$name --all-containers --tail=30
        Fail "the Job $name did not complete (its last log lines are above)"
    }
    kubectl @kc logs job/$name --all-containers --tail=12
}
# A ConfigMap made from one file of the repository, so that Compose and the cluster run the same file. The file's name
# becomes the key, and the pod sees it as a file of that name where the ConfigMap is mounted.
function File-ConfigMap([string]$name, [string]$relativePath) {
    $file = Join-Path $repo $relativePath
    kubectl @kc create configmap $name "--from-file=$file" --dry-run=client -o yaml | kubectl @kc apply -f -
    if ($LASTEXITCODE -ne 0) { Fail "ConfigMap $name from $relativePath" }
}
# Apply one service's file, restart it if it was already running (a new image under the same tag, or changed Secrets,
# reach a running pod only through a restart: step 5), and wait until it has rolled out.
function Deploy-App([string]$name, [string]$file, [int]$seconds) {
    $before = kubectl @kc get deployment $name -o name --ignore-not-found 2>$null
    kubectl @kc apply -f (Join-Path $k8s $file)
    if ($LASTEXITCODE -ne 0) { Fail "apply of $file" }
    if ($before) { kubectl @kc rollout restart deployment/$name }
    kubectl @kc rollout status deployment/$name --timeout="$($seconds)s"
    if ($LASTEXITCODE -ne 0) { Fail "$name did not roll out (kubectl -n $Namespace describe pod -l app=$name)" }
}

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

# ---- 4. Migrations. "wait --for=condition=complete" returns when the Job has succeeded.
Say 'migrations Job db-migrate'
Run-Job 'db-migrate' 'db-migrate.yaml' 240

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

# ---- 6. Kafka. The resource kinds exist only once the Strimzi operator is installed. "wait --for=condition=Ready"
#      reads the status the operator writes into each resource: Ready means the operator has finished its work.
Say 'Kafka (Strimzi) and its topics'
kubectl --context $Context get crd kafkas.kafka.strimzi.io -o name 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Fail 'Strimzi is not installed: run scripts\k8s-strimzi.ps1 first' }
kubectl @kc apply -f (Join-Path $k8s 'kafka.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of kafka.yaml' }
kubectl @kc wait kafka/eai --for=condition=Ready --timeout=600s
if ($LASTEXITCODE -ne 0) { Fail "Kafka did not become Ready (kubectl -n $Namespace describe kafka eai; the operator log)" }
kubectl @kc apply -f (Join-Path $k8s 'kafka-topics.yaml')
kubectl @kc wait kafkatopic --all --for=condition=Ready --timeout=120s
if ($LASTEXITCODE -ne 0) { Fail "a topic did not become Ready (kubectl -n $Namespace get kafkatopic)" }

# ---- 7. Debezium's database user and publication: after the migrations (the publication names the outbox table).
Say 'ConfigMap debezium-setup-sql and the Job debezium-db-setup'
$sql = Join-Path $repo 'debezium\setup-db.sql'
kubectl @kc create configmap debezium-setup-sql "--from-file=$sql" --dry-run=client -o yaml | kubectl @kc apply -f -
Run-Job 'debezium-db-setup' 'debezium-db-setup.yaml' 120

# ---- 8. The schema registry, then the schemas. The script and schema files go into one ConfigMap; the Job lays them
#      out in the folders the script expects.
Say 'schema registry and the Job schema-register'
kubectl @kc apply -f (Join-Path $k8s 'schema-registry.yaml')
kubectl @kc rollout status deployment/schema-registry --timeout=180s
if ($LASTEXITCODE -ne 0) { Fail 'schema-registry did not roll out' }
$events = Join-Path $repo 'docs\api\events'
kubectl @kc create configmap event-schemas "--from-file=$(Join-Path $repo 'scripts\event-schemas.py')" `
    "--from-file=$(Join-Path $events 'readings-stored.schema.json')" `
    "--from-file=$(Join-Path $events 'voltage-excursion-detected.schema.json')" `
    "--from-file=$(Join-Path $events 'usage-threshold-exceeded.schema.json')" --dry-run=client -o yaml | kubectl @kc apply -f -
Run-Job 'schema-register' 'schema-register.yaml' 180

# ---- 9. Kafka Connect, then the connector. The connector can only start once the worker runs.
Say 'Kafka Connect and the outbox connector'
kubectl @kc apply -f (Join-Path $k8s 'kafka-connect.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of kafka-connect.yaml' }
kubectl @kc wait kafkaconnect/eai-connect --for=condition=Ready --timeout=600s
if ($LASTEXITCODE -ne 0) { Fail "Kafka Connect did not become Ready (kubectl -n $Namespace describe kafkaconnect eai-connect)" }
kubectl @kc wait kafkaconnector/outbox-connector --for=condition=Ready --timeout=180s
if ($LASTEXITCODE -ne 0) { Fail "the connector did not become Ready (kubectl -n $Namespace describe kafkaconnector outbox-connector)" }

# ---- 10. usage-service. Its database and user first (as the administrator); Flyway, inside usage-service, then
#      creates its tables, its outbox included, when the service starts.
Say 'usage-service: its database (Job usage-db-setup), then the service'
File-ConfigMap 'usage-db-sql' '03-java-usage-service\setup\create-database.sql'
Run-Job 'usage-db-setup' 'usage-db-setup.yaml' 120
Deploy-App 'usage-service' 'usage-service.yaml' 300

# ---- 11. The second connector. Its Job needs usage-service's outbox table (step 10) and the role debezium (step 7).
Say 'Debezium on usage-service''s database (Job debezium-usage-setup), then the usage outbox connector'
File-ConfigMap 'debezium-usage-sql' 'debezium\setup-usage-db.sql'
Run-Job 'debezium-usage-setup' 'debezium-usage-setup.yaml' 120
kubectl @kc apply -f (Join-Path $k8s 'usage-outbox-connector.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of usage-outbox-connector.yaml' }
kubectl @kc wait kafkaconnector/usage-outbox-connector --for=condition=Ready --timeout=180s
if ($LASTEXITCODE -ne 0) { Fail "the usage connector did not become Ready (kubectl -n $Namespace describe kafkaconnector usage-outbox-connector)" }

# ---- 12. notification-service: database and user, migrations (Alembic, from the service's own image), the service.
Say 'notification-service: its database (Job notification-db-setup), migrations (Job notification-db-migrate), the service'
File-ConfigMap 'notification-db-sql' '04-python-notification-service\setup\create-database.sql'
Run-Job 'notification-db-setup' 'notification-db-setup.yaml' 120
Run-Job 'notification-db-migrate' 'notification-db-migrate.yaml' 180
Deploy-App 'notification-service' 'notification-service.yaml' 180

# ---- 13. The outbox clean-up, on a schedule. Applying a CronJob runs nothing now; Kubernetes starts a Job from it
#      at the scheduled time.
Say 'CronJob outbox-clean-up'
File-ConfigMap 'outbox-clean-up-sql' 'scripts\outbox-clean-up.sql'
kubectl @kc apply -f (Join-Path $k8s 'outbox-clean-up.yaml')
if ($LASTEXITCODE -ne 0) { Fail 'apply of outbox-clean-up.yaml' }

Say 'what runs'
kubectl @kc get kafka,kafkanodepool,kafkatopic,kafkaconnect,kafkaconnector
kubectl @kc get cronjobs
kubectl @kc get pods -o wide
Write-Host "Deployed to namespace $Namespace. Reach it with: powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1" -ForegroundColor Green
