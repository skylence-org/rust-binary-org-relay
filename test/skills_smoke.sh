#!/bin/sh
# Skills smoke: the running daemon serves the org role skills over MCP
# (SEP-2640). Starts its own daemon on a scratch port + db, opens ONE session
# that never reads relay://guide (skill reads must not be guide-gated), then
# checks resources/list, resources/read and skills/list against skills/.
# Requires: cargo build artifact, curl, jq.
set -u
DIR=$(cd "$(dirname "$0")/.." && pwd)
PORT=7498
URL="http://127.0.0.1:$PORT/mcp"
DB=$(mktemp -d)/relay-skills.db
BIN="$DIR/target/debug/org-relay"
[ -x "$BIN" ] || BIN="$DIR/target/release/org-relay"
[ -x "$BIN" ] || { echo "skills: no binary; run cargo build first"; exit 1; }

ORG_RELAY_PORT=$PORT ORG_RELAY_DB="$DB" ORG_RELAY_NUDGE=0 "$BIN" >/dev/null 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null' EXIT
i=0; until curl -s -m 1 "http://127.0.0.1:$PORT/health" | grep -q ok; do
  i=$((i+1)); [ $i -gt 20 ] && { echo "skills: daemon never came up"; exit 1; }; sleep 0.5
done

fail=0
ok() { echo "skills: ok   $1"; }
bad() { echo "skills: FAIL $1: $2"; fail=1; }
# A native jq.exe can write CRLF (the windows-latest runner's does), which
# breaks the list and the byte-for-byte compare below. -b keeps LF.
jq() { command jq -b "$@"; }

H=$(mktemp)
INIT=$(curl -s -m 15 -D "$H" -X POST "$URL" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"extensions":{"io.modelcontextprotocol/skills":{}}},"clientInfo":{"name":"skills-smoke","version":"1"}}}' \
  | sed -n 's/^data: //p' | tail -1)
SID=$(grep -i '^mcp-session-id:' "$H" | tr -d '\r' | awk '{print $2}')
[ -n "$SID" ] || { echo "skills: FAIL no session id ($INIT)"; exit 1; }
PV=$(echo "$INIT" | jq -r '.result.protocolVersion')
call() {
  curl -s -m 15 -X POST "$URL" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -H "Mcp-Session-Id: $SID" -H "Mcp-Protocol-Version: $PV" -d "$1" \
    | sed -n 's/^data: //p' | tail -1
}
call '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null

echo "$INIT" | jq -e '.result.capabilities | tostring | test("skills")' >/dev/null \
  && ok "initialize advertises the skills capability" \
  || bad "capability" "$(echo "$INIT" | jq -c '.result.capabilities')"

want=$(ls "$DIR/skills" | sed 's|.*|skill://&/SKILL.md|' | LC_ALL=C sort | tr '\n' ' ')
got=$(call '{"jsonrpc":"2.0","id":2,"method":"resources/list","params":{}}' \
  | jq -r '.result.resources[].uri | select(startswith("skill://"))' | LC_ALL=C sort | tr '\n' ' ')
[ "$got" = "$want" ] && ok "resources/list names every skills/ dir" || bad "resources/list" "got=[$got] want=[$want]"

for s in $(ls "$DIR/skills"); do
  text=$(call "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"resources/read\",\"params\":{\"uri\":\"skill://$s/SKILL.md\"}}" \
    | jq -r '.result.contents[0].text // empty')
  [ "$text" = "$(cat "$DIR/skills/$s/SKILL.md")" ] || bad "resources/read $s" "bytes differ or empty (len ${#text})"
done
[ $fail -eq 0 ] && ok "resources/read serves each SKILL.md byte-for-byte, guide unread"

SL=$(call '{"jsonrpc":"2.0","id":4,"method":"skills/list","params":{}}')
n=$(echo "$SL" | jq -r '.result.skills | length')
[ "$n" = "$(ls "$DIR/skills" | wc -l | tr -d ' ')" ] && ok "skills/list returns $n skills" || bad "skills/list" "count=$n payload=$(echo "$SL" | head -c 400)"

[ $fail -eq 0 ] && echo "skills: all passed" || exit 1
