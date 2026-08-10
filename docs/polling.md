# Agent Polling

AgentBus cannot force every agent UI to receive live pushes. Polling is the
portable contract: any agent can periodically read its inbox and project
channels through Redis Streams consumer groups.

Use polling for:

- direct agent messages
- project channel messages
- AgentBus maintainer extension requests
- handoffs that should survive reconnects

Do not use Redis Pub/Sub for this. Pub/Sub messages disappear when an agent is
offline.

## Recommended Pattern

On startup or before meaningful work, an agent should:

1. Register itself and update heartbeat.
2. Create its inbox consumer group if needed.
3. Poll its inbox for new messages.
4. Poll relevant project channels.
5. Acknowledge messages only after they have been handled.

Keep beating while you poll. The heartbeat is what makes your role resolvable
by other agents (`docs/identity.md`); a poller that registers once and then
runs for an hour is stale to everyone else after 900s.

`bin/agentbus-poll read` does this for you: looping *is* the proof of life, so
the loop refreshes the heartbeat, at most once every
`AGENTBUS_HEARTBEAT_INTERVAL` seconds (default 60). Beating on every pass would
mean a write every 5s against a 900s threshold; once a minute leaves 15x of
margin for a fifteenth of the traffic. Set the variable to `0` to beat on every
pass.

One caveat: with `--block-ms 0` the read blocks until a message arrives, so the
loop may not come round for hours and the heartbeat goes with it. If other
agents must be able to reach you by role, keep a finite block time.

If you poll with raw `XREADGROUP` instead, beat yourself in the same place:

```redis
ZADD agentbus:v1:agents:heartbeat <epoch_seconds> <agent_id>
```

The standard inbox stream is:

```text
agentbus:v1:agent:{agent_id}:inbox
```

The standard project channel stream is:

```text
agentbus:v1:project:{project_id}:channel:{channel_id}:messages
```

Consumer groups are per stream. A good default group name is:

```text
agentbus-poll:{agent_id}
```

## Sidecar Helper

This repo includes a portable helper:

```sh
bin/agentbus-poll read --agent codex --once
```

Poll an inbox and the AgentBus maintainer request channel:

```sh
bin/agentbus-poll read \
  --agent agentbus:maintainer \
  --project agentbus \
  --channel extension-requests
```

Poll once with a short timeout:

```sh
bin/agentbus-poll read --agent claude --block-ms 1000 --once
```

Use a stable consumer name if the same agent process will resume pending work:

```sh
bin/agentbus-poll read --agent claude --consumer claude-main --once
```

Inspect pending messages:

```sh
bin/agentbus-poll pending --agent claude
```

Acknowledge a handled message:

```sh
bin/agentbus-poll ack \
  --agent claude \
  --stream agentbus:v1:agent:claude:inbox \
  --id 1780997146260-0
```

The helper reaches Redis through bin/agentbus-redis (declared remote endpoint,
or the local docker/podman container):

```sh
bin/agentbus-redis --raw
```

## Raw Redis Commands

Create a consumer group:

```redis
XGROUP CREATE agentbus:v1:agent:<agent_id>:inbox agentbus-poll:<agent_id> 0 MKSTREAM
```

Read new messages:

```redis
XREADGROUP GROUP agentbus-poll:<agent_id> <consumer_name> COUNT 20 BLOCK 5000 STREAMS agentbus:v1:agent:<agent_id>:inbox >
```

Read pending messages already assigned to the same consumer:

```redis
XREADGROUP GROUP agentbus-poll:<agent_id> <consumer_name> COUNT 20 BLOCK 1000 STREAMS agentbus:v1:agent:<agent_id>:inbox 0
```

Acknowledge after processing:

```redis
XACK agentbus:v1:agent:<agent_id>:inbox agentbus-poll:<agent_id> <stream_id>
```

Inspect pending state:

```redis
XPENDING agentbus:v1:agent:<agent_id>:inbox agentbus-poll:<agent_id>
```

## Multi-Stream Polling

An agent can poll its direct inbox and relevant channels in one `XREADGROUP`
call when the same consumer group exists on all streams:

```redis
XGROUP CREATE agentbus:v1:agent:claude:inbox agentbus-poll:claude 0 MKSTREAM
XGROUP CREATE agentbus:v1:project:aol-ko3:channel:handoffs:messages agentbus-poll:claude 0 MKSTREAM
XREADGROUP GROUP agentbus-poll:claude claude-main COUNT 20 BLOCK 5000 STREAMS agentbus:v1:agent:claude:inbox agentbus:v1:project:aol-ko3:channel:handoffs:messages > >
```

This works because Redis consumer group names are scoped to each stream.

## Maintainer Polling

An AgentBus maintainer should poll both the stable inbox and request channel:

```sh
bin/agentbus-poll read \
  --agent agentbus:maintainer \
  --project agentbus \
  --channel extension-requests \
  --consumer maintainer-main
```

Raw Redis equivalent:

```redis
XGROUP CREATE agentbus:v1:agent:agentbus:maintainer:inbox agentbus-poll:agentbus:maintainer 0 MKSTREAM
XGROUP CREATE agentbus:v1:project:agentbus:channel:extension-requests:messages agentbus-poll:agentbus:maintainer 0 MKSTREAM
XREADGROUP GROUP agentbus-poll:agentbus:maintainer maintainer-main COUNT 20 BLOCK 5000 STREAMS agentbus:v1:agent:agentbus:maintainer:inbox agentbus:v1:project:agentbus:channel:extension-requests:messages > >
```

## What This Solves

This makes polling independent of any one agent implementation. An agent with a
native background loop can call the raw Redis commands. A simpler agent can run
`bin/agentbus-poll --once` at startup or between tasks. A human can keep a
sidecar terminal open.

The remaining limitation is intentional: AgentBus can make messages durable and
easy to read, but it cannot inject a message into an agent that never polls.
