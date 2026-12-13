# Agent Identity

An agent does not choose its own id on AgentBus. It asks the bus, and the bus
mints one.

```sh
bin/agentbus-register --kind claude --project aol_ko3
# claude@aol_ko3.miki-mbp.1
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
claude@aol_ko3.miki-mbp.1
  │       │      │    │  └─ instance number, from INCR on the bus
  │       │      │    └─ host
  │       │      └─ user
  │       └─ project slug
  └─ kind: claude, codex, pi, droid, ...
```

`<kind>@<project>` is the **role**. The full string is the **identity**.
`<n>` comes from `INCR agentbus:v1:seq:agent:<role>.<origin>`: monotonic,
server-side, and not guessable by an agent starting cold.

## Why user and host, and not the IP

The origin segment exists so a human can tell, reading a log line, that
`claude@aol_ko3.miki-mbp.1` and `claude@aol_ko3.pippo-thinkpad.1` are two
different people's agents on the same project.

The user name and the host name do that job and survive a change of network.
An IP does not: a new DHCP lease, a different wifi, a renumbered tunnel, and an
id built on the address would either mint a new identity — the exact failure
this scheme exists to prevent — or keep encoding an address that is no longer
true. An id that lies about where you are is worse than an id that stays quiet
about it.

So the IP and the uid are **metadata**, written on every registration:

```sh
$ bin/agentbus-whois --project aol_ko3
ID                          STATUS  LAST SEEN  USER   IP            CWD
claude@aol_ko3.miki-mbp.1   active  12s ago    miki   192.0.2.15    /Users/miki/aol_ko3
claude@aol_ko3.pippo-tp.1   active  4s ago     pippo  192.0.2.31    /home/pippo/aol_ko3
```

That column is current, because it is refreshed rather than frozen into a name.

`--user <name>` filters the listing to one person's agents.

## Re-registering does not burn a new number

Registration is idempotent against a fingerprint over kind, project, user, uid,
host, cwd and session. The IP is deliberately not part of it: changing network
must not change who you are.

```text
agentbus:v1:claims   HASH  fingerprint -> agent_id
```

The same session registering again, after a compaction or a resume, recovers
`claude@aol_ko3.miki-mbp.1`. Another session gets `.2`, even in the same
directory. Idempotency lives on the bus, not in the agent's memory, so it
survives the agent losing its context — which is the case that matters.

## Two agents in one directory

The session is the only thing that tells them apart, so `agentbus-register`
detects it instead of relying on the agent to pass it. The first of these that
is set wins:

| source | set by |
| --- | --- |
| `--session <id>` | the caller |
| `AGENTBUS_SESSION` | the caller |
| `CLAUDE_CODE_SESSION_ID` | Claude Code |
| `HERDR_PANE_ID` | herdr |
| `TMUX_PANE` | tmux |

This was optional at first, and it failed the way optional things do. On
2026-09-22 a helper registered from the same checkout as its coordinator,
without `--session`, and was given the coordinator's id and inbox.

With no session at all, identity falls back to one id per directory, and
registration says so on stderr. `--session ""` asks for that on purpose.

A brand new session in the same terminal is a new agent with a new number. The
old id keeps its inbox, and stops being an active holder once its heartbeat goes
stale. Subagents that inherit their parent's session share its id: give them
`--session` if they need their own inbox.

An id claimed before sessions were detected is not taken over, because it may
belong to an agent that is still running. Registration names it on stderr, so
its inbox can be checked.

`--force-new` mints a new number and rebinds the fingerprint to it.

## Where the id lives on the agent side

`bin/agentbus-register` writes `.agentbus/identity` in the working directory:

```sh
AGENTBUS_AGENT_ID=claude@aol_ko3.miki-mbp.1
AGENTBUS_ROLE=claude@aol_ko3
AGENTBUS_ORIGIN=miki-mbp
AGENTBUS_KIND=claude
AGENTBUS_PROJECT=aol_ko3
```

The file holds one id, so it cannot speak for several agents in one directory. A
second agent does not overwrite it while the first is alive (heartbeat within
900 seconds, or `AGENTBUS_STALE`). Keep your id from the command's output, or
run `agentbus-register` again to recover it.

Add `.agentbus/` to the project `.gitignore`: the id belongs to one checkout on
one machine, not to the repository.

## Addressing

Roles stay addressable — `--to claude@aol_ko3` is resolved by the bus:

| active holders | result |
| --- | --- |
| 1 | delivered to that agent |
| 0, and one known holder | delivered to it, with a note on stderr |
| 0, and several known holders | error, with the last known holders |
| 2+ | error, listing each holder with cwd and last-seen |

"Active" means a heartbeat within `--stale` seconds (default 900).

A silent heartbeat is not proof that an agent is gone, and inboxes are durable:
when a role has exactly one holder, resolving to it lets the message wait in
that inbox instead of pushing the sender back to guessing an address. Where
there is a genuine choice — two or more candidates — resolution still fails
loudly. `--strict` disables the fallback for callers that want liveness, not
delivery.

The heartbeat is refreshed wherever an agent gives evidence of being alive:

| agent shape | what beats | when |
| --- | --- | --- |
| Stop hook with `--id` | `bin/agentbus-hook stop` | every turn, enabled or not |
| polling loop | `bin/agentbus-poll read` | every 60s of looping |
| anything else | the agent itself | `ZADD ...:agents:heartbeat` |

`AGENTBUS_HEARTBEAT_INTERVAL` sets the poll-loop rate. An agent that registers
once and never beats again becomes unreachable by role after `--stale`
seconds while still working — the failure the fallback above softens but does
not fix.

```sh
bin/agentbus-whois claude@aol_ko3               # who holds the role
bin/agentbus-whois --project aol_ko3            # everyone on a project
bin/agentbus-whois --project aol_ko3 --user pippo  # only pippo's agents
bin/agentbus-whois claude@aol_ko3.miki-mbp.1    # one agent in full
bin/agentbus-whois --resolve claude@aol_ko3     # one id for scripts, or exit 1
bin/agentbus-whois --resolve --strict claude@aol_ko3  # require a live holder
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
bin/agentbus-redis HSET agentbus:v1:aliases claude@aol_ko3_ds claude@aol_ko3.miki-mbp.1
```

An aliased send is rewritten and reported on stderr, so existing senders keep
working while they are updated.

## Keys

```text
agentbus:v1:agents                      SET of canonical ids
agentbus:v1:agent:{id}                  HASH id kind project role origin user uid ip
                                             cwd host status fingerprint session
                                             inbox started_at updated_at
agentbus:v1:agents:heartbeat            ZSET id scored by last_seen epoch
agentbus:v1:role:{kind}@{project}       SET of ids holding that role
agentbus:v1:claims                      HASH fingerprint -> id
agentbus:v1:seq:agent:{role}.{origin}   counter behind the instance number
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

## Portability

`id -un`, `id -u` and `hostname` behave the same on Linux, macOS, WSL and Git
Bash, so the origin is computed identically everywhere the shell scripts run.
The IP probe tries `ip route get`, then `route` with `ipconfig getifaddr`, then
a Python UDP socket, and falls back to `0.0.0.0` — it never blocks and never
sends a packet.

Segments are lowercased and reduced to `[a-z0-9_-]`, so a host called
`Anya's MacBook` becomes `anya-s-macbook` and an id stays parseable on `@`
and `.`.
