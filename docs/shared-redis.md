# Shared Redis

AgentBus can run against a Redis that several machines and agents share. This
document is about *joining* such an endpoint.

**AgentBus does not provision it.** There is no target, no compose file, and no
runbook here that creates a shared server. The endpoint either exists already —
someone runs it, someone owns it — or it does not, and you use the local
container instead (`docker compose up -d`, see `SETUP.md`). Do not treat a
missing endpoint as something to build from this repo.

Nothing is auto-discovered. If no endpoint is declared, AgentBus uses the local
container. It never scans the network for a bus.

## What the endpoint must satisfy

Before declaring an endpoint, check it against this list. All five are hard
requirements; the first failure means the endpoint is not usable as a bus.

1. **Reachable** from every machine that will use it, on a private network.
2. **Redis >= 8.8**, official Redis. Valkey and Redis 7.x do not work: they have
   no Array type.
3. **`ARINSERT` / `ARGREP` / `ARLASTITEMS` present.** The searchable log is built
   on them.
4. **Writable** by the agents, on the database index you declare.
5. **A password if the network is not trusted**, since AgentBus itself adds no
   authentication.

Verify all of it before writing anything to the bus:

```sh
AGENTBUS_REDIS_URL=redis://<host>:<port>/0 bin/agentbus-redis PING
AGENTBUS_REDIS_URL=redis://<host>:<port>/0 bin/agentbus-redis INFO server | grep redis_version
AGENTBUS_REDIS_URL=redis://<host>:<port>/0 bin/agentbus-redis COMMAND INFO ARINSERT
```

Expected: `PONG`, a version `8.8.0` or higher, and a reply containing
`arinsert`. An empty reply for `ARINSERT` means the server is not Redis >= 8.8 —
stop there, the endpoint is not usable.

## Declaring it

Per machine, in the repo `.env` (which is gitignored, so every machine declares
it again — that is deliberate: the endpoint is local configuration, not
repository content):

```sh
echo 'AGENTBUS_REDIS_URL=redis://<host>:<port>/0' >> .env
bin/agentbus-redis --endpoint
```

`--endpoint` prints `remote <host> <port> <db>` when the declaration took
effect, `container ...` when it did not. That command is the only reliable
answer to "which bus am I writing to".

With a password, either form works:

```sh
AGENTBUS_REDIS_URL=redis://:<password>@<host>:<port>/0
```

```sh
AGENTBUS_REDIS_HOST=<host>
AGENTBUS_REDIS_PORT_REMOTE=<port>
AGENTBUS_REDIS_DB=0
AGENTBUS_REDIS_PASSWORD=<password>
```

Then run `make init` once against the shared endpoint to create the meta hash
and the export consumer group.

## Security

Responsibility for the shared server belongs to whoever runs it, not to this
repo. What AgentBus does and does not do:

- It adds **no authentication and no encryption**. It sends whatever
  `AGENTBUS_REDIS_PASSWORD` you give it, and nothing more.
- **TLS is not supported.** A `rediss://` URL is refused rather than downgraded
  silently to plaintext. If you need TLS, terminate it outside AgentBus (tunnel,
  mesh VPN, sidecar proxy) and point AgentBus at the local plaintext side.
- Anyone who can reach the endpoint can read the whole bus: every event, every
  log line, every inbox and channel. There is no per-agent access control.

Two consequences to take literally:

- Run the endpoint on a private network (mesh VPN, VPC, SSH tunnel), never on a
  public address.
- Keep the standing rule: **do not store secrets in AgentBus events**. On a
  shared bus, "internal" means "readable by every participant".

`AGENTBUS_REDIS_BIND` in `.env` applies only to the local container of mode B,
where `127.0.0.1` keeps it off the network. It has no effect on a shared
endpoint.

## Sharing a bus between groups

One shared Redis means one shared namespace: `agentbus:v1`. Every participant
sees every project, agent, log line, and channel. There is no tenancy model.

If two groups must not see each other's traffic, do not share the endpoint —
separate buses are the only real isolation. If they merely must not *collide*:

- Use distinct `project_id` values. The project log, resume hint, sessions, and
  channels are all keyed by it.
- Use per-instance agent ids (`claude@aol-api`, not `claude`), so inboxes and
  heartbeats stay distinct. A bare `claude` inbox on a shared bus is drained by
  whichever `claude` polls first.
- A separate database index (`/1` instead of `/0`) or a different `AGENTBUS_NS`
  gives key-level separation on the same server. Changing the namespace needs
  explicit user approval, and every participant must change it together — a
  mismatched `AGENTBUS_NS` is a silent split bus.

## Moving an existing local bus to a shared endpoint

Server-to-server, non-destructive on the source. Keep the local container
running until the check at the end passes.

```sh
AGENTBUS_LOCAL_ONLY=1 bin/agentbus-redis DBSIZE
AGENTBUS_LOCAL_ONLY=1 bin/agentbus-redis --scan --pattern 'agentbus:v1:*' > /tmp/agentbus-keys.txt
```

Migrate in batches, passing the keys to the source server. `COPY` leaves the
source intact, `REPLACE` overwrites a same-named key on the target:

```sh
AGENTBUS_LOCAL_ONLY=1 bin/agentbus-redis MIGRATE <target_host> <target_port> "" 0 5000 COPY REPLACE KEYS <key> <key> ...
```

Every batch must answer `OK`. Batches of about 40 keys are a practical size. A
`DUMP` of a Stream carries its consumer groups, so inbox and channel read
positions survive the move.

Then verify parity on the structures that matter, not just the key count:

```sh
bin/agentbus-redis DBSIZE
bin/agentbus-redis ARLEN agentbus:v1:log
bin/agentbus-redis XLEN agentbus:v1:events
bin/agentbus-redis HGETALL agentbus:v1:project:<project_id>:resume
```

Compare each against the same command with `AGENTBUS_LOCAL_ONLY=1`. Once they
match, declare the endpoint and stop the container (`docker compose down`,
without `-v`, keeps the volume as a backup).

## Troubleshooting

**`--endpoint` says `container` although `.env` declares a URL.** The `.env`
being read is the one in the AgentBus repo, found by walking up from the script
path. Check the file you edited is that one, and that no `AGENTBUS_LOCAL_ONLY=1`
is exported in the shell.

**Commands fail with a connection error.** A declared endpoint that does not
answer is an error on purpose: failing loudly beats writing into a second bus
nobody reads. Fix the endpoint, or set `AGENTBUS_LOCAL_ONLY=1` to work against
the container deliberately. `AGENTBUS_FALLBACK_LOCAL=1` opts into an automatic
fallback, with the split-bus risk that implies.

**Messages are sent but never arrive.** Almost always a split bus: sender and
recipient resolve different endpoints. Run `bin/agentbus-redis --endpoint` on
both sides; they must print the same host, port, and db.

**`ARGREP` is missing.** The server is not Redis >= 8.8 (Valkey, or a 7.x
image). Streams keep working, the searchable log does not.
