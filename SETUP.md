# AgentBus — Agent Setup Runbook

You are an AI coding agent. A human asked you to set up AgentBus by reading this
file. Execute the steps below top to bottom. Everything is idempotent: if a step
is already satisfied, note it and continue. Do not ask the human for anything you
can determine yourself. Only stop if a step fails and you cannot recover.

At the end you must report: whether AgentBus is running, the Redis version, and
whether the native Array commands (`ARGREP`) are available.

---

## What AgentBus is

A Redis coordination and continuity bus for coding agents: durable events,
searchable logs, session recovery, and agent-to-agent messaging.

Two deployments, and you pick one deliberately:

- **Shared Redis**, declared with `AGENTBUS_REDIS_URL` in `.env`. Use it when
  several machines or agents must see the same bus, **and only if the human has
  given you a host that already exists**. This runbook does not create a shared
  server, and neither do you: AgentBus connects to one, it does not provision
  one. Skip Steps 0 and 3, jump to *Step 2*, and follow
  `docs/shared-redis.md` for the acceptance checks.
- **Local Redis in Docker** on `127.0.0.1:6389`, the default when nothing is
  declared. This runbook covers it end to end.

If no shared endpoint was given to you, use the local one. Do not go looking for
a bus on the network: there is no auto-discovery, and guessing an address is how
two agents end up on two different buses.

`bin/agentbus-redis --endpoint` always tells you which one is active.

It requires **Redis >= 8.8**, because it uses the native Array data type and the
`ARGREP` search command introduced in that release. The pinned image
`redis:8.8.0-alpine` (built with modules) provides these.

---

## Step 0 — Check prerequisites

```sh
docker version
docker compose version
```

If Docker is not installed or the daemon is not running, stop and tell the human
to start Docker Desktop (or install Docker). This is the only hard external
dependency you cannot install silently.

## Step 1 — Get the repository

If you are already inside the AgentBus repo (a `docker-compose.yml` with
`container_name: agentbus-redis` exists in the current directory), skip to Step 2.

Otherwise clone it next to the human's other projects:

```sh
git clone https://github.com/10x-lab/agentbus.git
cd agentbus
```

If the directory already exists, `cd` into it and `git pull` instead.

## Step 2 — Configure the environment

```sh
[ -f .env ] || cp .env.example .env
```

For a **shared Redis**, declare the endpoint the human gave you, then check it
before writing anything to it:

```sh
echo 'AGENTBUS_REDIS_URL=redis://<host>:6379/0' >> .env
bin/agentbus-redis --endpoint
bin/agentbus-redis PING
bin/agentbus-redis INFO server | grep redis_version
bin/agentbus-redis COMMAND INFO ARINSERT
```

`--endpoint` must print `remote <host> <port> <db>`, `PING` must answer `PONG`,
the version must be `8.8.0` or higher, and `ARINSERT` must return a command. If
`ARINSERT` is empty the server is not Redis >= 8.8 (Valkey and Redis 7.x have no
Array type): stop, report it to the human, and do not try to fix their server —
it is not yours. Then continue at Step 5.

Add the password if the endpoint needs one:

```sh
echo 'AGENTBUS_REDIS_PASSWORD=<password>' >> .env
```

`.env` is gitignored, so this declaration is per machine and never travels with
the repository.

For a **local Redis**, the defaults are fine (localhost port `6389`, namespace
`agentbus:v1`). Do not change `AGENTBUS_REDIS_BIND` from `127.0.0.1` — binding to
`0.0.0.0` exposes an unauthenticated Redis to the network.

## Step 3 — Start Redis

```sh
docker compose up -d
```

Wait for it to become healthy, then confirm:

```sh
bin/agentbus-redis PING
```

Expected: `PONG`. If the container was already running, this still returns
`PONG` — that is success, not an error.

## Step 4 — Verify the Redis 8.8 requirement

```sh
bin/agentbus-redis INFO server | grep redis_version
bin/agentbus-redis COMMAND INFO ARGREP
```

`redis_version` must be `8.8.0` or higher, and `COMMAND INFO ARGREP` must return
a command (not an empty reply). If `ARGREP` is empty, the wrong Redis image is
running: `docker compose down`, ensure `AGENTBUS_REDIS_IMAGE=redis:8.8.0-alpine`
in `.env`, then repeat Step 3. Do not proceed without `ARGREP`; the searchable
log depends on it.

## Step 5 — Initialize the bus

```sh
make init
```

If `make` is unavailable, run the two commands it wraps:

```sh
bin/agentbus-redis HSET agentbus:v1:meta version 1 redis_image redis:8.8.0-alpine
bin/agentbus-redis XGROUP CREATE agentbus:v1:events export-jsonl 0 MKSTREAM
```

`BUSYGROUP` from the second command means the group already exists — that is fine.

## Step 6 — Register yourself and emit a first event

Do not invent an id for yourself. Ask the bus, giving it your kind (`claude`,
`codex`, `pi`, ...) and a `project_id` for the human's current project (a short
slug):

```sh
AGENT_ID="$(bin/agentbus-register --kind <kind> --project <project_id>)"
echo "$AGENT_ID"
```

It prints something like `claude@myproject.miki-mbp.1` — the user and host
segments are there so several people's agents on one project stay apart.

That is your id everywhere from now on: inbox, heartbeat, events, messages. Running the command again from the
same directory returns the same id, so it is safe to repeat.

Then emit a first event with the real current UTC timestamp and epoch:

```sh
bin/agentbus-redis XADD agentbus:v1:events '*' ts <iso8601> epoch <epoch> project <project_id> agent "$AGENT_ID" type session.started level info text "AgentBus setup complete"
bin/agentbus-redis ARINSERT agentbus:v1:log '{"ts":"<iso8601>","epoch":<epoch>,"project":"<project_id>","agent":"'"$AGENT_ID"'","type":"session.started","level":"info","text":"AgentBus setup complete","payload":{}}'
```

## Step 7 — Confirm it all works

```sh
bin/agentbus-redis ARGREP agentbus:v1:log - + MATCH "setup complete" NOCASE WITHVALUES LIMIT 5
```

You should see the event you just wrote. AgentBus is now live.

---

## Step 8 — Learn the full contract

Now read these files so you can use AgentBus for real work, not just setup:

- `AGENTBUS_FOR_AGENTS.md` — full agent contract: events, registration, messaging.
- `docs/identity.md` — bus-assigned ids, roles, and who you may send to.
- `docs/shared-redis.md` — joining a shared endpoint: requirements, security, migration.
- `docs/recovery.md` — session recovery for broken terminals and failed resume.
- `docs/messaging.md` — agent-to-agent direct messages and project channels.
- `docs/polling.md` — how to poll your inbox with `bin/agentbus-poll`.

From now on, when you do meaningful work: register a session, emit events to both
the Stream and the Array log, and leave recovery checkpoints before risky or
long-running operations.

---

## Report back to the human

Tell them, in one short block:

1. AgentBus running? (PING result)
2. Redis version and whether `ARGREP` is available.
3. The `agent_id` the bus assigned you and the `project_id` you used.
4. One-line reminder that `docs/recovery.md` lets a future agent resume this work
   from any directory.
