#!/bin/sh
# Two devices, end to end: one daemon on two scratch ports with a scratch db.
# (1) laptop -> Mac: a wait on the local port is woken by a send from the
# remote port. (2) Mac -> laptop: the other way round. (3) the same over plain
# POST /send, which is what scripts on the other device use. The Host header
# carries the tunnel's name, so no DNS is needed. The refusals are in
# tests/remote.rs. Exit 0 = all held. Requires: cargo build artifact, curl, jq.
set -u
DIR=$(cd "$(dirname "$0")/.." && pwd)
PORT=7495
RPORT=7496
HOST=relay.example.test
TOKEN=0123456789abcdef0123456789abcdef
WORK=$(mktemp -d)
BIN="$DIR/target/debug/org-relay"
[ -x "$BIN" ] || BIN="$DIR/target/release/org-relay"
[ -x "$BIN" ] || { echo "remote: no binary; run cargo build first"; exit 1; }

(umask 077; printf '{"port":%s,"host":"%s","devices":{"laptop":"%s"}}' "$RPORT" "$HOST" "$TOKEN" > "$WORK/remote.json")
ORG_RELAY_PORT=$PORT ORG_RELAY_DB="$WORK/relay.db" ORG_RELAY_NUDGE=0 "$BIN" >/dev/null 2>"$WORK/stderr" &
SRV=$!
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT

mac() { path=$1; shift; curl -s -m 60 "http://127.0.0.1:$PORT$path" "$@"; }
laptop() {
  path=$1; shift
  curl -s -m 60 "http://127.0.0.1:$RPORT$path" -H "Host: $HOST" -H "Authorization: Bearer $TOKEN" "$@"
}
i=0; until laptop /health | grep -q '"ok"' && mac /health | grep -q ok; do
  i=$((i+1)); [ $i -gt 20 ] && { echo "remote: daemon never came up: $(cat "$WORK/stderr")"; exit 1; }; sleep 0.5
done
fail=0
err() { echo "remote: FAIL $*"; fail=1; }

post() { # $1=side $2=sid $3=body -> payload on stdout
  "$1" /mcp -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H "Mcp-Session-Id: $2" -d "$3" | sed -n 's/^data: //p' | tail -1
}
session() { # $1=side -> session id with the guide read
  "$1" /mcp -D "$WORK/hdrs" -o /dev/null -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}'
  sid=$(grep -i '^mcp-session-id:' "$WORK/hdrs" | tr -d '\r' | awk '{print $2}')
  post "$1" "$sid" '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
  post "$1" "$sid" '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"relay_guide","arguments":{}}}' >/dev/null
  echo "$sid"
}
await() { # $1=side $2=sid $3=agent
  post "$1" "$2" "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"relay_await\",\"arguments\":{\"agent\":\"$3\",\"timeout_s\":30}}}"
}
send() { # $1=side $2=sid $3=sender $4=to $5=body
  post "$1" "$2" "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"relay_send\",\"arguments\":{\"sender\":\"$3\",\"to\":\"$4\",\"kind\":\"peer\",\"body\":\"$5\"}}}"
}
covered() { # $1=name: until the daemon counts it as awaiting
  i=0; until mac /status | jq -e --arg n "$1" '.awaiting | index($n) != null' >/dev/null; do
    i=$((i+1)); [ $i -gt 40 ] && { err "$1 never awaited"; return; }; sleep 0.25
  done
}
M=$(session mac); L=$(session laptop)
[ -n "$M" ] && [ -n "$L" ] || err "no session (mac=[$M] laptop=[$L])"

echo "remote: phase 1 (laptop wakes the Mac)"
await mac "$M" orch-foo > "$WORK/mac-wait" & W=$!
covered orch-foo
send laptop "$L" orch-foo orch-foo from-laptop | grep -q '"live_await":true' || err "laptop send saw no waiter"
wait $W
got=$(jq -r '.result.structuredContent.messages[0] | "\(.sender) \(.body)"' "$WORK/mac-wait")
[ "$got" = "orch-foo@laptop from-laptop" ] || err "Mac got [$got]"

echo "remote: phase 2 (the Mac wakes the laptop)"
await laptop "$L" orch-foo > "$WORK/laptop-wait" & W=$!
covered orch-foo@laptop
send mac "$M" orch-foo orch-foo@laptop from-mac | grep -q '"live_await":true' || err "Mac send saw no waiter"
wait $W
got=$(jq -r '.result.structuredContent.messages[0] | "\(.sender) \(.recipient) \(.body)"' "$WORK/laptop-wait")
[ "$got" = "orch-foo orch-foo@laptop from-mac" ] || err "laptop got [$got]"

echo "remote: phase 3 (plain /send from the laptop)"
await mac "$M" orch-bar > "$WORK/mac-wait" & W=$!
covered orch-bar
laptop /send -d '{"sender":"ci","to":"orch-bar","kind":"job","body":"rc=0"}' | grep -q '"live_await":true' || err "/send saw no waiter"
wait $W
got=$(jq -r '.result.structuredContent.messages[0] | "\(.sender) \(.body)"' "$WORK/mac-wait")
[ "$got" = "ci@laptop rc=0" ] || err "Mac got [$got]"

if [ "$fail" = 0 ]; then echo "remote: OK (laptop wakes Mac, Mac wakes laptop, plain /send)"; else echo "remote: FAILED"; exit 1; fi
