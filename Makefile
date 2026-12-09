-include .env
export

AGENTBUS_REDIS_IMAGE ?= redis:8.8.0-alpine
AGENTBUS_REDIS_PORT ?= 6389
AGENTBUS_NS ?= agentbus:v1
AGENTBUS_CONTAINER ?= agentbus-redis

# Container runtime, agnostic to docker/podman. Override with
# AGENTBUS_CONTAINER_RUNTIME. Prefers the runtime that runs the container.
RT := $(shell \
  if [ -n "$$AGENTBUS_CONTAINER_RUNTIME" ]; then echo "$$AGENTBUS_CONTAINER_RUNTIME"; \
  elif command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx $(AGENTBUS_CONTAINER); then echo docker; \
  elif command -v podman >/dev/null 2>&1 && podman ps --format '{{.Names}}' 2>/dev/null | grep -qx $(AGENTBUS_CONTAINER); then echo podman; \
  elif command -v docker >/dev/null 2>&1; then echo docker; \
  elif command -v podman >/dev/null 2>&1; then echo podman; \
  else echo docker; fi)
COMPOSE := $(shell if [ "$(RT)" = podman ] && command -v podman-compose >/dev/null 2>&1; then echo podman-compose; else echo "$(RT) compose"; fi)

# Bus access always goes through the wrapper, which targets the declared remote
# endpoint when there is one and the local container otherwise. up/down/logs
# stay on compose: they manage the local container, not the bus.
REDIS := bin/agentbus-redis

.PHONY: up down restart logs ping cli endpoint init smoke test info runtime emit poll poll-maintainer poll-pending

up:
	$(COMPOSE) up -d

down:
	$(COMPOSE) down

restart:
	$(COMPOSE) restart redis

logs:
	$(COMPOSE) logs -f redis

ping:
	$(REDIS) PING

# Runs on a throwaway local Redis, never on the declared bus.
test:
	test/register-identity.sh

cli:
	$(REDIS)

endpoint:
	@$(REDIS) --endpoint

runtime:
	@echo "runtime=$(RT) compose=$(COMPOSE) container=$(AGENTBUS_CONTAINER)"
	@$(REDIS) --endpoint

init:
	$(REDIS) HSET $(AGENTBUS_NS):meta version 1 redis_image "$(AGENTBUS_REDIS_IMAGE)"
	$(REDIS) XGROUP CREATE $(AGENTBUS_NS):events export-jsonl 0 MKSTREAM || true

smoke:
	$(REDIS) XADD $(AGENTBUS_NS):events '*' ts "$$(date -u +%Y-%m-%dT%H:%M:%SZ)" project agentbus agent make type smoke level info text "hello from stream"
	$(REDIS) ARINSERT $(AGENTBUS_NS):log "{\"ts\":\"$$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"project\":\"agentbus\",\"agent\":\"make\",\"type\":\"smoke\",\"level\":\"info\",\"text\":\"hello from array\"}"
	$(REDIS) ARGREP $(AGENTBUS_NS):log - + MATCH "hello" NOCASE WITHVALUES LIMIT 5

info:
	$(REDIS) INFO server
	$(REDIS) ARINFO $(AGENTBUS_NS):log || true

emit:
	@test -n "$(AGENT)" -a -n "$(PROJECT)" -a -n "$(TEXT)" || (echo "Usage: make emit PROJECT=<id> AGENT=<id> TEXT=<s> [TYPE=<t> INSTANCE=<id> PAYLOAD=<json>]"; exit 2)
	bin/agentbus-emit event --project "$(PROJECT)" --agent "$(AGENT)" --text "$(TEXT)" \
		$(if $(TYPE),--type "$(TYPE)") $(if $(INSTANCE),--instance "$(INSTANCE)") $(if $(PAYLOAD),--payload '$(PAYLOAD)')

poll:
	@test -n "$(AGENT)" || (echo "Usage: make poll AGENT=<agent_id> [PROJECT=<project_id> CHANNEL=<channel_id>]"; exit 2)
	@if [ -n "$(CHANNEL)" ]; then \
		bin/agentbus-poll read --agent "$(AGENT)" --project "$(PROJECT)" --channel "$(CHANNEL)"; \
	else \
		bin/agentbus-poll read --agent "$(AGENT)"; \
	fi

poll-pending:
	@test -n "$(AGENT)" || (echo "Usage: make poll-pending AGENT=<agent_id> [PROJECT=<project_id> CHANNEL=<channel_id>]"; exit 2)
	@if [ -n "$(CHANNEL)" ]; then \
		bin/agentbus-poll pending --agent "$(AGENT)" --project "$(PROJECT)" --channel "$(CHANNEL)"; \
	else \
		bin/agentbus-poll pending --agent "$(AGENT)"; \
	fi

poll-maintainer:
	bin/agentbus-poll read --agent agentbus:maintainer --project agentbus --channel extension-requests --consumer maintainer-main
