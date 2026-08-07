# AgentBus Bootstrap

AgentBus is the continuity and coordination bus for coding agents: a shared
Redis when one is declared, the local container otherwise.

Before asking the user to restate lost context, check AgentBus.

Canonical docs:

- `AGENTBUS_FOR_AGENTS.md`
- `docs/recovery.md`

Reach Redis through the wrapper. It targets the declared remote endpoint when
there is one and the local docker/podman container otherwise
(`bin/agentbus-redis --endpoint` says which):

```sh
bin/agentbus-redis PING
bin/agentbus-redis ZREVRANGE agentbus:v1:projects:active 0 10 WITHSCORES
bin/agentbus-redis HGETALL agentbus:v1:project:<project_id>:resume
```

When doing meaningful work, register or update an AgentBus session and leave checkpoints.

If AgentBus is unavailable, continue normally and mention it briefly.
