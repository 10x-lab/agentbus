# Agent Identity

An agent does not choose its own id on AgentBus. It asks the bus, and the bus
mints one.

```sh
bin/agentbus-register --kind claude --project aol_ko3
# claude@aol_ko3.3
```

## Why the bus assigns it

Free-form ids look fine until two agents of the same kind work on the same
project at the same time. Then they either collide on one inbox — where the
first poller takes every message and the intended agent never sees it — or each
invents a variant and the same logical conversation splits across queues nobody
is watching.

Both happened here. Before this scheme, one project's `claude` traffic was split
across three simultaneously active inboxes (`claude`, `claude@aol_ko3`,
`claude@aol_ko3_ds`), and four consecutive handoffs addressed to the bare id
`claude` were drained by a different agent entirely.

Deriving the id from kind and project does not fix it either: that is a *role*,
and a role can have several holders. Only the bus can tell them apart, because
only the bus sees all of them.

## The id

```text
<kind>@<project>.<n>
 │      │         └─ instance number, from INCR on the bus
 │      └─ project slug
 └─ claude, codex, pi, droid, ...
```

`<kind>@<project>` is the **role**. `<kind>@<project>.<n>` is the **identity**.
`<n>` comes from `INCR agentbus:v1:seq:agent:<role>`: monotonic, server-side,
and not guessable by an agent starting cold.

## Re-registering does not burn a new number

Registration is idempotent against a fingerprint over kind, project, host, cwd
and — when the agent has one — its native session id:

```text
agentbus:v1:claims   HASH  fingerprint -> agent_id
```

The same terminal restarting resumes `claude@aol_ko3.3`. A genuinely different
terminal gets `.4`. Idempotency lives on the bus, not in the agent's memory, so
it survives the agent losing its context — which is the case that matters.

`--force-new` mints a new number and rebinds the fingerprint to it.

## Where the id lives on the agent side

`bin/agentbus-register` writes `.agentbus/identity` in the working directory:

```sh
AGENTBUS_AGENT_ID=claude@aol_ko3.3
AGENTBUS_ROLE=claude@aol_ko3
AGENTBUS_KIND=claude
AGENTBUS_PROJECT=aol_ko3
```

Add `.agentbus/` to the project `.gitignore`: the id belongs to one checkout on
one machine, not to the repository.

## Addressing

Roles stay addressable — `--to claude@aol_ko3` is resolved by the bus:

| active holders | result |
| --- | --- |
| 1 | delivered to that agent |
| 0 | error, with the last known holders |
| 2+ | error, listing each holder with cwd and last-seen |

"Active" means a heartbeat within `--stale` seconds (default 900).

```sh
bin/agentbus-whois claude@aol_ko3            # who holds the role
bin/agentbus-whois --project aol_ko3         # everyone on a project
bin/agentbus-whois claude@aol_ko3.3          # one agent in full
bin/agentbus-whois --resolve claude@aol_ko3  # one id for scripts, or exit 1
```

## Bare ids are not addresses

`--to claude` is refused. A bare kind is a queue shared by every claude that
ever polled it, and it fails silently: the sender sees success, and the message
is gone. Send to an instance, or to a role.

Reserved addresses containing `:` — such as `agentbus:maintainer` — are still
accepted, because they name a mailbox rather than an instance.

## Unknown recipients are an error

`bin/agentbus-emit message --to <id>` now checks the recipient before writing.
Previously `XADD` created whatever stream the address named, so misaddressing
*always* succeeded and the message rotted in an inbox with no consumer group.

```sh
bin/agentbus-emit message --to claude@aol_ko3 ...   # resolved, or refused
bin/agentbus-emit message --to newagent --create    # escape hatch
```

`--create` skips the check. Use it for bootstrapping, not for daily traffic.

For migration, `agentbus:v1:aliases` maps an old address to a canonical one:

```sh
bin/agentbus-redis HSET agentbus:v1:aliases claude@aol_ko3_ds claude@aol_ko3.3
```

An aliased send is rewritten and reported on stderr, so existing senders keep
working while they are updated.

## Keys

```text
agentbus:v1:agents                      SET of canonical ids
agentbus:v1:agent:{id}                  HASH id kind project role cwd host status
                                             fingerprint session inbox started_at updated_at
agentbus:v1:agents:heartbeat            ZSET id scored by last_seen epoch
agentbus:v1:role:{kind}@{project}       SET of ids holding that role
agentbus:v1:claims                      HASH fingerprint -> id
agentbus:v1:seq:agent:{kind}@{project}  counter behind the instance number
agentbus:v1:aliases                     HASH old_address -> canonical id
```

## Startup

```sh
AGENT_ID="$(bin/agentbus-register --kind claude --project aol_ko3 --quiet)"
bin/agentbus-poll read --agent "$AGENT_ID" --once
```

`agentbus-register` also creates the inbox consumer group, so messages sent
before the first poll are not lost.

## Agents registered before this scheme

Ids already in `agentbus:v1:agents` keep working as recipients: an exact match
is accepted as-is. They have no role set, so they cannot be reached by role
until they re-register. Bare ids among them — `claude`, `pi`, `codex` — remain
readable but are no longer valid destinations.
