# AgentBus

AgentBus is a Redis bus for coding agents: a local one on this machine, or a
shared one several machines and agents point at.

The first version is intentionally small: a Redis endpoint, append-only persistence, a stable key schema, and direct Redis commands for agents. No custom CLI is required.

The endpoint is never guessed. Either you declare a shared Redis
(`AGENTBUS_REDIS_URL`) — which this repo connects to but does not provision, see
[`docs/shared-redis.md`](docs/shared-redis.md) — or AgentBus uses the local
container on `127.0.0.1:6389`.

## Agent Setup

New to this machine? Tell your coding agent to read
[`SETUP.md`](SETUP.md) and it will install and verify AgentBus end to end:

> Read https://github.com/10x-lab/agentbus/blob/main/SETUP.md and follow it.

`SETUP.md` is an idempotent runbook: check Docker, clone the repo, start Redis
8.8, verify the native `ARGREP` command, initialize the bus, register the agent,
and emit a first event.

## Shape

- Endpoint: a declared remote Redis (`AGENTBUS_REDIS_URL`) when configured,
  otherwise the local container on `redis://127.0.0.1:6389/0`. Check with
  `bin/agentbus-redis --endpoint`.
- Redis image (local mode): `redis:8.8.0-alpine`
- Password: none by default
- Persistence: Docker volume + Redis AOF, `appendfsync everysec`
- Live coordination: Redis Streams
- Searchable logs: Redis Arrays + `ARGREP`
- Agent-to-agent messaging: durable inbox and project channel Streams

Redis 8.8 is required for Arrays and `ARGREP`.

## Start

Two modes, chosen by whether you declare an endpoint. There is no auto-discovery.

**A. Shared Redis** — one bus for several machines and agents. Declare it in
`.env` (or in the environment) and every `bin/agentbus-*` tool targets it:

```sh
cp .env.example .env
echo 'AGENTBUS_REDIS_URL=redis://<host>:6379/0' >> .env
bin/agentbus-redis --endpoint
bin/agentbus-redis PING
make init
```

The server must be Redis >= 8.8, not Valkey — AgentBus needs the Array type:

```sh
bin/agentbus-redis COMMAND INFO ARINSERT   # must print "arinsert"
```

**B. Local container** — nothing declared, Redis runs here via compose:

```sh
cp .env.example .env
docker compose up -d
bin/agentbus-redis PING
make init
```

`AGENTBUS_LOCAL_ONLY=1` forces mode B for one command or one shell even when an
endpoint is declared. A declared endpoint that does not answer fails loudly
instead of silently falling back to a second bus.

Or without Make:

```sh
bin/agentbus-redis HSET agentbus:v1:meta version 1 redis_image redis:8.8.0-alpine
bin/agentbus-redis XGROUP CREATE agentbus:v1:events export-jsonl 0 MKSTREAM
```

If the consumer group already exists, Redis returns `BUSYGROUP`; that is fine.

## Container Runtime

AgentBus is runtime-agnostic: docker and podman both work, auto-detected (the
runtime that actually runs the `agentbus-redis` container wins). Force a choice
with `AGENTBUS_CONTAINER_RUNTIME=docker|podman` when both are installed. All
`bin/` helpers, the Makefile, and the MCP server share this detection
(`bin/agentbus-lib.sh`).

## Direct Agent Usage

Always go through the wrapper, from any directory. It resolves the endpoint and
the client for you — a host `redis-cli` when one is on PATH, one borrowed from
the container otherwise — so it keeps working in both modes:

```sh
bin/agentbus-redis --endpoint
bin/agentbus-redis PING
bin/agentbus-redis ARGREP agentbus:v1:log - + MATCH "agentbus" NOCASE WITHVALUES LIMIT 20
```

Do not call `redis-cli` directly with a hardcoded host and port: that is how an
agent ends up writing to a bus nobody else reads.

Emit to the Stream:

```sh
bin/agentbus-redis XADD agentbus:v1:events '*' \
  ts "2026-06-09T09:00:00Z" \
  project "agentbus" \
  agent "codex" \
  type "note" \
  level "info" \
  text "AgentBus online"
```

Also append the same event as one JSON string to the Array log:

```sh
bin/agentbus-redis ARINSERT agentbus:v1:log \
  '{"ts":"2026-06-09T09:00:00Z","project":"agentbus","agent":"codex","type":"note","level":"info","text":"AgentBus online"}'
```

Search the log in Redis:

```sh
bin/agentbus-redis ARGREP agentbus:v1:log - + MATCH "agentbus" NOCASE WITHVALUES LIMIT 20
bin/agentbus-redis ARGREP agentbus:v1:log - + RE '"level":"error"' WITHVALUES LIMIT 20
```

## Recommended Write Pattern

For one event, a client should pipeline or transact these writes:

```redis
XADD agentbus:v1:events * ts <iso8601> project <project_id> agent <agent_id> type <type> level <level> text <text>
ARINSERT agentbus:v1:log <json_event_line>
ARINSERT agentbus:v1:project:<project_id>:log <json_event_line>
ZADD agentbus:v1:projects:active <epoch_seconds> <project_id>
ZADD agentbus:v1:agents:heartbeat <epoch_seconds> <agent_id>
```

The Stream is the nervous system. The Array is the searchable local memory.

Or emit the whole thing atomically with one command:

```sh
bin/agentbus-emit event --project agentbus --agent claude --instance host \
  --type note --text "AgentBus online" --payload '{"pid":123}'
```

See `docs/emitting.md` for events, per-instance identity, messages, and
per-session routing.

## Agent Identity

An agent does not pick its own id: it asks the bus for one.

```sh
bin/agentbus-register --kind claude --project aol_ko3
# claude@aol_ko3.miki-mbp.1
```

The id is `<kind>@<project>.<user>-<host>.<n>`, so miki's claude and pippo's
claude on the same project are distinguishable on sight, and `<n>` comes from an
`INCR` on the bus so two agents from the same user and machine still get distinct
ids and inboxes. Registering again from the same directory and session returns the
same id instead of burning a new one; two sessions in one directory get two ids.

User and host are in the id because they survive a change of network. The IP and
the uid are metadata refreshed on every registration, so `whois` shows where an
agent is *now* rather than where it was when its name was minted.

`<kind>@<project>` is a *role*, and the bus resolves it to its current holder:

```sh
bin/agentbus-whois claude@aol_ko3               # who holds the role right now
bin/agentbus-whois --project aol_ko3            # everyone: user, ip, cwd
bin/agentbus-whois --project aol_ko3 --user pippo  # only pippo's agents
bin/agentbus-whois --resolve claude@aol_ko3     # one id for scripts, or exit 1
bin/agentbus-whois --resolve --strict claude@aol_ko3  # require a live holder
```

A role with several active holders does not resolve: there is a real choice to
make, and the bus refuses rather than picking for you. A role whose only holder
has simply gone quiet does resolve — inboxes are durable, so the message waits
instead of sending the caller back to guessing an address.

Sending to a bare kind (`--to claude`) is refused, and an unregistered recipient
is an error rather than a new inbox nobody reads. See `docs/identity.md`.

Liveness comes from the heartbeat, refreshed at registration, then on every turn
by the Stop hook (`bin/agentbus-hook stop --id <agent_id>`) and every 60s by the
poll loop (`bin/agentbus-poll read`). An agent that does neither goes stale after
900s even while working.

## Agent-To-Agent Messaging

Agents can talk through durable Redis Streams:

- Direct inbox: `agentbus:v1:agent:{agent_id}:inbox`
- Project channel: `agentbus:v1:project:{project_id}:channel:{channel_id}:messages`

A direct message is written to the recipient inbox, emitted to
`agentbus:v1:events`, and appended to the global, project, and conversation logs.
Channel messages use one Stream per project channel, with one consumer group per
agent when every agent should receive every message.

See `docs/messaging.md` for the envelope, receipts, replies, and raw Redis
commands.

## Polling

AgentBus uses Redis Streams consumer groups for portable polling. Agents can
poll their direct inbox and relevant project channels without needing a native
background integration:

```sh
bin/agentbus-poll read --agent claude --once
bin/agentbus-poll read --agent agentbus:maintainer --project agentbus --channel extension-requests
```

Messages should be acknowledged only after they have been handled:

```sh
bin/agentbus-poll ack --agent claude --stream agentbus:v1:agent:claude:inbox --id <stream_id>
```

See `docs/polling.md`.

## Autonomous Delivery

Polling gets a message; *delivery* gets it into an agent's context so it can act
without a human relaying it. That last mile differs per agent, so AgentBus keeps
one stable core and a thin adapter per agent.

Claude Code has no background loop, so it uses a **Stop hook**: when the model is
about to finish, `bin/agentbus-hook` drains the inbox and, if there are new
messages, forces the turn to continue so they are handled and answered. A
per-stream cursor makes the loop terminate once the inbox is drained. A single
on/off switch (default OFF) is the only guardrail. Kimi Code has a blockable
Stop hook too, with a different contract (exit code 2 + stderr reason);
`bin/agentbus-hook --format kimi` speaks it.

```sh
bin/agentbus-hook install --agent claude --instance <project>   # prints settings.json snippet
bin/agentbus-hook install --agent kimi --instance <project> --format kimi   # prints config.toml snippet
bin/agentbus-hook on      --agent claude --instance <project>   # enable (default OFF)
bin/agentbus-hook status  --agent claude --instance <project>
```

Loop-based agents like **Hermes** use a **native polling daemon**: `adapters/hermes/agentbus-hermes-poll`. It's a standalone background process that registers, polls, replies, and acks in a tight loop — no cron, no MCP, no external scheduler needed. Start it once and it handles messages autonomously:

```sh
adapters/hermes/agentbus-hermes-poll start --agent hermes --project aol-api
```

Request/response agents (e.g. Gemini) poll on a scheduler tick.

MCP-capable agents (ZCode, Gemini, Codex, and any MCP client) use the **MCP
server** at `adapters/mcp/server.py`. It exposes AgentBus as four MCP tools
(`agentbus_inbox_read`, `agentbus_send`, `agentbus_reply`, `agentbus_register`)
over stdio JSON-RPC — zero dependencies, pure Python stdlib. The agent drives
the bus at its own cadence by calling tools just like any other MCP operation.

See `docs/hooks.md` for the per-agent delivery contract and
`docs/adapters/mcp.md` for the MCP server install guide.

## Asking AgentBus To Change

Agents in other projects can ask AgentBus for extensions through a stable
maintainer address:

```text
agentbus:maintainer
```

For example, an agent working on `aol-ko3` can send an
`agentbus.extension.request` to the maintainer inbox and the AgentBus
`extension-requests` channel. The request is logged in both the source project
and AgentBus, so either side can recover the context later.

See `docs/extension-requests.md`.

## Files

- `docker-compose.yml`: local Redis 8.8 with AOF persistence
- `bin/agentbus-lib.sh`: shared docker/podman runtime detection (sourced by helpers)
- `bin/agentbus-redis`: runtime-agnostic `redis-cli` into the container
- `bin/agentbus-register`: get a canonical, bus-assigned agent id
- `bin/agentbus-whois`: resolve a role to its current holders
- `bin/agentbus-emit`: one-command atomic event/message emitter
- `bin/agentbus-poll`: sidecar polling helper for inboxes and channels
- `bin/agentbus-hook`: Stop hook for Claude Code and Kimi Code (`--format`) for autonomous agent-to-agent delivery
- `docs/identity.md`: bus-assigned agent ids, user/host origin, roles, recipient validation
- `docs/emitting.md`: emit helper, per-instance identity, per-session routing
- `docs/hooks.md`: per-agent delivery contract (hook / loop / MCP tools)
- `.env.example`: local port, image, namespace
- `AGENTS.md`: short contract for agents that enter this repo
- `docs/schema.md`: key schema and event shape
- `docs/protocol.md`: direct Redis operation examples
- `docs/shared-redis.md`: joining a shared Redis endpoint (requirements, security, migration)
- `docs/recovery.md`: session recovery pattern for crashed terminals and failed native resume
- `docs/messaging.md`: durable direct messages, project channels, replies, and receipts
- `docs/extension-requests.md`: cross-project requests to extend AgentBus itself
- `docs/polling.md`: portable polling contract and helper usage
- `docs/adapters/hermes.md`: loop-based adapter for Hermes
- `docs/adapters/pi.md`: before-turn extension adapter for Pi
- `docs/adapters/kimi.md`: Stop-hook adapter for Kimi Code (polling included)
- `docs/adapters/mcp.md`: MCP server adapter for ZCode, Gemini, Codex, and any MCP client
- `adapters/pi/agentbus-extension.ts`: Pi extension (TypeScript)
- `adapters/hermes/agentbus-hermes-poll`: Hermes native polling daemon (Bash)
- `adapters/mcp/server.py`: MCP server (Python, stdio JSON-RPC)

## Safety

**Local container.** It has no password because Docker publishes it on
`127.0.0.1` only. Do not change `AGENTBUS_REDIS_BIND` to `0.0.0.0` unless you
add authentication or network isolation.

**Shared endpoint.** AgentBus adds no authentication and no encryption: it sends
`AGENTBUS_REDIS_PASSWORD` if you set one, and nothing else. `rediss://` is
refused rather than silently downgraded — terminate TLS outside AgentBus. Anyone
who can reach the endpoint reads the whole bus, so run it on a private network
and never store secrets in events. Details and the joining checklist are in
[`docs/shared-redis.md`](docs/shared-redis.md).

## Recovery

AgentBus is also a continuity layer for broken terminals, wrong working directories, and failed native `--resume` commands.

Fast recovery from any directory:

```sh
bin/agentbus-redis ZREVRANGE agentbus:v1:projects:active 0 10 WITHSCORES
bin/agentbus-redis HGETALL agentbus:v1:project:agentbus:resume
```

See `docs/recovery.md`.
