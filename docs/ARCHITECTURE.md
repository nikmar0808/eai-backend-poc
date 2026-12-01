# Architecture

How this backend is built, and why. The diagrams follow the C4 model: each one zooms in one level from the one before.
Decisions are recorded in [`adr/`](adr/README.md), and the APIs' and events' exact rules in [`api/README.md`](api/README.md).
This document does not repeat them.

## 1. What the system does

A utility's systems send batches of smart-meter readings. The backend checks each batch, stores each reading once, and
answers with a summary. It also serves the latest readings of a meter.

Every batch that stored something is then announced as an event. Two further services react to those events on their
own, without the request waiting for them:
- `usage-service` keeps each meter's consumption per day and, when a meter's day first reaches a threshold, announces
  that as an event of its own;
- `notification-service` turns voltage excursions and threshold crossings into notices for a grid zone's duty desk or
  for customer care.

It is a proof of concept, run locally with Docker Compose. Nothing is deployed from this repository. Section 11 says
what a production system would change.

## 2. The system and its surroundings (C4 level 1: context)

```mermaid
flowchart TB
  Client["Client program<br/>[a utility's meter-data system]<br/>sends batches of readings"]
  Reader["Reading client<br/>[another program]<br/>asks for a meter's latest readings"]
  System["Smart-meter ingestion backend<br/>[the system described here]<br/>validates, stores, announces, reacts"]
  IdP["Identity provider<br/>[Keycloak]<br/>issues access tokens"]
  People["Duty desks and customer care<br/>[people]<br/>would receive the notices"]

  Client -->|"sends readings, with a token"| System
  Reader -->|"asks for readings, with the shared token"| System
  Client -->|"asks for a token"| IdP
  System -.->|"fetches public keys, to check tokens"| IdP
  System -.->|"notices: recorded, not sent"| People
```

Callers are programs, not people, so there is no login page and no user interface. The notices are stored with their
recipient and text; no e-mail or message is actually sent.

## 3. The parts that run (C4 level 2: containers)

In C4, a *container* is anything that runs separately and holds code or data. Here each one happens to be a Docker
container too. The system is two halves: the **request path**, which answers the client, and the **event flow**, which
runs after the answer.

```mermaid
flowchart TB
  Client["Client program"]
  KC["Keycloak 26<br/>identity provider"]
  subgraph Request["Request path"]
    Gateway["java-gateway<br/>[Java 21, Spring Boot 3.5]<br/>public API: checks the token,<br/>validates, forwards"]
    Validator["python-validator<br/>[Python 3.14, FastAPI]<br/>validates, stores,<br/>writes events to its outbox"]
  end
  DB[("PostgreSQL 16<br/>one server, three databases:<br/>smart_meter_warehouse, usage, notification")]
  subgraph Events["Event flow"]
    Connect["kafka-connect<br/>[Debezium 3.7]<br/>two connectors, one per outbox"]
    Kafka["kafka<br/>[Apache Kafka 4.4, KRaft]<br/>topics and consumer groups"]
    Registry["schema-registry<br/>[Apicurio Registry 3.3]<br/>event schemas, BACKWARD rule"]
    Usage["usage-service<br/>[Java 21, Spring Boot 4]<br/>daily totals; publishes threshold alerts"]
    Notify["notification-service<br/>[Python 3.14, confluent-kafka]<br/>one notice per alert"]
  end

  Client -->|"HTTP, JSON, bearer token"| Gateway
  Client -->|"client-credentials grant"| KC
  Gateway -.->|"fetches public keys, on first use"| KC
  Gateway -->|"HTTP, JSON, X-EAI-TOKEN"| Validator
  Validator -->|"readings, idempotency key and<br/>outbox rows, in one transaction"| DB
  DB -->|"logical decoding:<br/>new outbox rows, two slots"| Connect
  Connect -->|"each row to its topic"| Kafka
  Kafka -->|"meter-readings-stored"| Usage
  Kafka -->|"grid-alerts, usage-alerts"| Notify
  Usage -->|"totals and its own outbox rows,<br/>in one transaction"| DB
  Notify -->|"notices"| DB
```

The registry holds the event schemas for people and for CI; no service calls it while running
([ADR-016](adr/ADR-016-event-contracts.md)). Kafbat UI, a web page for browsing topics and consumer groups, and the
registry's own page run beside them for inspection.

| Container | Responsible for | Deliberately not responsible for |
|---|---|---|
| `java-gateway` | Who may call; the shape of a request; turning failures behind it into 502 and 504 | Data: it has no database, and it publishes nothing |
| `python-validator` | The same validation rules again; storing; the idempotency rule; writing its events to its outbox in the same transaction | Sending to Kafka, or knowing who reads its events |
| `db-migrate` | Bringing `python-validator`'s database to the latest migration | Running after it has finished: `restart: "no"` |
| PostgreSQL | Keeping the data; one reading per meter per moment; the write-ahead log the connectors read | |
| Keycloak | Issuing signed tokens | Being available for the gateway to start: the gateway fetches keys only when the first token arrives |
| `kafka-connect` | Two Debezium connectors: each reads one outbox and publishes every new row to the topic the row names | Reading or changing event contents |
| `kafka` | Keeping each topic's events, in order per key, for 7 days (dead letters 14); each consumer group's position | Knowing who consumes, or what an event means |
| `usage-service` | Daily totals per meter, applied once per event; announcing a threshold crossing through its own outbox | Sending anything to Kafka itself; reading other services' tables |
| `notification-service` | One notice per voltage alert or usage alert; dead-lettering what it cannot process | Sending e-mail or messages |
| `schema-registry` | Holding each event schema and refusing a change that breaks consumers | Checking events at run time |

**Why two services validate the same rules.** The gateway is the public door, but the Python service can be reached
directly. A test sends thirteen request files to both, and fails if they disagree.

**Start-up order.** PostgreSQL becomes healthy; one-shot jobs create each service's database and user, apply its
migrations, grant the connectors' user its rights, create the topics, register the schemas and register both
connectors; each long-running service starts only after the jobs it depends on have finished with 0. A failed job stops
the services behind it, so nothing runs against missing tables or topics. The whole stack is twenty services, nine of
them one-shot jobs.

## 4. Inside each service (C4 level 3: components)

The layers are small, so a table is clearer than a diagram.

| Service | Layer | Holds | Depends on |
|---|---|---|---|
| Gateway | `api` | `IngestionController`, `HealthController`, `ApiExceptionHandler` | `service` |
| Gateway | `api.dto` | Request and response records, with validation annotations | |
| Gateway | `service` | `IngestionService` | The `TransformationGateway` interface, not `RestClient`, so a test can stand in for it |
| Gateway | `client` | `TransformationClient`, the HTTP call to Python | Spring `RestClient` |
| Gateway | `configuration` | Security filter chain, JWT validators, JSON strictness, HTTP client settings | Spring Security, Keycloak's keys |
| Python | `app/api` | Routes, the token check, error handlers | `app/services`, `app/schemas` |
| Python | `app/schemas` | Pydantic models for requests and answers | |
| Python | `app/services` | `store_readings`: the idempotency steps, the insert and the outbox rows; `events`: builds both events | `app/database` |
| Python | `app/database` | Engine, sessions, typed table classes | SQLAlchemy, psycopg |
| Python | `migrations/` | Alembic's numbered changes | The table classes, compared by `alembic check` |
| usage-service | `messaging` | `ReadingsStoredListener`: one event in, one call to the service | Spring for Apache Kafka |
| usage-service | `service` | `UsageService`: the `@Transactional` steps of one event; `DailyTotals` | `persistence` |
| usage-service | `persistence` | `UsageRepository` (processed events, upsert of totals), `OutboxRepository` | Spring `JdbcClient` |
| usage-service | `events`, `configuration`, `api` | Event classes and JSON checks; settings and error handling; the read endpoint | |
| notification-service | `app/consumer.py` | The poll loop, retries, dead-lettering, offset commits | `confluent-kafka` |
| notification-service | `app/handling.py`, `app/events.py`, `app/store.py` | What each event means as a notice; reading events; the database | psycopg |
| notification-service | `app/replay.py`, `app/main.py` | Replay of dead letters; the read endpoint and health | FastAPI |

C4's fourth level, the code itself, is not drawn: at this size, the code is the better guide.

## 5. Sending readings, step by step

```mermaid
sequenceDiagram
  autonumber
  participant C as Client
  participant G as java-gateway
  participant P as python-validator
  participant D as PostgreSQL

  C->>G: POST /api/v1/ingest/bulk (bearer token, Idempotency-Key)
  G->>G: Check signature, expiry, issuer, audience, scope
  G->>G: Validate the body and the key's form
  G->>P: POST /api/v1/transform (X-EAI-TOKEN, same key)
  P->>P: Check the token, validate the body
  P->>D: BEGIN, then INSERT the key ON CONFLICT DO NOTHING
  alt This request is the first with the key
    P->>D: INSERT the readings ON CONFLICT DO NOTHING
    P->>D: INSERT the outbox rows for what was really stored
    P->>D: Save the answer beside the key, then COMMIT
    P-->>G: 200, with the new answer
  else The key is already stored, with the same request
    D-->>P: The stored answer
    P-->>G: 200, with the first answer. Nothing is stored or announced
  else The key is stored, with a different request
    P-->>G: 409
  end
  G-->>C: The same answer, or a problem-details error
```

**Why the key and the events are written in the readings' transaction.** Written separately, a crash between two
writes would leave a key for work never done, work with no key, or an event for readings that were never stored. In one
transaction, all of them happen or none does ([ADR-015](adr/ADR-015-transactional-outbox-and-debezium.md)).

**Two requests with one key at the same moment.** The second `INSERT` of the key waits on the primary key's index until
the first transaction ends. The database does the queueing, and no lock of the application's own is needed.

**Without a key,** the unique rule still protects the data: a repeated reading is skipped and counted in
`duplicates_ignored`, and a batch of repeats announces nothing.

**When something behind the gateway fails:**

| What happened | The client gets |
|---|---|
| Python rejects, fails, or cannot be reached | 502 |
| No answer in time (connect 5 s, read 30 s) | 504 |
| Python answers 409 (a key was reused) | 409: the client's own mistake, so it is passed on |

The gateway makes one call and never retries. Retrying is the client's decision, and the key makes it safe. Nothing in
the event flow can change the client's answer: it is given before any event is published.

## 6. The event flow

### Events and topics

| Event | Published by | When | Topic | Key | Read by (consumer group) |
|---|---|---|---|---|---|
| `ReadingsStored` | `python-validator` | every batch that stored at least one reading | `meter-readings-stored` | meter | `usage-service` |
| `VoltageExcursionDetected` | `python-validator` | a stored reading's voltage is outside 207 to 253 V | `grid-alerts` | grid zone | `notification-service` |
| `UsageThresholdExceeded` | `usage-service` | a meter's total for the day first reaches the threshold | `usage-alerts` | meter | `notification-service` |

Every topic has three partitions and keeps events for seven days. Each has a dead-letter topic, `<topic>.DLT`, which
keeps them for fourteen. The broker never creates a topic on its own: a one-shot job creates these six.

### Two shapes

The flow is built from the two shapes at the core of most event-driven systems.

```text
 1. ONE PRODUCER, SEVERAL EVENTS, SEVERAL PARTIES

    python-validator ── one transaction ── ReadingsStored ─────────── meter-readings-stored ──► usage-service
                                        └─ VoltageExcursionDetected ─ grid-alerts ────────────► notification-service

 2. A CONSUMER THAT BECOMES A PRODUCER

    meter-readings-stored ──► usage-service ── one transaction: total += kWh;
                                               crossed the threshold? its own outbox row
                                                         │ its own connector and slot
                                                         ▼
                                                   usage-alerts ──► notification-service
```

A new interested party is a new consumer group; no producer changes. Fan-out happens in Kafka, never in a producer's
code or in the database.

### The same design in a business process

The flow mirrors a familiar process from work and asset management: an emergency asset replacement.

| Emergency asset replacement | This system | Shape |
|---|---|---|
| The asset-management system completes the work order and writes *AssetReplaced* in the same transaction | `python-validator` stores readings and writes its events in the same transaction | the outbox |
| It publishes several kinds of event (work order completed, asset replaced, asset retired) | `ReadingsStored` and `VoltageExcursionDetected`, to different topics with different keys | 1 |
| Inventory and Finance each react, independently, in their own databases | `usage-service` and `notification-service`, each in its own database and consumer group | 1 |
| Inventory deducts stock and, below the safety level, raises a reorder requisition in the same unit of work | `usage-service` adds to the daily total and, on crossing the threshold, writes `UsageThresholdExceeded` to its own outbox in the same transaction | 2 |
| Purchasing acts on the requisition | `notification-service` acts on `UsageThresholdExceeded` | 2 |
| Finance rejects an event (an unknown cost centre) after Inventory has already deducted | `notification-service` refuses an event for good (a grid zone with no duty desk) after `usage-service` has counted it: retries, dead-letter topic, fix, replay; nothing rolled back across parties | both |

### One batch through the whole chain

```mermaid
sequenceDiagram
  autonumber
  participant P as python-validator
  participant D1 as database smart_meter_warehouse
  participant K as Kafka
  participant U as usage-service
  participant D2 as database usage
  participant N as notification-service

  P->>D1: readings + ReadingsStored + VoltageExcursionDetected, one COMMIT
  D1-->>K: connector 1 publishes both rows (meter-readings-stored, grid-alerts)
  K-->>N: VoltageExcursionDetected
  N->>N: processed? no. Notice for the zone's duty desk. COMMIT, then commit the offset
  K-->>U: ReadingsStored
  U->>D2: processed? no. total += kWh. Crossed? outbox row. COMMIT
  U->>K: commit the offset
  D2-->>K: connector 2 publishes UsageThresholdExceeded (usage-alerts)
  K-->>N: UsageThresholdExceeded
  N->>N: Notice for customer care, naming the event that caused it
```

### What is guaranteed

- **Each hop is at least once, each consumer idempotent, so each business effect happens once.** A consumer records
  every `event_id` it applies, in the same transaction as the effect, and skips one it has seen.
- **Order per key, not across topics.** One meter's readings are applied in order; the two events of one batch are on
  different topics and may be read in either order.
- **Any result can be followed back.** A notice names the event it came from; a usage notice also names, through
  `caused_by_event_id`, the `ReadingsStored` event behind it, and that event's ID is its outbox row's ID.
- **One party's failure stays its own** ([ADR-018](adr/ADR-018-notification-service-and-failure-of-one-party.md)).

## 7. The data

Each service owns one database on the shared server, with a user of its own. No service reads another's tables.

```mermaid
erDiagram
  SMART_METER_INTERVALS {
    int id PK
    varchar meter_id UK "with timestamp"
    varchar grid_zone
    timestamptz timestamp UK "with meter_id"
    float kwh_value
    float voltage "optional"
    timestamptz created_at
  }
  IDEMPOTENCY_KEY {
    varchar key PK
    varchar request_hash
    jsonb response
    timestamptz created_at "indexed, for clean-up"
  }
  OUTBOX {
    uuid id PK "the event_id"
    varchar aggregatetype "the topic"
    varchar aggregateid "the Kafka key"
    varchar type "the event type"
    jsonb payload "the event"
    timestamptz created_at
  }
```

*`smart_meter_warehouse`, owned by `python-validator`; tables changed only by Alembic
([ADR-006](adr/ADR-006-alembic-owns-the-schema.md)).*

```mermaid
erDiagram
  METER_DAILY_USAGE {
    varchar meter_id PK
    date usage_date PK "India-time day"
    numeric total_kwh
    int readings_count
    timestamptz updated_at
  }
  PROCESSED_EVENT {
    uuid event_id PK
    timestamptz processed_at
  }
  OUTBOX {
    uuid id PK
    varchar aggregatetype "usage-alerts"
    varchar aggregateid "the meter"
    varchar type "UsageThresholdExceeded"
    jsonb payload
    timestamptz created_at
  }
```

*`usage`, owned by `usage-service`; tables changed only by Flyway.*

```mermaid
erDiagram
  NOTICE {
    bigint id PK
    varchar kind "voltage-excursion or usage-threshold"
    varchar meter_id
    varchar grid_zone
    text recipient
    text message
    uuid source_event_id UK
    uuid caused_by_event_id
    timestamptz created_at
  }
  ZONE_CONTACT {
    varchar grid_zone PK
    text address
  }
  PROCESSED_EVENT {
    uuid event_id PK
    varchar topic
    timestamptz processed_at
  }
```

*`notification`, owned by `notification-service`; tables changed only by Alembic.*

- **Exact moments.** `timestamptz` holds one point in time, whatever the session's time zone is. The API answers in UTC.
- **One reading per meter per moment.** The unique rule's index on `(meter_id, timestamp)` also serves the read route,
  which reads it backwards from a meter's latest entry. On 200,000 rows, that read 20 rows for 20 results, where the old
  index read 1,000 rows and sorted them.
- **Exact totals.** Daily totals are `numeric`, because they are what a bill would be based on.
- **Outboxes are append-only.** Rows are inserted, never changed; a clean-up script deletes old ones.
- **No foreign keys between the tables of one database,** because none records the same thing as another: a key
  records a request, an outbox row an announcement.

## 8. Security

| Hop | Mechanism | Checked by |
|---|---|---|
| Client to Keycloak | Client-credentials grant, with a client secret | Keycloak |
| Client to gateway | Bearer JWT, signed RS256, living 300 s | The gateway: signature, expiry, issuer, audience, then the scope `ingest.write` |
| Gateway to Python | The shared token `X-EAI-TOKEN`, compared in constant time | The Python service |
| Each service to PostgreSQL | Its own user and password, from the environment; `CONNECT` on its own database only | PostgreSQL |
| Debezium to PostgreSQL | A user of its own with replication rights and `SELECT` on the two outbox tables only | PostgreSQL |
| Services and Kafka Connect to Kafka | None: a local broker without authentication | Nobody (section 11) |

- **Secrets** come from `.env`, which Git ignores. Two scanners check the whole history on every pull request.
- **Errors reveal nothing.** Every REST error is an RFC 9457 problem-details body with a fixed sentence: no exception
  text, no SQL and no input values ([ADR-011](adr/ADR-011-problem-details.md)). Logs carry statuses and field names, not
  values.
- **Closed by default.** Any gateway path without a rule of its own needs a valid token. `/health` is open, because
  Docker's health check carries no token.
- **Internal ports stay on the machine.** Kafka, Kafka Connect, the registry, Kafbat UI and the two consumers' read
  endpoints are published on `127.0.0.1` only. Their read endpoints have no token, like the Python service behind the
  gateway.

The issuer in a token is a name to compare, not an address to call. It stays `http://localhost:8180/realms/eai`, whichever
address the token was fetched through. The gateway fetches keys from `keycloak:8080` inside Compose.

## 9. Operating the event flow

A web health check shows whether a process answers. In an event-driven system every service can answer while nothing
flows, so three more signals are watched.

| Signal | The question | Read from | Wrong when |
|---|---|---|---|
| Connectors | Is every relay running? | Kafka Connect's REST API | a connector or its task is not `RUNNING` |
| Consumer lag | Is every consumer keeping up? | Kafka's admin API: each group's committed offsets against each partition's last offset | lag grows, or does not drain |
| Dead letters | Is anything waiting for a person? | the size of each `<topic>.DLT` | any new message |

`scripts/kafka_lag.py` reports all three. With `--wait-zero` it waits until every connector runs and every consumer
group with members is at lag 0, and fails otherwise; CI's `e2e` job ends with it and shows the report as tables on the
run's summary page. It counts every partition of a group's topics, including partitions the group has never committed
in, which Kafka's own `kafka-consumer-groups.sh` does not. Dead letters are counted, never waited for.

**Measured delay.** From the gateway's answer to the effect downstream: about one second locally for the longest path
(two connectors and two consumers), and 0.82 seconds on GitHub's machine. Most of it is Debezium polling the database's
log every 500 ms. A consumer restarted by `docker compose start` processed its waiting event about 15 seconds later,
almost all of it the restart itself.

**When PostgreSQL restarts,** both connectors log the lost connection, retry every ten seconds without limit, and resume
from their replication slots, so no outbox row is missed; their status stays `RUNNING` throughout. A consumer that was
applying an event at that moment retries it once and succeeds.

**When a consumer fails on an event,** it retries or dead-letters it as ADR-018 describes. Its dead letters
are replayed, once the cause is fixed, with:

```powershell
docker compose run --rm --no-deps notification-service python -m app.replay grid-alerts.DLT
```

## 10. How a change reaches `main`

```mermaid
flowchart LR
  Branch["feature/EPA-n-..."] -->|"pull request,<br/>squash merge"| Develop["develop"]
  Develop -->|"pull request,<br/>merge commit"| Main["main"]
  Main --> Nightly["nightly scan"]
  Dependabot["Dependabot, weekly"] -->|"pull request"| Develop
```

Both merges need the same thirteen required checks:

| Check | Fails when |
|---|---|
| `secret-scan` | TruffleHog or Gitleaks finds a secret anywhere in the history |
| `dependency-scan` | A CRITICAL or HIGH vulnerability with a fix is in a dependency file |
| `contract-lint` | Spectral reports an error or a warning in a REST contract; an AsyncAPI document is invalid; an example event does not behave as its name says |
| `contract-breaking-change` | oasdiff finds a REST change that would break a client, or the registry refuses an event schema change, without the approval label |
| `java-build-test` | A gateway test fails, or line coverage falls below 99% |
| `python-build-test` | ruff or mypy reports anything, a test fails, or coverage falls below 92% |
| `usage-build-test` | A `usage-service` test fails (with real Kafka and PostgreSQL in throwaway containers), or coverage falls below 90% |
| `notification-build-test` | ruff or mypy reports anything, a test fails (with real Kafka and PostgreSQL), or coverage falls below 90% |
| `image-scan` (four images) | A CRITICAL or HIGH vulnerability with a fix is in a built image |
| `e2e` | The whole stack fails to start, an end-to-end test fails, Schemathesis reports a case that breaks a contract, or the event flow has not drained within 120 seconds |

On 1 December 2026 the suites held 119 gateway tests, 150 `python-validator` tests, 25 `usage-service` tests, 41
`notification-service` tests and 53 end-to-end tests. Five of the end-to-end tests follow a batch from the gateway
through both connectors to the notices, and one stops a consumer to watch its lag build up and drain. The nightly scan
rebuilds and scans all four images from `main`.

## 11. What production would change

| Area | Here | Production alternative |
|---|---|---|
| Running the containers | Docker Compose on one machine | Kubernetes, Azure Container Apps or Amazon ECS, several copies of each service |
| Kafka | One broker, one copy of each partition, no authentication | Three or more brokers, replication factor 3, TLS and SASL or mutual TLS, access rules per topic and group; or a managed service (Amazon MSK, Confluent Cloud, Azure Event Hubs' Kafka endpoint) |
| Kafka Connect | One worker, connectors registered by a one-shot job | A Connect cluster on Strimzi with `KafkaConnector` resources, Amazon MSK Connect or managed connectors |
| Consumer lag | A report at the end of each CI run | A lag exporter, Prometheus and Grafana, alerts on lag trends, on any dead letter, and on an expected group with no members; lag also measured in time |
| Tracing an event | `caused_by_event_id`, followed through the databases | Correlation and causation IDs in message headers, with OpenTelemetry tracing across producers, relays and consumers |
| Event schemas | JSON, checked in CI and tests | Often Avro or Protobuf with schema-aware serializers, checked as each event is written |
| PostgreSQL | One container and a volume, three services' databases on it | A managed service per service (Azure Database for PostgreSQL, Amazon RDS), with backups and failover; replication-slot lag monitored |
| Identity provider | Keycloak in development mode | Microsoft Entra ID, Auth0, Amazon Cognito, or a managed Keycloak |
| Between services | A shared static token; internal endpoints without one | Mutual TLS through a service mesh, or workload identity |
| Public entry | The gateway's port | An API gateway or edge service with TLS and rate limits, in front of the gateway |
| Migrations | Compose jobs, under each service's own database account | A pipeline step before deployment, under an owner account; the service may only read and write data |
| Exact quantities | `Float` for readings, `numeric` for totals | `numeric(12,3)` for every energy value that is billed |
| Clean-up | Idempotency keys and processed-event IDs kept for ever; outbox rows deleted by a script run by hand | Scheduled deletes or partitions, with an alert if the job stops |
| Notices | Recorded, not sent | A notification platform (an e-mail or SMS provider, a push service), with delivery receipts |
| Observability | Logs in the console; optional Azure tracing, off by default | OpenTelemetry to a shared backend, with dashboards and alerts |
| Secrets | `.env` | Azure Key Vault, AWS Secrets Manager or HashiCorp Vault |

## 12. Decisions

| ADR | Decision |
|---|---|
| [004](adr/ADR-004-contract-first-openapi.md) | The contracts are written first, and the code conforms to them |
| [005](adr/ADR-005-gateway-oauth2-resource-server.md) | The gateway is an OAuth2 resource server |
| [006](adr/ADR-006-alembic-owns-the-schema.md) | Alembic owns the schema, and migrations run as a separate job |
| [011](adr/ADR-011-problem-details.md) | One error format in both REST services |
| [012](adr/ADR-012-base-image-policy.md) | Base images by version tag, scanned every night |
| [015](adr/ADR-015-transactional-outbox-and-debezium.md) | Events leave each service through a transactional outbox, published by Debezium and routed by event kind |
| [016](adr/ADR-016-event-contracts.md) | Event contracts in AsyncAPI and JSON Schema, registered with a backward rule, checked in CI and tests |
| [017](adr/ADR-017-usage-service-consumer-and-producer.md) | `usage-service` keeps daily totals idempotently and publishes through its own outbox |
| [018](adr/ADR-018-notification-service-and-failure-of-one-party.md) | `notification-service` is a further party; a failing party retries, dead-letters and replays on its own |

The full list, including the repository's history, is in [`adr/README.md`](adr/README.md).
