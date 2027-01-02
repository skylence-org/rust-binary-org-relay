#!/bin/sh
# Stop hook: anti-idle gate. A session that put Herdr org state in flight may
# not end its turn without confirming follow-up. Blocks the first stop after
# each fingerprint change (stop_hook_active passes the stop right after a
# block), so it costs one extra turn per change, not a loop.
#
# Two rules, both field-driven (2026-07-21):
#   PREMISE FOLLOWS EVIDENCE. org-lane-mark.sh records dispatch and wait
#     separately, so a session that only armed a lifecycle wait is never told it
#     dispatched workers.
#   SETTLE. An answered sweep does not re-fire until org state actually moves.
#     The marker's fingerprint IS the state: any new dispatch or wait appends a
#     line, moves the fingerprint, and re-arms the sweep.
#   RELAY BACKLOG (2026-08-04, paddle-GDPR stall): unconsumed relay messages
#     for this pane's agent fold into the fingerprint, so a stop onto a
#     non-empty queue re-fires the sweep once per backlog change — the 15:24Z
#     stall turn ended onto a settled fingerprint while [DONE]/[BLOCKER]
#     messages rotted for 3h23m.
#   AWAIT COVERAGE (org-relay 1.0; LANES IN FLIGHT ONLY since marketplace#2):
#     with a lane in flight — a marker line `dispatch <todo> <name>` the relay
#     holds no `doorbell` ([DONE]) for since, from either key — a stop while
#     this agent holds no live relay_await (GET /status .awaiting, no MCP
#     handshake needed) re-blocks once with the arm-coverage instruction, the
#     mechanical form of L6. With every dispatched lane done, coverage is
#     neither asked for nor part of the fingerprint: an idle orchestrator arms
#     nothing (marketplace#1).
#   KEYLESS LINES (0.1.6, narrowed 0.1.7): a dispatch line with no key can
#     never be matched to a doorbell, so it counts as in flight only while
#     `herdr agent list` shows an unfinished LANE in this workspace
#     (HERDR_WORKSPACE_ID, else this pane's own): a named agent on another
#     pane that has not rung its own [DONE] doorbell since the newest
#     dispatch line, whatever its idle/done status (herdr `done` is idle plus
#     unseen output). Unnamed operator panes and finished workers never hold
#     it (12/12 complete, no worker alive, gate still demanding an await:
#     skyway #550 session; reviews of PR #8 M3 and PR #9 I2/M1/M3).
#   GONE AGENTS (0.1.7, review M4): a keyed line whose agent name is no
#     longer listed is done; a lane that died without a doorbell is the
#     waker's to report, and a `herdr agent start` of a non-lane agent never
#     sends one. Only a list that parsed AND lists this pane's own agent is
#     trusted for either rule; a partial one (herdr rehydrating) is unknown.
#     Fail-open: an unreachable daemon never blocks a stop; an unreadable
#     relay DB counts every dispatch as in flight.
#   QUIET (0.1.10): the block reason opens with an output contract (an empty
#   sweep's whole reply is `Sweep clean.`, anything else one `Sweep:` line;
#   never the checklist). DRAINED = nothing in flight and a
#     KNOWN backlog (this pane's agent named, relay DB read): at backlog 0 the
#     fingerprint is the dispatch lines only, so a stop that only follows new
#     lifecycle `wait` lines settles; at backlog > 0 it is the whole marker,
#     so a wait line still re-blocks with RELAY BACKLOG (quiet only at
#     backlog 0). The in-flight-to-done edge still blocks once (its
#     fingerprint differs from every in-flight one: the drain sweep, where an
#     unreaped agent, an unposted verdict or a crashed lane shows), a new
#     dispatch line or any backlog change still blocks, and an unknown
#     backlog keeps the 0.1.9 fingerprint. Every evaluated stop writes its
#     fingerprint before comparing (audit-herdr-pr20 C1); a stop_hook_active
#     stop exits before that and records nothing.
#   BACKLOG IDENTITY (0.1.14, issue #21): the backlog part of the fingerprint
#     is the unconsumed count PLUS the highest unconsumed message id, never
#     the count alone. A stop_hook_active stop still records nothing (writing
#     there would settle a NO AWAIT COVERAGE state the continuation itself
#     created), so a continuation that consumes the blocked-on message and a
#     NEW message landing before the next stop used to leave the count, and
#     so the fingerprint, unchanged: the new message got no block. A new
#     message always carries a higher id, so it always moves the fingerprint.
command -v jq >/dev/null 2>&1 || exit 0
input=$(cat)
active=$(printf '%s' "$input" | jq -r '.stop_hook_active // false')
sid=$(printf '%s' "$input" | jq -r '.session_id // empty')
[ "$active" = "true" ] && exit 0
marker="/tmp/claude-herdr-org-lanes-$sid"
{ [ -n "$sid" ] && [ -f "$marker" ]; } || exit 0

backlog=""; me=""; my_ws=""; covered=""; agents_json=""
relay_db="$HOME/.config/herdr/org-relay/relay.db"
[ -n "${HERDR_PANE_ID:-}" ] && agents_json=$("${HERDR_BIN_PATH:-herdr}" agent list 2>/dev/null)
# herdr can lose the name of a lane that still works (#60); sessions.tsv has it, by the
# session id. Without this the lane would read as gone, and so as done.
if [ -n "$agents_json" ] && [ -f "${HERDR_ORG_ROOT:-}/sessions.tsv" ]; then
  named=$(printf '%s' "$agents_json" | jq -c --rawfile tsv "$HERDR_ORG_ROOT/sessions.tsv" '
    ($tsv | split("\n") | map(split("\t") | select(length > 2) | {key: (.[2] | ascii_downcase), value: .[1]}) | from_entries) as $name
    | .result.agents[]? |= (if (.name // "") == "" then .name = $name[.agent_session.value // "" | ascii_downcase] else . end)' 2>/dev/null) \
    && [ -n "$named" ] && agents_json=$named
fi
# This pane's own agent: who "me" is, and which workspace "this workspace" is
# when HERDR_WORKSPACE_ID is not in the env (review M3: an unset id must not
# widen the liveness view to every workspace on the box).
if [ -n "${HERDR_PANE_ID:-}" ] && [ -n "$agents_json" ]; then
  me=$(printf '%s' "$agents_json" | jq -r --arg p "$HERDR_PANE_ID" '.result.agents[]? | select(.pane_id==$p) | .name // empty' 2>/dev/null | head -1)
  my_ws=$(printf '%s' "$agents_json" | jq -r --arg p "$HERDR_PANE_ID" '.result.agents[]? | select(.pane_id==$p) | .workspace_id // empty' 2>/dev/null | head -1)
fi
ws="${HERDR_WORKSPACE_ID:-${my_ws:-}}"
if [ -n "$me" ] && [ -f "$relay_db" ] && command -v sqlite3 >/dev/null 2>&1; then
  me_sql=$(printf '%s' "$me" | sed "s/'/''/g")
  backlog=$(sqlite3 -readonly "$relay_db" "SELECT COUNT(*) FROM messages WHERE recipient='$me_sql' AND consumed_at IS NULL;" 2>/dev/null)
  top_id=$(sqlite3 -readonly "$relay_db" "SELECT COALESCE(MAX(id), 0) FROM messages WHERE recipient='$me_sql' AND consumed_at IS NULL;" 2>/dev/null)
  status_json=$(curl -s -m 2 "http://127.0.0.1:${ORG_RELAY_PORT:-7431}/status" 2>/dev/null)
  if [ -n "$status_json" ]; then
    covered=$(printf '%s' "$status_json" | jq -r --arg a "$me" '.awaiting // [] | if index($a) then 1 else 0 end' 2>/dev/null)
  fi
fi
# Unfinished lanes on other panes of this workspace (workers split into the
# orchestrator's own): named, and not idle or done after their own [DONE]
# doorbell since the NEWEST dispatch line (herdr `done` is idle plus unseen
# output, so a mid-lane worker whose turn ended reads `done` too: review I2;
# a previous round's [DONE] does not finish a re-dispatched worker: M1).
# Names of every listed agent feed the gone-agent rule. Both are trusted only
# when the list parsed AND lists this pane's own agent: a partial list during
# a herdr rehydrate must not end keyed lanes (M2). Otherwise empty: unknown.
others=""; listed=""; agents_ok=0
last_ts=$(awk '$2 == "dispatch" { t = $1 } END { print t }' "$marker")
if [ -n "$me" ] && printf '%s' "$agents_json" | jq -e '.result.agents' >/dev/null 2>&1; then
  agents_ok=1
  listed=$(printf '%s' "$agents_json" | jq -r '.result.agents[]? | .name // empty' 2>/dev/null)
  others=0
  cand=$(printf '%s' "$agents_json" | jq -r --arg p "${HERDR_PANE_ID:-}" --arg w "$ws" '.result.agents[]? | select(.pane_id != $p and ($w == "" or .workspace_id == $w)) | select((.name // "") != "") | "\(.agent_status // "-") \(.name)"' 2>/dev/null)
  while read -r st nm; do
    [ -n "$nm" ] || continue
    case "$st" in
      idle|done)
        if [ -f "$relay_db" ] && command -v sqlite3 >/dev/null 2>&1; then
          nm_sql=$(printf '%s' "$nm" | sed "s/'/''/g")
          rang=$(sqlite3 -readonly "$relay_db" "SELECT COUNT(*) FROM messages WHERE sender='$nm_sql' AND kind='doorbell' AND ts >= '$last_ts';" 2>/dev/null </dev/null)
          [ "${rang:-0}" -gt 0 ] 2>/dev/null && continue
        fi
        ;;
    esac
    others=$((others + 1))
  done <<EOF
$cand
EOF
fi
# Each marker line `<ts> dispatch <todo> <name>` is in flight until the relay
# holds a `doorbell` whose sender is that lane's todo slug or its agent name
# (`-` = unknown; older lines carry one field or none) stamped at or after the
# line's own stamp (both ISO-8601 UTC, so string order is time order; a blocker
# does not end the flight; a re-dispatch is a new line). A failed query or no
# readable relay DB: in flight. A line with no key: in flight while another
# unfinished lane is alive (or herdr is unreadable), done once none is. A
# line whose agent name herdr no longer lists: done.
in_flight=0
if grep -Eq ' dispatch( |$)' "$marker" 2>/dev/null; then
  if ! { [ -f "$relay_db" ] && command -v sqlite3 >/dev/null 2>&1; }; then
    in_flight=1
  else
    while read -r since ev todo name; do
      [ "$ev" = "dispatch" ] || continue
      keys=""
      for k in "$todo" "$name"; do
        case "$k" in
          ""|-) ;;
          *) keys="${keys:+$keys,}'$(printf '%s' "$k" | sed "s/'/''/g")'" ;;
        esac
      done
      if [ -z "$keys" ]; then
        [ "${others:-1}" = "0" ] || { in_flight=1; break; }
        continue
      fi
      if [ "$agents_ok" = 1 ] && [ "$name" != "-" ] && [ -n "$name" ] && ! printf '%s\n' "$listed" | grep -Fxq -- "$name"; then
        continue
      fi
      done_n=$(sqlite3 -readonly "$relay_db" "SELECT COUNT(*) FROM messages WHERE sender IN ($keys) AND kind='doorbell' AND ts >= '$since';" 2>/dev/null </dev/null)
      [ "${done_n:-0}" -gt 0 ] 2>/dev/null || { in_flight=1; break; }
    done < "$marker"
  fi
fi
# Test hook: the in-flight verdict for shapes whose coverage line cannot show
# (no `me`, so no coverage is ever asked for).
[ -n "${ORG_STOP_GATE_DEBUG:-}" ] && echo "org-stop-gate: in_flight=$in_flight others=${others:-unknown} agents_ok=$agents_ok ws=${ws:-all}" >&2
cov_fp=""
[ "$in_flight" = "1" ] && cov_fp="${covered:+-c$covered}"
case "$backlog" in ''|*[!0-9]*) backlog_known=0 ;; *) backlog_known=1 ;; esac
# Backlog key: count plus newest unconsumed id (issue #21); an unreadable id
# leaves the count alone, as before.
bkey="$backlog"
case "${top_id:-}" in ''|*[!0-9]*|0) ;; *) [ "$backlog_known" = 1 ] && bkey="$backlog.$top_id" ;; esac
if [ "$in_flight" = "0" ] && [ -n "$me" ] && [ "$backlog_known" = 1 ]; then
  # DRAINED: at backlog 0, wait lines leave this fingerprint unchanged; at
  # backlog > 0 the whole marker keys it. Dispatch lines and the backlog count
  # always move it. The `d-` prefix never equals an in-flight one.
  fp="d-$({ if [ "$backlog" = 0 ]; then grep -E ' dispatch( |$)' "$marker"; else cat "$marker"; fi; } 2>/dev/null | cksum | awk '{print $1 "-" $2}')-b$bkey"
else
  fp="$(cksum < "$marker" | awk '{print $1 "-" $2}')${bkey:+-b$bkey}$cov_fp"
fi
seen="/tmp/claude-herdr-org-sweep-$sid"
prev=$(cat "$seen" 2>/dev/null)
printf '%s' "$fp" > "$seen"
[ "$prev" = "$fp" ] && exit 0

if grep -Eq ' dispatch( |$)' "$marker" 2>/dev/null; then
  premise="this session dispatched Herdr workers"
else
  premise="this session armed Herdr org state (lifecycle waits; no worker dispatch recorded)"
fi

relay_line=""
if [ -n "$backlog" ] && [ "$backlog" -gt 0 ] 2>/dev/null; then
  relay_line="RELAY BACKLOG: $backlog unconsumed relay message(s) queued for '$me' — relay_inbox(agent: $me), act, consume, and end the turn; arm coverage only if a lane is still in flight (the next line says when). "
fi
if [ "$covered" = "0" ] && [ "$in_flight" = "1" ]; then
  relay_line="${relay_line}NO AWAIT COVERAGE: a dispatched lane has sent no [DONE] doorbell yet and '$me' holds no live relay_await — arm ONE long relay_await(agent: $me, timeout_s: 1800) as the LAST call before idling (L6); with every lane done this line does not appear and an idle session arms nothing. "
fi

contract="OUTPUT CONTRACT: do this sweep with tool calls, then reply in chat. Nothing found: the whole reply is exactly \`Sweep clean.\` and nothing else (no recap, table, link or second sentence). Something fixed, or a question or incident to raise: one line \`Sweep: <fixes, ;-joined>\`, plus the **Questions** block or the question tool when check (4) applies, plus any incident line the skill requires. Never print the checklist or its answers. "
reason="ANTI-IDLE FINGERPRINT SWEEP ($premise; post-compaction: re-invoke your role skill FIRST), against live reads (board list + herdr agent list), not memory: (1) idle/done/blocked worker with no verdict? read it, post the verdict on its lane todo; it waits on something outside it (review, CI, gate, operator) and holds no relay_await? park it, one lane at a time, by the PARK clause: dispatch-worker --park (L4); (2) live agent whose lane todo is verified or complete? unregister and reap it (L6, L4), settle lane tree + branch per merge state (L5); (3) working agent with no waker registration, armed wait, or written re-check plan? register, arm, or write it (L6); (4) blocking operator question unposted? inbox pad plus one line under Questions; (5) anything you are about to assert that a board/agent read would contradict? correct it (L15). Detail: the orchestrator skill's WAKE, ACCEPT SEQUENCE and L4-L6."
# jq builds the payload so the reason is JSON-escaped rather than hand-quoted.
jq -n --arg r "${contract}${relay_line}${reason}" '{decision:"block", reason:$r}'
exit 0
