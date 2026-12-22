#!/bin/sh
# fleet-ctl.test.sh: what `fleet-ctl spawn` sends to herdr. A stub herdr records
# every call, so no pane, agent or Claude session is created.
#
# Run: sh plugin/tests/conduct/fleet-ctl.test.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
FLEET="$HERE/../../scripts/fleet-ctl"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/repo"
LOG="$TMP/log"

# One log line per call, each argument in brackets. `agent wait` refuses a
# comma-joined --until the way herdr 0.9.5 does. After `pane run`, `agent list`
# holds the new agent from read STUB_LISTED_AT on (default 1); until then rename
# and wait answer agent_not_found at once.
cat >"$TMP/bin/herdr" <<'EOF'
#!/bin/sh
{ for a in "$@"; do printf '[%s]' "$a"; done; echo; } >>"$STUB_LOG"
listed() {
  [ "$(awk '/^\[pane\]\[run\]/ { r = 1 } r && /^\[agent\]\[list\]/ { n++ } END { print n + 0 }' "$STUB_LOG")" -ge "${STUB_LISTED_AT:-1}" ]
}
not_found() { echo '{"error":{"code":"agent_not_found","message":"agent target not found"}}'; exit 1; }
case "$1 $2" in
  "agent list")
    if listed; then echo '{"result":{"agents":[{"name":null,"pane_id":"w9:p1","agent_status":"working"}]}}'; else cat "$STUB_AGENTS"; fi ;;
  "agent rename") listed || not_found; echo "renamed $3 $4" >>"$STUB_LOG" ;;
  "workspace create") echo '{"result":{"root_pane":{"pane_id":"w9:p1"},"workspace":{"workspace_id":"w9"}}}' ;;
  "agent wait")
    listed || not_found
    target=$3
    shift 3
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --until ]; then
        case $2 in
          idle|working|blocked|done|unknown) ;;
          *) echo "invalid agent status: $2 (expected idle, working, blocked, done, or unknown)" >&2; exit 2 ;;
        esac
      fi
      shift
    done
    [ "$target" != "${STUB_MISSING_AGENT:-}" ] || exit 1
    echo "settled $target" >>"$STUB_LOG"
    ;;
esac
exit 0
EOF
# spawn sleeps for the TUI to come up; there is none here.
printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/sleep"
chmod +x "$TMP/bin/herdr" "$TMP/bin/sleep"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }

# spawn [VAR=x ...]: one spawn of org demo at the temp repo.
spawn() {
  rm -f "$LOG"
  OUT=$(env HOME="$TMP/home" PATH="$TMP/bin:$PATH" HERDR_ENV=1 HERDR_BIN_PATH="$TMP/bin/herdr" \
    STUB_LOG="$LOG" STUB_AGENTS="$TMP/agents" "$@" sh "$FLEET" spawn --repo "$TMP/repo" --org demo 2>&1)
  RC=$?
}
field() { printf '%s' "$OUT" | jq -r "$1" 2>/dev/null; }
sent() { grep -F '[pane][run]' "$LOG"; }

echo '{"result":{"agents":[]}}' >"$TMP/agents"
spawn
[ "$RC" -eq 0 ] && [ "$(field .already_running)" = false ] && [ "$(field .name)" = orch-demo ] \
  && ok "spawn reports the new orchestrator" || bad "spawn" "rc=$RC out=$OUT"
[ "$(sent)" = '[pane][run][w9:p1][conduct demo --orient]' ] \
  && ok "spawn types: conduct demo --orient" || bad "pane run" "$(sent)"
sent | grep -q "[\"']" && bad "quotes" "$(sent)" || ok "no quote character goes through pane run"
grep -qxF '[agent][wait][orch-demo][--until][idle][--until][blocked][--until][done][--timeout][600000]' "$LOG" \
  && grep -qxF 'settled orch-demo' "$LOG" \
  && ok "spawn waits for the conductor with repeated --until" || bad "wait" "$(cat "$LOG")"

spawn STUB_MISSING_AGENT=orch-demo
grep -qxF 'settled w9:p1' "$LOG" \
  && ok "no agent under the name: the wait falls back to the pane id" || bad "wait fallback" "$(cat "$LOG")"

spawn STUB_LISTED_AT=4
[ "$RC" -eq 0 ] && grep -qxF 'renamed w9:p1 orch-demo' "$LOG" && grep -qxF 'settled orch-demo' "$LOG" \
  && ok "herdr detects the agent late: spawn waits for it to be listed, then renames and waits" || bad "late detection" "$(cat "$LOG")"

spawn STUB_LISTED_AT=9999
[ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q 'lists no agent in pane w9:p1' && [ "$(grep -cF '[agent][list]' "$LOG")" -le 100 ] \
  && ok "an agent that never shows up: the wait is bounded and stderr says so" || bad "never listed" "rc=$RC out=$OUT"

printf '{"result":{"agents":[{"cwd":"%s","name":"orch-old","pane_id":"w1:p1","workspace_id":"w1"}]}}\n' "$TMP/repo" >"$TMP/agents"
spawn
[ "$RC" -eq 0 ] && [ "$(field .already_running)" = true ] && [ "$(field .name)" = orch-old ] && [ "$(field .pane_id)" = w1:p1 ] \
  && ok "a running orch-* agent at that cwd is reported" || bad "already running" "rc=$RC out=$OUT"
[ "$(cat "$LOG")" = '[agent][list]' ] && ok "and nothing is created" || bad "created anyway" "$(cat "$LOG")"

echo "fleet-ctl: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
