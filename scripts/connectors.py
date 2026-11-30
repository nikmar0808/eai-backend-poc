"""Talks to Kafka Connect's REST API (POC 4, Stage 3; v1.2 routes each event type to its own topic). Stdlib only.

  register URL      Creates or updates every connector of this repository (debezium/*-connector.json), then waits
                    until each one and its task report RUNNING. Safe to run again: PUT .../config with the same
                    content changes nothing. Exit 1 if a connector fails.
  status URL        Prints each connector's state and its task's state.
  explain           Prints every setting of every connector file with what it means.

URL is Kafka Connect's base address: http://127.0.0.1:8083 on this machine, http://kafka-connect:8083 inside Compose.

A connector is configured, not coded: the JSON file is the whole of it. JSON cannot hold comments, so the meaning of
every key lives in EXPLAINED below, and `register` refuses a file with a key that is not explained there. That keeps
the file documented line by line, in the one place a reader will look.
"""

import json                                    # reads the connector files, and Kafka Connect's answers
import sys                                     # sys.argv (the command line) and sys.exit (the exit code)
import time                                    # time.sleep between polls
import urllib.error                            # HTTPError: raised by urlopen for a 4xx or 5xx answer
import urllib.request                          # the HTTP client of the standard library
from pathlib import Path

# (connector name, file). The name is how Kafka Connect, Kafbat UI and the commands below refer to it.
CONNECTORS = [("outbox-connector", "debezium/outbox-connector.json")]

# Every key a connector file may use, with what it means. Kept beside the code that sends the file.
EXPLAINED = {
    "connector.class": "Which plug-in runs: Debezium's PostgreSQL source connector.",
    "tasks.max": "How many tasks (worker threads) may run it. A PostgreSQL slot has one reader, so 1.",
    "database.hostname": "Where PostgreSQL is: its Compose service name.",
    "database.port": "PostgreSQL's port inside the Compose network.",
    "database.dbname": "The database whose change log is read.",
    "database.user": "The role made for Debezium by debezium/setup-db.sql: LOGIN, REPLICATION, SELECT on outbox.",
    "database.password": "${env:...}: Kafka Connect's EnvVarConfigProvider fills it in from the worker's environment "
                         "when the task starts, so the password is never stored in Kafka Connect's config topic, never "
                         "shown by its REST API, and never in this repository.",
    "topic.prefix": "A short name for this source. Debezium uses it in its own names; the outbox router below "
                    "chooses the real topic, so no topic called eai.* is ever written.",
    "plugin.name": "How PostgreSQL decodes its WAL for readers. pgoutput is built into PostgreSQL 10 and later: "
                   "nothing to install.",
    "slot.name": "The replication slot: PostgreSQL's bookmark for this reader. WAL is kept until it has been read.",
    "publication.name": "The publication made by debezium/setup-db.sql: which tables and which operations are sent.",
    "publication.autocreate.mode": "disabled: use the existing publication. Creating one needs table ownership, "
                                   "which the debezium role deliberately does not have.",
    "table.include.list": "Capture only the outbox table (schema.table).",
    "snapshot.mode": "no_data: do not copy rows already in the table when the connector first starts; publish only "
                     "changes from now on. Older outbox rows have no consumer waiting for them.",
    "tombstones.on.delete": "false: never write an empty 'tombstone' message after a delete.",
    "key.converter": "How the Kafka key is written: StringConverter, so the key is the row's aggregateid as plain "
                     "text: the meter ID for ReadingsStored, the grid zone for VoltageExcursionDetected.",
    "value.converter": "How the Kafka value is written: JSON.",
    "value.converter.schemas.enable": "false: plain JSON, without Kafka Connect's schema envelope around it.",
    "transforms": "The single message transforms applied to each record, in order: here one, named outbox.",
    "transforms.outbox.type": "Debezium's outbox event router: turns an outbox row into the event itself.",
    "transforms.outbox.route.by.field": "Which outbox column chooses the topic: aggregatetype, which python-validator "
                                        "fills with the topic's name (Stage 2b). This is the router's default; it is "
                                        "written out because the routing below depends on it.",
    "transforms.outbox.route.topic.replacement": "The topic each event goes to. ${routedByValue} is the router's own "
                                                 "placeholder for the value of the route.by.field column, so a row "
                                                 "with aggregatetype grid-alerts goes to the topic grid-alerts. "
                                                 "Without this key the router would build outbox.event.<value>. Not "
                                                 "a config-provider placeholder: those always have a colon, as in "
                                                 "${env:NAME}, so Kafka Connect leaves this one for the router. The "
                                                 "topic must already exist: the broker does not create topics.",
    "transforms.outbox.table.expand.json.payload": "true: the jsonb payload becomes a JSON object in the message, "
                                                   "not a string with escaped quotes inside.",
    "transforms.outbox.table.fields.additional.placement": "type:header:type: copy the row's type column into a "
                                                           "Kafka header called type. The id column goes to the "
                                                           "header id by default; aggregateid becomes the key by "
                                                           "default.",
}

API_TIMEOUT = 30                               # seconds for one HTTP call


def call(method: str, url: str, body: dict | None = None) -> tuple[int, dict | list | str]:
    """One HTTP call. Returns (status, parsed JSON or text); never raises for an HTTP error status."""
    data = json.dumps(body).encode() if body is not None else None       # the body as UTF-8 JSON bytes, or none
    request = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=API_TIMEOUT) as response:   # with-block: closes the connection
            text = response.read().decode() or "{}"
            return response.status, json.loads(text)
    except urllib.error.HTTPError as error:                              # 4xx or 5xx: read Kafka Connect's message
        text = error.read().decode()
        try:
            return error.code, json.loads(text)
        except json.JSONDecodeError:
            return error.code, text


def wait_until_up(base: str) -> None:
    """Kafka Connect answers GET / with its version once its REST server has started."""
    for _ in range(90):                                                  # 90 x 2 s = three minutes at most
        try:
            status, answer = call("GET", f"{base}/")
            if status == 200:
                print(f"Kafka Connect {answer.get('version')} at {base}" if isinstance(answer, dict) else base)
                return
        except OSError:                                                  # refused or reset: not listening yet
            pass
        time.sleep(2)
    raise SystemExit(f"Kafka Connect at {base} did not answer within three minutes")


def load(path: str) -> dict:
    """Reads one connector file and refuses keys that EXPLAINED does not describe."""
    config = json.loads(Path(path).read_text(encoding="utf-8"))
    unexplained = sorted(set(config) - set(EXPLAINED))                   # keys in the file but not in EXPLAINED
    if unexplained:
        raise SystemExit(f"{path}: explain these keys in scripts/connectors.py first: {', '.join(unexplained)}")
    return config


def states(base: str, name: str) -> tuple[str, list[str], str]:
    """(connector state, [task states], first line of a task's error, if any) from GET .../status."""
    status, answer = call("GET", f"{base}/connectors/{name}/status")
    if status != 200 or not isinstance(answer, dict):
        return f"HTTP {status}", [], ""
    tasks = answer.get("tasks", [])
    trace = next((t.get("trace", "") for t in tasks if t.get("trace")), "")    # the first task error, if any
    return answer["connector"]["state"], [t["state"] for t in tasks], trace.splitlines()[0] if trace else ""


def register(base: str) -> int:
    wait_until_up(base)
    for name, path in CONNECTORS:
        config = load(path)
        # PUT /connectors/<name>/config creates the connector if it is missing (201) and updates it otherwise (200).
        # That makes this job safe to run on every start, like the topic and schema jobs.
        status, answer = call("PUT", f"{base}/connectors/{name}/config", config)
        if status not in (200, 201):
            print(f"{name}: HTTP {status} {answer}")
            return 1
        print(f"{name}: {'created' if status == 201 else 'updated'}")
        for _ in range(30):                                              # wait up to a minute for RUNNING
            connector, tasks, error = states(base, name)
            if connector == "RUNNING" and tasks and all(t == "RUNNING" for t in tasks):
                print(f"{name}: connector RUNNING, tasks {tasks}")
                break
            if "FAILED" in [connector, *tasks]:
                print(f"{name}: connector {connector}, tasks {tasks}: {error}")
                return 1
            time.sleep(2)
        else:                                                            # the loop ran out without a break
            print(f"{name}: not RUNNING after a minute: connector {connector}, tasks {tasks}")
            return 1
    return 0


def status(base: str) -> int:
    for name, _ in CONNECTORS:
        connector, tasks, error = states(base, name)
        print(f"{name}: connector {connector}, tasks {tasks}{(': ' + error) if error else ''}")
    return 0


def explain() -> int:
    for name, path in CONNECTORS:
        print(f"{name} ({path})")
        for key, value in load(path).items():
            print(f"  {key} = {value}\n      {EXPLAINED[key]}")
    return 0


if __name__ == "__main__":                     # runs only when started as a script, not when imported
    if len(sys.argv) == 3 and sys.argv[1] == "register":
        sys.exit(register(sys.argv[2].rstrip("/")))
    if len(sys.argv) == 3 and sys.argv[1] == "status":
        sys.exit(status(sys.argv[2].rstrip("/")))
    if len(sys.argv) == 2 and sys.argv[1] == "explain":
        sys.exit(explain())
    print(__doc__)
    sys.exit(2)
