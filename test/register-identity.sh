#!/usr/bin/env bash
set -euo pipefail

# Identity rules of bin/agentbus-register, checked against a throwaway Redis.
# Never touches a declared bus: the endpoint is overridden for every call.

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for tool in redis-server redis-cli; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not on PATH" >&2; exit 0; }
done

port="${AGENTBUS_TEST_PORT:-6399}"
tmp="$(mktemp -d)"
if redis-cli -p "$port" PING >/dev/null 2>&1; then
  echo "port $port is in use; set AGENTBUS_TEST_PORT" >&2
  exit 1
fi
redis-server --port "$port" --bind 127.0.0.1 --save "" --dir "$tmp" >/dev/null &
server=$!
trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT
for _ in $(seq 50); do redis-cli -p "$port" PING >/dev/null 2>&1 && break; sleep 0.1; done

failed=0
check() { # name expected actual
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else
    echo "FAIL $1: expected '$2', got '$3'"; failed=1; fi
}

# reg <dir> [VAR=value ...] [-- register args]
reg() {
  local dir="$tmp/$1"; shift
  local vars=()
  mkdir -p "$dir"
  while (($#)) && [[ "$1" != "--" ]]; do vars+=("$1"); shift; done
  (($#)) && shift
  (cd "$dir" && env -u AGENTBUS_SESSION -u CLAUDE_CODE_SESSION_ID -u HERDR_PANE_ID \
    -u TMUX_PANE -u AGENTBUS_LOCAL_ONLY -u AGENTBUS_NS -u AGENTBUS_STALE \
    AGENTBUS_REDIS_URL="redis://127.0.0.1:$port/0" ${vars[@]+"${vars[@]}"} \
    "$root/bin/agentbus-register" --kind claude --project demo \
    --user miki --host mbp "$@" 2>"$tmp/stderr")
}
id() { echo "claude@demo.miki-mbp.$1"; }
identity() { sed -n 's/^AGENTBUS_AGENT_ID=//p' "$tmp/$1/.agentbus/identity"; }

check "first session"                    "$(id 1)" "$(reg a CLAUDE_CODE_SESSION_ID=s1)"
check "second session, same directory"   "$(id 2)" "$(reg a CLAUDE_CODE_SESSION_ID=s2)"
check "identity file not clobbered"      "$(id 1)" "$(identity a)"
check "first session recovers its id"    "$(id 1)" "$(reg a CLAUDE_CODE_SESSION_ID=s1)"
check "explicit --session, same value"   "$(id 2)" "$(reg a -- --session s2)"
check "--session beats the environment"  "$(id 2)" "$(reg a CLAUDE_CODE_SESSION_ID=s1 -- --session s2)"
check "herdr pane as fallback"           "$(id 3)" "$(reg a HERDR_PANE_ID=w1:p4)"
check "agent session beats the pane"     "$(id 1)" "$(reg a HERDR_PANE_ID=w1:p4 CLAUDE_CODE_SESSION_ID=s1)"
check "tmux pane as fallback"            "$(id 4)" "$(reg a TMUX_PANE=%7)"

redis-cli -p "$port" ZADD agentbus:v1:agents:heartbeat 1 "$(id 1)" >/dev/null
reg a CLAUDE_CODE_SESSION_ID=s2 >/dev/null
check "stale identity file is replaced"  "$(id 2)" "$(identity a)"

check "no session: one id per directory" "$(id 5)" "$(reg b)"
check "no session: says so"              "1" "$(grep -c 'no session detected' "$tmp/stderr")"
check "no session: same id again"        "$(id 5)" "$(reg b)"
check "session does not take that id"    "$(id 6)" "$(reg b CLAUDE_CODE_SESSION_ID=s3)"
check "and names it"                     "1" "$(grep -c "$(id 5) was registered here without a session" "$tmp/stderr")"
check "--session '' opts out"            "$(id 5)" "$(reg b CLAUDE_CODE_SESSION_ID=s3 -- --session "")"

exit "$failed"
