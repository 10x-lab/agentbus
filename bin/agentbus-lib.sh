# AgentBus shared shell library. Source this, do not execute it.
#
# Provides one entry point for every AgentBus script:
#
#   agentbus_redis ARGS  -> runs `redis-cli ARGS` against the active endpoint
#   agentbus_endpoint    -> prints "remote <host> <port> <db>" or "container <name>"
#   agentbus_redis_url   -> prints the redis:// URL of the active endpoint
#   agentbus_runtime     -> prints the container runtime binary (docker|podman)
#
# ---------------------------------------------------------------------------
# Endpoint: either a declared remote, or the local docker/podman container.
# ---------------------------------------------------------------------------
# There is no guessing. Exactly two modes:
#
#   A. A remote endpoint is DECLARED, in the environment or in the repo .env:
#        AGENTBUS_REDIS_URL=redis://[:password@]host:port[/db]
#      (or the split form AGENTBUS_REDIS_HOST + AGENTBUS_REDIS_PORT/_DB/_PASSWORD)
#      That endpoint is used. If it does not answer, the command fails loudly —
#      no silent fallback, so nobody writes half the events into a second bus.
#      Set AGENTBUS_FALLBACK_LOCAL=1 to opt into falling back to the container.
#
#   B. Nothing declared: the local container ($AGENTBUS_CONTAINER, default
#      agentbus-redis) is used, exactly as before.
#
# AGENTBUS_LOCAL_ONLY=1 forces mode B even when a remote is declared.
#
# ---------------------------------------------------------------------------
# Client selection
# ---------------------------------------------------------------------------
# For a declared remote: a host redis-cli is used when one is on PATH,
# otherwise redis-cli is borrowed from the agentbus container (it can reach a
# remote host just as well). The local container endpoint always goes through
# `<runtime> exec`.
#
# Container runtime detection order:
#   1. $AGENTBUS_CONTAINER_RUNTIME if set (explicit override)
#   2. the runtime whose running containers include $AGENTBUS_CONTAINER
#      (default agentbus-redis) — handles machines with both installed
#   3. the first of docker / podman that exists on PATH

_AGENTBUS_RT=""
_AGENTBUS_ENDPOINT=""

# Load repo-local .env (AGENTBUS_* only) so per-machine endpoints are declarative.
_agentbus_load_env() {
  [ -n "${_AGENTBUS_ENV_LOADED:-}" ] && return 0
  _AGENTBUS_ENV_LOADED=1
  local dir line key val
  dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" || return 0
  while [ "$dir" != "/" ] && [ ! -f "$dir/.env" ]; do dir="$(dirname "$dir")"; done
  [ -f "$dir/.env" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      AGENTBUS_*=*) ;;
      *) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    val="${val%\"}"; val="${val#\"}"
    val="${val%\'}"; val="${val#\'}"
    # Environment always wins over the file.
    [ -n "$(eval "printf '%s' \"\${$key:-}\"")" ] && continue
    export "$key=$val"
  done < "$dir/.env"
}

agentbus_runtime() {
  if [ -n "$_AGENTBUS_RT" ]; then
    printf '%s' "$_AGENTBUS_RT"
    return 0
  fi

  local container="${AGENTBUS_CONTAINER:-agentbus-redis}" rt

  if [ -n "${AGENTBUS_CONTAINER_RUNTIME:-}" ]; then
    _AGENTBUS_RT="$AGENTBUS_CONTAINER_RUNTIME"
  else
    for rt in docker podman; do
      command -v "$rt" >/dev/null 2>&1 || continue
      if "$rt" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
        _AGENTBUS_RT="$rt"
        break
      fi
    done
    if [ -z "$_AGENTBUS_RT" ]; then
      for rt in docker podman; do
        if command -v "$rt" >/dev/null 2>&1; then
          _AGENTBUS_RT="$rt"
          break
        fi
      done
    fi
  fi

  [ -n "$_AGENTBUS_RT" ] || _AGENTBUS_RT=docker
  printf '%s' "$_AGENTBUS_RT"
}

# _agentbus_cli_probe host port [password] — PING with a short timeout.
_agentbus_cli_probe() {
  local host="$1" port="$2" pass="${3:-}" out rt
  if command -v redis-cli >/dev/null 2>&1; then
    if [ -n "$pass" ]; then
      out="$(redis-cli -h "$host" -p "$port" -a "$pass" --no-auth-warning -t 2 PING 2>/dev/null)"
    else
      out="$(redis-cli -h "$host" -p "$port" -t 2 PING 2>/dev/null)"
    fi
  else
    rt="$(agentbus_runtime)"
    command -v "$rt" >/dev/null 2>&1 || return 1
    if [ -n "$pass" ]; then
      out="$("$rt" exec -i "${AGENTBUS_CONTAINER:-agentbus-redis}" redis-cli -h "$host" -p "$port" -a "$pass" --no-auth-warning -t 2 PING 2>/dev/null </dev/null)"
    else
      out="$("$rt" exec -i "${AGENTBUS_CONTAINER:-agentbus-redis}" redis-cli -h "$host" -p "$port" -t 2 PING 2>/dev/null </dev/null)"
    fi
  fi
  [ "$out" = "PONG" ]
}

# _agentbus_reachable host port [password] — probe, cached for
# AGENTBUS_PROBE_TTL seconds (default 60, 0 disables the cache).
# Only used by the opt-in AGENTBUS_FALLBACK_LOCAL path.
_agentbus_reachable() {
  local host="$1" port="$2" pass="${3:-}" ttl cache mins
  ttl="${AGENTBUS_PROBE_TTL:-60}"
  cache="${TMPDIR:-/tmp}/agentbus-probe-$(id -u)-${host}-${port}"

  if [ "$ttl" != "0" ] && [ -f "$cache" ]; then
    mins="$(awk -v t="$ttl" 'BEGIN{printf "%.4f", t/60}')"
    if find "$cache" -mmin "-$mins" 2>/dev/null | grep -q .; then
      [ "$(cat "$cache" 2>/dev/null)" = "up" ]
      return $?
    fi
  fi

  if _agentbus_cli_probe "$host" "$port" "$pass"; then
    printf 'up' > "$cache" 2>/dev/null || true
    return 0
  fi
  printf 'down' > "$cache" 2>/dev/null || true
  return 1
}

# _agentbus_resolve — resolve the endpoint once per process into globals:
#   _AGENTBUS_KIND  remote|container
#   _AGENTBUS_HOST _AGENTBUS_PORT _AGENTBUS_DB _AGENTBUS_PASS  (remote only)
_agentbus_resolve() {
  [ -n "$_AGENTBUS_ENDPOINT" ] && return 0
  _agentbus_load_env

  local url host port db pass rest

  if [ "${AGENTBUS_LOCAL_ONLY:-0}" != "1" ]; then
    url="${AGENTBUS_REDIS_URL:-}"
    host=""; port=""; db=""; pass=""

    if [ -n "$url" ]; then
      # No TLS support: the wrapper never passes --tls, so accepting rediss://
      # would silently downgrade to a plaintext connection. Refuse instead.
      case "$url" in
        rediss://*)
          echo "agentbus: rediss:// is not supported (no TLS in the wrapper); use redis:// on a private network, or terminate TLS outside AgentBus" >&2
          return 1
          ;;
      esac
      rest="${url#redis://}"
      case "$rest" in
        */*) db="${rest##*/}"; rest="${rest%%/*}" ;;
      esac
      case "$rest" in
        *@*) pass="${rest%@*}"; pass="${pass#*:}"; rest="${rest##*@}" ;;
      esac
      host="${rest%%:*}"
      port="${rest##*:}"
      [ "$port" = "$host" ] && port=""
    else
      host="${AGENTBUS_REDIS_HOST:-}"
      port="${AGENTBUS_REDIS_PORT_REMOTE:-}"
      db="${AGENTBUS_REDIS_DB:-}"
      pass="${AGENTBUS_REDIS_PASSWORD:-}"
    fi

    if [ -n "$host" ]; then
      _AGENTBUS_KIND="remote"
      _AGENTBUS_HOST="$host"
      _AGENTBUS_PORT="${port:-6379}"
      _AGENTBUS_DB="${db:-0}"
      _AGENTBUS_PASS="$pass"
      _AGENTBUS_ENDPOINT="remote $_AGENTBUS_HOST $_AGENTBUS_PORT $_AGENTBUS_DB"

      # A declared endpoint that does not answer is an error, not a reason to
      # quietly write somewhere else. Opt in to the fallback explicitly.
      if [ "${AGENTBUS_FALLBACK_LOCAL:-0}" = "1" ] &&
         ! _agentbus_reachable "$_AGENTBUS_HOST" "$_AGENTBUS_PORT" "$_AGENTBUS_PASS"; then
        echo "agentbus: declared endpoint ${_AGENTBUS_HOST}:${_AGENTBUS_PORT} unreachable, falling back to the local container" >&2
        _AGENTBUS_KIND="container"
        _AGENTBUS_ENDPOINT="container ${AGENTBUS_CONTAINER:-agentbus-redis}"
      fi
      return 0
    fi
  fi

  _AGENTBUS_KIND="container"
  _AGENTBUS_ENDPOINT="container ${AGENTBUS_CONTAINER:-agentbus-redis}"
  return 0
}

# agentbus_endpoint — prints "remote <host> <port> <db>" or "container <name>".
agentbus_endpoint() {
  _agentbus_resolve
  printf '%s' "$_AGENTBUS_ENDPOINT"
}

# agentbus_redis_url — redis:// URL of the active endpoint (password omitted).
agentbus_redis_url() {
  _agentbus_resolve
  if [ "$_AGENTBUS_KIND" = "remote" ]; then
    printf 'redis://%s:%s/%s' "$_AGENTBUS_HOST" "$_AGENTBUS_PORT" "$_AGENTBUS_DB"
  else
    printf 'redis://127.0.0.1:%s/0' "${AGENTBUS_REDIS_PORT:-6389}"
  fi
}

# agentbus_redis [redis-cli args...] — run redis-cli against the active endpoint.
# Uses -i on container exec so callers can pipe stdin (EVAL scripts, payloads).
agentbus_redis() {
  local rt
  _agentbus_resolve

  if [ "$_AGENTBUS_KIND" = "remote" ]; then
    if [ -n "$_AGENTBUS_PASS" ]; then
      set -- -h "$_AGENTBUS_HOST" -p "$_AGENTBUS_PORT" -n "$_AGENTBUS_DB" \
             -a "$_AGENTBUS_PASS" --no-auth-warning "$@"
    else
      set -- -h "$_AGENTBUS_HOST" -p "$_AGENTBUS_PORT" -n "$_AGENTBUS_DB" "$@"
    fi
    if command -v redis-cli >/dev/null 2>&1; then
      redis-cli "$@"
      return $?
    fi
    rt="$(agentbus_runtime)"
    if ! command -v "$rt" >/dev/null 2>&1; then
      echo "agentbus: no redis-cli on PATH and no container runtime to borrow one from" >&2
      return 2
    fi
    "$rt" exec -i "${AGENTBUS_CONTAINER:-agentbus-redis}" redis-cli "$@"
    return $?
  fi

  rt="$(agentbus_runtime)"
  if ! command -v "$rt" >/dev/null 2>&1; then
    echo "agentbus: no container runtime found (docker or podman); set AGENTBUS_CONTAINER_RUNTIME" >&2
    return 2
  fi
  "$rt" exec -i "${AGENTBUS_CONTAINER:-agentbus-redis}" redis-cli "$@"
}
