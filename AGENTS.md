# AgentBus Contract

AgentBus is a Redis coordination bus, either shared or machine-local.

- Redis endpoint: run `bin/agentbus-redis --endpoint`. Either a declared remote
  (`AGENTBUS_REDIS_URL` in the environment or in `.env`) or the local container
  on `redis://127.0.0.1:6389/0`. Never hardcode one in scripts or docs. A shared
  endpoint is joined, not provisioned from here: see `docs/shared-redis.md`.
- Requires Redis >= 8.8 (Array type: `ARINSERT`, `ARGREP`, `ARLASTITEMS`).
- Password: none by default; `AGENTBUS_REDIS_PASSWORD` if the remote needs one.
- Namespace: `agentbus:v1`
- Agent ids are assigned by the bus: `bin/agentbus-register --kind <k> --project
  <p>` returns `<kind>@<project>.<user>-<host>.<n>`. Address others by their id
  or role, never by a bare kind. See `docs/identity.md`.
- Durable live event bus: `agentbus:v1:events` as a Redis Stream
- Searchable text log: `agentbus:v1:log` as a Redis Array
- Project searchable log: `agentbus:v1:project:{project_id}:log` as a Redis Array
- Session recovery hint: `agentbus:v1:project:{project_id}:resume` as a Redis Hash
- Session checkpoints: `agentbus:v1:session:{session_id}:checkpoints` as a Redis Array
- Agent inbox: `agentbus:v1:agent:{agent_id}:inbox` as a Redis Stream
- Project channels: `agentbus:v1:project:{project_id}:channel:{channel_id}:messages` as Redis Streams

For manual Redis CLI access, always use the wrapper. It resolves the endpoint
and the client for you (host `redis-cli` when present, otherwise borrowed from
the docker/podman container):

```sh
bin/agentbus-redis --endpoint
bin/agentbus-redis PING
bin/agentbus-redis <COMMAND> <ARGS...>
```

Override with `AGENTBUS_REDIS_URL` (declared remote), `AGENTBUS_LOCAL_ONLY=1`
(force the container), or `AGENTBUS_CONTAINER_RUNTIME=docker|podman`.

When emitting an event, write it to both the Stream and the Array log. The Stream is for coordination, replay, and consumers. The Array is for direct in-Redis search with `ARGREP`.

When doing meaningful work, update session recovery records before risky or long-running operations:

```sh
bin/agentbus-redis HGETALL agentbus:v1:project:<project_id>:resume
bin/agentbus-redis ARLASTITEMS agentbus:v1:session:<session_id>:checkpoints 5 REV
```

If native `--resume` fails or the shell starts in the wrong directory, query AgentBus before asking the user to re-explain the work.

Use JSON strings as Array elements. Keep top-level fields stable:

- `ts`
- `project`
- `agent`
- `type`
- `level`
- `text`
- `payload`

Do not use Redis Pub/Sub for work that must survive reconnects. Use Streams or Arrays.

For agent-to-agent conversation, use durable inbox and channel streams. Direct
messages go to `agentbus:v1:agent:{agent_id}:inbox`; shared project messages go
to `agentbus:v1:project:{project_id}:channel:{channel_id}:messages`. Also write
message events to `agentbus:v1:events`, `agentbus:v1:log`, and the project log.
See `docs/messaging.md`.

If another project needs AgentBus itself to change, send an
`agentbus.extension.request` to the stable maintainer address
`agentbus:maintainer`. Deliver it to
`agentbus:v1:agent:agentbus:maintainer:inbox` and
`agentbus:v1:project:agentbus:channel:extension-requests:messages`, and log it
in both the source project log and the AgentBus project log. See
`docs/extension-requests.md`.

For portable polling, use Redis Streams consumer groups or the helper:

```sh
bin/agentbus-poll read --agent <agent_id> --once
bin/agentbus-poll read --agent agentbus:maintainer --project agentbus --channel extension-requests
```

Poll direct inboxes and relevant project channels at startup, before asking the
user for context, and before/after long work. See `docs/polling.md`.
