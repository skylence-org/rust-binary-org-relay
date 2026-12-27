#!/bin/bash
# dispatch.test.sh: dispatch-worker's decision paths against a stubbed herdr
# and a real filesystem board. No live herdr, no key, no tokens.
#
# The stub answers the herdr calls dispatch-worker makes with canned JSON and
# records every invocation, so the suite can assert both the exit code and
# that no composer send (`agent prompt`, `pane run`) ever happens. With
# HERDR_STUB_TRUST set the fresh session sits on Claude Code's folder-trust
# dialog until an `enter`: 1 = Yes listed above a selected No, one move
# selects Yes; nofirst = No listed (and selected) above Yes; once = the first
# move is lost; stuck = no move ever lands; yes = Yes preselected; flicker =
# no move lands, but the first read after the first move paints a transient
# ❯ Yes (a stalled TUI between two queued moves, review M1); late = the same
# transient on the FOURTH read after the first move, alone between two No
# reads (the read a single-read settle would act on, review M1-r2 a); hold2 =
# no move lands until the second key, then ❯ Yes stays painted for 4 reads
# (the first key processed, the flipped one still queued, review M1-r2 b).
# HERDR_STUB_TRUST_FRAME draws that dialog from a fixture with "No, exit" selected
# (#57); HERDR_STUB_TRUST_YES is the row that trusts, when it is not the default.
# HERDR_STUB_TRUST_NEXT is the frame of a dialog that is up after the enter.
# HERDR_STUB_TALK is what `agent read` shows of a worker without a dialog.
# HERDR_STUB_LOG: the file every herdr call is appended to. HERDR_STUB_PANES
# is the `pane list` JSON; HERDR_STUB_SPLIT_FAIL=1 makes `pane split` fail.
# HERDR_STUB_START makes `agent start` fail: timeout-once (first call only) |
# timeout | slow (sleeps 2 s, then succeeds) | hang (never answers; its pid is
# in HERDR_STUB_LOG.startpid, #36) | bad (herdr 0.9.5's plain
# "unsupported interactive agent kind", rc 2) | badname (invalid_agent_name
# JSON) | nopane (agent_pane_not_found JSON) | namenf (agent_name_not_found:
# the agent came up, so NOT a usage error) | notready (agent_not_ready, the
# trust dialog is up). The three usage shapes are the real ones captured on
# herdr 0.9.5 (#23). busy-once: the first call finds no shell prompt yet
# (agent_pane_busy), the next one starts.
# HERDR_STUB_CLOSE_FAIL=1 makes every `pane close` fail (review I2); set to a
# pane id, only that pane's close fails (review I2-r2: the relaunch's old
# pane still closes).
# HERDR_STUB_AGENTS is the `agent list` JSON; HERDR_STUB_AGENTS_AFTER=N makes
# the first N `agent list` reads (counted over the whole run, the relay-target
# read included) answer an empty list; HERDR_STUB_AGENTS_FAIL=1 makes
# `agent list` fail (herdr cannot be asked).
# HERDR_STUB_WAIT_FAIL=1 makes `agent wait` fail (the agent never reaches
# working; with no HERDR_STUB_TRUST `agent read` then shows an idle prompt).
# HERDR_STUB_AGENT_LIVE=1 keeps `agent get` answering the live agent even after a
# `pane close` (a second dispatch of the same name still running, #29).
# HERDR_STUB_AGENT_PANE is the pane `agent get` reports (default w1:p5; w1:p9 is the
# split the stub hands out, #29 I1).
# HERDR_STUB_AGENT_FAIL=1 makes `agent get` fail the way a down socket does (no
# agent_not_found code: herdr cannot be asked, #31 item 4). The gone case prints
# herdr 0.9.5's agent_not_found JSON, exit 1.
# Concurrency (#31 item 5): each `pane split` answers its own id (w1:p9, w1:pA, ...,
# numbered by the splits in the log), and `agent get NAME` answers from a per-name
# registry (HERDR_STUB_LOG.agents) that a successful `agent start` fills and a
# `pane close` of that pane empties; `dw` clears it. HERDR_STUB_START=hold blocks
# `agent start` until HERDR_STUB_LOG.release exists, then fails like `bad`, so a test
# can run a second dispatch while the first one waits. The split counter and the
# registry are under one lock, so simultaneous calls keep both right (#35).
# HERDR_STUB_SESSION is the agent_session.value `agent get` reports.
# HERDR_STUB_LIST_LIVE=1 takes the agents of closed panes out of `agent list`.
# HERDR_STUB_AGENTS_LATE is the `agent list` JSON from the second read of a call on
# (HERDR_STUB_LATE_AT: from another one on).
# HERDR_STUB_UNNAMED=1: herdr has lost the lane's name (#60), `agent get` answers to a
# pane id only. HERDR_STUB_PENDING=N: the first N `agent get PANE` say launch_pending;
# after them the name is gone until an `agent rename`, or stays with HERDR_STUB_IDLED=1.
# HERDR_STUB_STATUS is the agent_status they show (default working).
# HERDR_STUB_TREE is a file with one tab as herdr keeps it, a tree of splits: `pane
# layout` answers its rects, and split, rename and close change it. New panes are
# w1:w1, w1:w2, ... HERDR_STUB_LAYOUT_FAIL=1 makes `pane layout` fail, and
# HERDR_STUB_LIST_FAIL=1 `pane list`; HERDR_STUB_REAP is a pane that goes during the
# first `agent start`. HERDR_STUB_LOG.held names a placement lock held at a start.
# HERDR_STUB_CWD is the cwd `agent get` reports (--relaunch). HERDR_STUB_PANE_FRAME
# is what `pane read` prints (empty = unreadable frame).
#
# Run: bash plugins/herdr-agent-org/tests/jev/dispatch.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd -P "$HERE/../.." && pwd)   # -P: dispatch-worker names its own directory by the physical path
DW="$PLUGIN/scripts/dispatch-worker"
# The role skills are plugin skills, next to herdr-setup.
SKILLS="${ORG_SKILLS_DIR:-$PLUGIN/skills}"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

TMP=$(mktemp -d)
export HOME="$TMP/home"; mkdir -p "$HOME/.claude"
export TMPDIR="$TMP"
unset TYPESAFE_API_KEY JEV_DISABLE CLAUDE_CODE_SESSION_ID HERDR_WORKSPACE_ID HERDR_ORG_WAKER_TARGET HERDR_ORG_RELAY_TO CLAUDE_CONFIG_DIR 2>/dev/null || true
export JEV_AUDIT_FILE="$TMP/audit.jsonl"
# No settle polling and frame files inside the temp dir (#21).
export DISPATCH_SETTLE_SECS=0 DISPATCH_FRAME_DIR="$TMP"
# --park asks the relay daemon: never the live one of this box.
export ORG_RELAY_PORT=1

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
stub() { printf '%s' "$1" >"$TMP/stub.json"; printf '%s' "$TMP/stub.json"; }

# herdr stub: logs argv, answers what dispatch-worker parses.
STUBBIN="$TMP/bin"; mkdir -p "$STUBBIN"
cat >"$STUBBIN/herdr" <<'EOF'
#!/bin/sh
# One lock for the split counter and the registry rewrite. O_EXCL, not mkdir: see build-slot.
lock() { until ( set -C; : >"$HERDR_STUB_LOG.lock" ) 2>/dev/null; do sleep 0.02; done; }
unlock() { rm -f "$HERDR_STUB_LOG.lock"; }
if [ "$1 $2" = "pane split" ]; then lock; echo "$*" >>"$HERDR_STUB_LOG"; splits=$(grep -c '^pane split' "$HERDR_STUB_LOG"); unlock
else echo "$*" >>"$HERDR_STUB_LOG"; fi
if [ -n "${HERDR_STUB_TREE:-}" ]; then
  tree() { jq -c -L "$(dirname "$HERDR_STUB_LOG")" "$@" "$HERDR_STUB_TREE"; }
  change() { lock; tree "$@" >"$HERDR_STUB_TREE.t" && mv "$HERDR_STUB_TREE.t" "$HERDR_STUB_TREE"; new=$(tree '{result: {pane: {pane_id: "w1:w\(.n)"}}}'); unlock; }
  opt() { printf '%s\n' "$args" | sed -n "s/.* --$1 \([^ ]*\).*/\1/p"; }
  args="$*"
  case "$1 $2" in
    "pane layout"|"pane split")
      tree -e --arg p "$(opt pane)" 'include "tree"; any(rects[]; .pane_id == $p)' >/dev/null || { echo '{"error":{"code":"pane_not_found"}}' >&2; exit 1; } ;;
  esac
  case "$1 $2" in
    "pane layout") [ -z "${HERDR_STUB_LAYOUT_FAIL:-}" ] || { echo 'layout refused' >&2; exit 1; }; tree 'include "tree"; {result: {layout: {panes: rects}}}'; exit ;;
    "pane list")
      [ -z "${HERDR_STUB_LIST_FAIL:-}" ] || { echo 'list refused' >&2; exit 1; }
      case "$(opt workspace)" in ""|"${HERDR_PANE_ID%%:*}") ;; *) echo '{"result":{"panes":[]}}'; exit ;; esac
      tree 'include "tree"; {result: {panes: (rows + .other)}}'; exit ;;
    "pane split")
      r=$(opt ratio); change --arg p "$(opt pane)" --arg d "$(opt direction)" --argjson r "${r:-0.5}" 'include "tree"; split($p; $d; $r)'
      echo "$new"; exit ;;
    "pane rename") p=$3; shift 3; change --arg p "$p" --arg l "$*" '.labels[$p] = $l'; exit ;;
    "pane close")  change --arg p "$3" 'include "tree"; reap($p)' ;;
    "agent start") ls "$HERDR_ORG_ROOT"/place-*.lock >"$HERDR_STUB_LOG.held" 2>/dev/null; [ -z "${HERDR_STUB_REAP:-}" ] || [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" -gt 1 ] || change --arg p "$HERDR_STUB_REAP" 'include "tree"; reap($p)' ;;
  esac
fi
case "$1 $2" in
  "pane list")   if [ -n "${HERDR_STUB_PANES:-}" ]; then echo "$HERDR_STUB_PANES"; else echo '{"result":{"panes":[]}}'; fi ;;
  "pane split")  [ -n "${HERDR_STUB_SPLIT_FAIL:-}" ] && { echo 'split refused' >&2; exit 1; }; printf '{"result":{"pane":{"pane_id":"w1:p%X"}}}\n' $((8 + splits)) ;;
  "pane close")  [ -n "${HERDR_STUB_CLOSE_FAIL:-}" ] && { [ "$HERDR_STUB_CLOSE_FAIL" = 1 ] || [ "$3" = "$HERDR_STUB_CLOSE_FAIL" ]; } && { echo 'close refused' >&2; exit 1; }; lock; [ -f "$HERDR_STUB_LOG.agents" ] && { grep -v " $3\$" "$HERDR_STUB_LOG.agents" >"$HERDR_STUB_LOG.agents.t"; mv "$HERDR_STUB_LOG.agents.t" "$HERDR_STUB_LOG.agents"; }; unlock; exit 0 ;;
  "agent start")
    n=$(grep -c '^agent start' "$HERDR_STUB_LOG")
    case "${HERDR_STUB_START:-}" in
      timeout-once) [ "$n" -le 1 ] && { echo 'error: timed out waiting for agent startup' >&2; exit 1; } ;;
      busy-once) [ "$n" -le 1 ] && { echo '{"error":{"code":"agent_pane_busy","message":"pane is not an available shell"}}' >&2; exit 1; } ;;
      slow) sleep 2 ;;
      hang) echo $$ >"$HERDR_STUB_LOG.startpid"; exec sleep 60 ;;
      timeout) echo 'error: timed out waiting for agent startup' >&2; exit 1 ;;
      bad) echo 'unsupported interactive agent kind: nope' >&2; exit 2 ;;
      badname) echo '{"error":{"code":"invalid_agent_name","message":"agent name must start with a lowercase letter and contain only lowercase letters, digits, - or _ (1-32 characters)"},"id":"cli:agent:start"}'; exit 1 ;;
      nopane) echo '{"error":{"code":"agent_pane_not_found","message":"agent target pane w6:p99 not found"},"id":"cli:agent:start"}'; exit 1 ;;
      namenf) echo '{"error":{"code":"agent_name_not_found","message":"named agent lane-a no longer owns the target terminal"}}' >&2; exit 1 ;;
      notready) echo '{"error":{"code":"agent_not_ready","message":"agent lane-a is blocked during startup and is not ready for prompts"}}' >&2; exit 1 ;;
      # The orchestrator verifies a fast lane while the start still blocks.
      orchacts) board set-status lane-a verified >/dev/null 2>&1; board set-owner lane-a "" >/dev/null 2>&1 ;;
      # What the board says while the start runs.
      claimcheck) board get lane-a --json | jq -r '"\(.status) \(.owner)"' >"$HERDR_STUB_LOG.claim" ;;
      # Someone else takes the todo while the start blocks, then the start fails.
      stolen) board set-owner lane-a thief >/dev/null 2>&1; echo 'unsupported interactive agent kind: nope' >&2; exit 2 ;;
      # The start blocks until the test releases it, then fails.
      hold) i=0; while [ ! -e "$HERDR_STUB_LOG.release" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done; echo 'unsupported interactive agent kind: nope' >&2; exit 2 ;;
      # Is the id on lane-s and in sessions.tsv when the start begins?
      filedcheck) i=$(echo "$*" | sed -n 's/.* --session-id \([^ ]*\).*/\1/p'); echo "$(board get lane-s | grep -c "^session: $i ") $(grep -c "	$i	" "$HERDR_ORG_ROOT/sessions.tsv")" >"$HERDR_STUB_LOG.filed" ;;
      # The start blocks until the test releases it, then succeeds; the name belongs to another agent.
      holdok) i=0; while [ ! -e "$HERDR_STUB_LOG.release" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done ;;
      taken) echo '{"error":{"code":"agent_name_taken","message":"agent name is already in use"}}' >&2; exit 1 ;;
      # Same as orchacts, for the replacer lane.
      orchactsr) board set-status lane-r verified >/dev/null 2>&1; board set-owner lane-r "" >/dev/null 2>&1 ;;
    esac
    pane=$(echo "$*" | sed -n 's/.*--pane \([^ ]*\).*/\1/p'); [ -n "$pane" ] && { lock; echo "$3 $pane" >>"$HERDR_STUB_LOG.agents"; unlock; }
    echo '{"result":{"ok":true}}' ;;
  "agent list")  [ -n "${HERDR_STUB_AGENTS_LATE:-}" ] && [ "$(grep -c '^agent list' "$HERDR_STUB_LOG")" -ge "${HERDR_STUB_LATE_AT:-2}" ] && HERDR_STUB_AGENTS=$HERDR_STUB_AGENTS_LATE; [ -n "${HERDR_STUB_AGENTS_FAIL:-}" ] && { echo 'agent list failed' >&2; exit 1; }; [ -n "${HERDR_STUB_AGENTS_AFTER:-}" ] && [ "$(grep -c '^agent list' "$HERDR_STUB_LOG")" -le "$HERDR_STUB_AGENTS_AFTER" ] && { echo '{"result":{"agents":[]}}'; exit 0; }; if [ -n "${HERDR_STUB_LIST_LIVE:-}" ] && [ -z "${HERDR_STUB_CLOSE_FAIL:-}" ]; then o=${HERDR_STUB_AGENTS:-}; [ -n "$o" ] || o='{"result":{"agents":[]}}'; printf '%s' "$o" | jq -c --arg gone "$(sed -n 's/^pane close //p' "$HERDR_STUB_LOG" | tr '\n' ' ')" '.result.agents |= map(select(.pane_id as $p | ($gone | split(" ") | index($p)) == null))'; elif [ -n "${HERDR_STUB_AGENTS:-}" ]; then echo "$HERDR_STUB_AGENTS"; else echo '{"result":{"agents":[]}}'; fi ;;
  "agent wait")  [ -n "${HERDR_STUB_WAIT_FAIL:-}${HERDR_STUB_TRUST_NEXT:-}" ] && exit 1; [ -n "${HERDR_STUB_TRUST:-}" ] && ! grep -q 'send-keys .* enter$' "$HERDR_STUB_LOG" && exit 1; exit 0 ;;
  "agent read")
    [ -n "${HERDR_STUB_TRUST_NEXT:-}" ] && grep -q 'send-keys .* enter$' "$HERDR_STUB_LOG" && { cat "$HERDR_STUB_TRUST_NEXT"; exit 0; }
    [ -n "${HERDR_STUB_WAIT_FAIL:-}" ] && [ -z "${HERDR_STUB_TRUST:-}" ] && { printf '%s\n' "${HERDR_STUB_TALK:-idle prompt}"; exit 0; }
    [ -n "${HERDR_STUB_TRUST_FRAME:-}" ] || echo 'Quick safety check: Is this a project you created or one you trust?'
    m=${HERDR_STUB_TRUST:-1}
    moves=$(grep -cE 'send-keys .* (up|down)$' "$HERDR_STUB_LOG")
    case "$m" in yes) need=0 ;; once) need=2 ;; stuck|flicker|late|hold2) need=999 ;; *) need=1 ;; esac
    if [ "$moves" -ge "$need" ]; then y='❯'; n=' '; else y=' '; n='❯'; fi
    since=$(awk '/send-keys/ { c = 0; next } /^agent read/ { c++ } END { print c + 0 }' "$HERDR_STUB_LOG")
    if [ "$m" = flicker ] && [ "$moves" = 1 ] && [ "$since" = 1 ]; then y='❯'; n=' '; fi
    if [ "$m" = late ] && [ "$moves" = 1 ] && [ "$since" = 4 ]; then y='❯'; n=' '; fi
    if [ "$m" = hold2 ] && [ "$moves" = 2 ] && [ "$since" -le 4 ]; then y='❯'; n=' '; fi
    if [ -n "${HERDR_STUB_TRUST_FRAME:-}" ]; then
      if [ "$n" = '❯' ]; then cat "$HERDR_STUB_TRUST_FRAME"
      else sed -e 's/^   Yes, .*/   No, exit/' -e "s/❯ No, exit/❯ ${HERDR_STUB_TRUST_YES:-Yes, I trust this folder}/" "$HERDR_STUB_TRUST_FRAME"; fi
    elif [ "$m" = nofirst ]; then printf '%s No, exit\n%s Yes, I trust this folder\n' "$n" "$y"; else printf '%s Yes, I trust this folder\n%s No, exit\n' "$y" "$n"; fi ;;
  "agent get")
    [ -n "${HERDR_STUB_AGENT_FAIL:-}" ] && { echo 'error: herdr socket not reachable' >&2; exit 1; }
    # By pane id (#60): the name herdr has for it, and launch_pending while it waits for the first idle.
    case "$3" in
      *:*)
        n=$(sed -n "s/ $3\$//p" "$HERDR_STUB_LOG.agents" 2>/dev/null | tail -1); pend=false
        if [ -n "${HERDR_STUB_PENDING:-}" ]; then
          if [ "$(grep -c "^agent get $3\$" "$HERDR_STUB_LOG")" -le "$HERDR_STUB_PENDING" ]; then pend=true
          elif [ -z "${HERDR_STUB_IDLED:-}" ]; then n=$(sed -n "s/^agent rename $3 //p" "$HERDR_STUB_LOG" | tail -1); fi
        fi
        printf '{"result":{"agent":{"agent_status":"%s","pane_id":"%s","cwd":"%s","launch_pending":%s,"name":"%s","agent_session":{"value":"%s"}}}}\n' "${HERDR_STUB_STATUS:-working}" "$3" "${HERDR_STUB_CWD:-/nonexistent}" "$pend" "$n" "${HERDR_STUB_SESSION:-}"; exit 0 ;;
    esac
    # A started agent answers from the registry (its own pane), whatever else is set.
    if reg=$(grep "^$3 " "$HERDR_STUB_LOG.agents" 2>/dev/null | tail -1) && [ -n "$reg" ]; then
      printf '{"result":{"agent":{"agent_status":"working","pane_id":"%s","cwd":"%s"}}}\n' "${reg#* }" "${HERDR_STUB_CWD:-/nonexistent}"; exit 0
    fi
    [ -z "${HERDR_STUB_UNNAMED:-}" ] || { echo '{"error":{"code":"agent_not_found","message":"agent target '"$3"' not found"},"id":"cli:agent:get"}'; exit 1; }
    # Gone between a `pane close` and the next `agent start` (the relaunch).
    if [ -z "${HERDR_STUB_AGENT_LIVE:-}" ] && awk '/^pane close/ { c = NR } /^agent start/ { s = NR } END { exit !(c > s) }' "$HERDR_STUB_LOG"; then
      echo '{"error":{"code":"agent_not_found","message":"agent target lane-a not found"},"id":"cli:agent:get"}'; exit 1
    fi
    printf '{"result":{"agent":{"agent_status":"working","pane_id":"%s","cwd":"%s","agent_session":{"value":"%s"}}}}\n' "${HERDR_STUB_AGENT_PANE:-w1:p5}" "${HERDR_STUB_CWD:-/nonexistent}" "${HERDR_STUB_SESSION:-}" ;;
  "pane rename") exit 0 ;;
  "pane read")   printf '%s' "${HERDR_STUB_PANE_FRAME:-}" ;;
  *)             exit 0 ;;
esac
EOF
chmod +x "$STUBBIN/herdr"
# The split tree of HERDR_STUB_TREE. Sizes as measured on herdr 0.9.5: the ratio is the
# share the split pane keeps, rounded half up, and there is no border column.
cat >"$TMP/tree.jq" <<'EOF'
def rects($x; $y; $w; $h):
  if .id then [{pane_id: .id, rect: {x: $x, y: $y, width: $w, height: $h}}]
  elif .dir == "right" then (($w * .ratio + 0.5) | floor) as $k | (.a | rects($x; $y; $k; $h)) + (.b | rects($x + $k; $y; $w - $k; $h))
  else (($h * .ratio + 0.5) | floor) as $k | (.a | rects($x; $y; $w; $k)) + (.b | rects($x; $y + $k; $w; $h - $k)) end;
def rects: . as $s | .tree | rects(0; 0; $s.w; $s.h);
def rows: .labels as $l | rects | map({pane_id, tab_id: "w1:t1", label: $l[.pane_id]});
def split($p; $d; $r): .n += 1 | "w1:w\(.n)" as $new
  | .tree |= walk(if type == "object" and .id == $p then {dir: $d, ratio: $r, a: ., b: {id: $new}} else . end);
def reap($p): .tree |= walk(if type == "object" and .dir then (if .a.id == $p then .b elif .b.id == $p then .a else . end) else . end);
EOF
# board wrapper (#29, #31), put first on PATH per call. BOARD_STUB_FAIL is a comma list:
# get makes every `board get` fail, get-once only the first one (marker file),
# get-late every one after an `agent start`,
# path every `board path`, set-status every `board set-status`, rollback every
# `board set-owner` after a set-status failed. Everything else goes to the real board.
WBIN="$TMP/wbin"; mkdir -p "$WBIN"
cat >"$WBIN/board" <<EOF
#!/bin/sh
has() { case ",\${BOARD_STUB_FAIL:-}," in *",\$1,"*) return 0 ;; esac; return 1; }
case "\$1" in
  get) has get && { echo 'board: forced get failure' >&2; exit 1; }
       has get-once && { [ -e "\$HERDR_STUB_LOG.getfail" ] || { : >"\$HERDR_STUB_LOG.getfail"; echo 'board: forced get failure' >&2; exit 1; }; }
       has get-late && grep -q '^agent start' "\$HERDR_STUB_LOG" && { echo 'board: forced get failure' >&2; exit 1; } ;;
  path) has path && { echo 'board: forced path failure' >&2; exit 1; } ;;
  set-status) has set-status && { : >"\$HERDR_STUB_LOG.ssfail"; echo 'board: forced set-status failure' >&2; exit 1; } ;;
  set-owner) has rollback && [ -e "\$HERDR_STUB_LOG.ssfail" ] && { echo 'board: forced set-owner failure' >&2; exit 1; } ;;
esac
exec sh "$PLUGIN/scripts/board" "\$@"
EOF
chmod +x "$WBIN/board"
# A pane id no live pane carries: dispatch-worker resolves its session from the
# pane map /tmp/claude-herdr-org-pane-<id>, and a real-shaped id could arm a
# live session's stop gate.
export HERDR_BIN_PATH="$STUBBIN/herdr" HERDR_STUB_LOG="$TMP/herdr.log" HERDR_ENV=1 HERDR_PANE_ID="dwtest-$$:p1"
trap 'rm -rf "$TMP" "/tmp/claude-herdr-org-pane-dwtest-${$}_p1"' EXIT
export HERDR_ORG_ROOT="$TMP/org"
# --park runs lane-clean: its /private/tmp is a temp dir here, never the real one.
LANE_CLEAN_TEST_ROOT=$(cd "$TMP" && pwd -P)/sys; export LANE_CLEAN_TEST_ROOT
PT="$LANE_CLEAN_TEST_ROOT/private/tmp"; mkdir -p "$PT"
[ "$(sh "$PLUGIN/scripts/lane-clean" --roots | sed -n 1p)" = "tmp=$PT" ] || { echo "FAIL lane-clean does not see the temp root; nothing was run"; exit 1; }
export PATH="$PLUGIN/scripts:$PATH"
sh "$PLUGIN/scripts/board" init "$HERDR_ORG_ROOT" >/dev/null 2>&1
printf 'Implement the thing. Use good judgment about the schema.\n' >"$TMP/brief.md"
sh "$PLUGIN/scripts/board" create lane-a --title "lane a" --body-file "$TMP/brief.md" >/dev/null 2>&1

ANS_ORD='{"tier-gauge":{"tier":{"choice":"ordinary","confidence":0.81},"risky":{"noul":0.05},"names_lane_tree":{"noul":0.9},"orders_milestones":{"noul":0.9},"inlines_board_snippets":{"noul":0.9}}}'
ANS_MECH='{"tier-gauge":{"tier":{"choice":"mechanical","confidence":0.95},"risky":{"noul":0.05},"names_lane_tree":{"noul":0.9},"orders_milestones":{"noul":0.9},"inlines_board_snippets":{"noul":0.9}}}'
ANS_HARD='{"tier-gauge":{"tier":{"choice":"hard","confidence":0.8},"risky":{"noul":0.05},"names_lane_tree":{"noul":0.9},"orders_milestones":{"noul":0.9},"inlines_board_snippets":{"noul":0.9}}}'

dw() { : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents" "$HERDR_STUB_LOG.release" "$HERDR_STUB_LOG.startpid"; OUT=$(sh "$DW" "$@" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err"); }

echo "--- dispatch-worker (stubbed herdr) ---------------------------------"

dw --name lane-a --kind grok --todo lane-a -- --permission-mode bypassPermissions
if [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'L11' && [ ! -s "$HERDR_STUB_LOG" ]; then ok "non-claude kind: refused before any herdr call (L11)"; else bad "kind" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi

JEV_STUB_ANSWERS="$(stub "$ANS_ORD")" dw --name lane-a --todo lane-a -- --model haiku --permission-mode bypassPermissions
if [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'refused by tier-gauge' && [ ! -s "$HERDR_STUB_LOG" ]; then ok "haiku on an ordinary brief: refused by the gauge before the split"; else bad "gauge refuse" "rc=$RC err=$ERR"; fi

JEV_STUB_ANSWERS="$(stub "$ANS_ORD")" dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.model == "sonnet" and .submit == "launch-arg" and (.gauge | test("tier=ordinary"))' >/dev/null; then ok "sonnet default: dispatched, gauge verdict in the JSON summary"; else bad "dispatch" "rc=$RC out=$OUT err=$ERR"; fi
grep -q 'agent start lane-a --kind claude --pane w1:p9' "$HERDR_STUB_LOG" && grep -q 'you own todo lane-a' "$HERDR_STUB_LOG" && ok "pointer rode the launch arguments" || bad "launch arg" "$(cat "$HERDR_STUB_LOG")"
grep -qF "env HERDR_ORG_ROOT=$HERDR_ORG_ROOT $PLUGIN/scripts/board get lane-a" "$HERDR_STUB_LOG" && ok "pointer carries the exact board command (absolute script, HERDR_ORG_ROOT)" || bad "board command" "$(grep 'agent start' "$HERDR_STUB_LOG")"
printf '%s' "$OUT" | jq -e '.trust == "none"' >/dev/null && ok "no trust dialog: trust=none" || bad "trust none" "out=$OUT"
if ! grep -qE 'agent prompt|pane run|send-keys' "$HERDR_STUB_LOG"; then ok "no composer send of any kind (L11)"; else bad "composer" "$(cat "$HERDR_STUB_LOG")"; fi
sh "$PLUGIN/scripts/board" get lane-a | grep -q 'TIER-GAUGE: jev-1.13.0 tier=ordinary' && ok "gauge verdict filed on the todo" || bad "filing" "$(sh "$PLUGIN/scripts/board" get lane-a | tail -5)"
sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "in_progress" and .owner == "lane-a"' >/dev/null && ok "todo owned and in_progress" || bad "board state" "$(sh "$PLUGIN/scripts/board" get lane-a --json)"

dw --name lane-a --todo lane-a -- --model opus --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'upgrade-reason' && ok "opus without --upgrade-reason: refused (L17)" || bad "upgrade" "rc=$RC err=$ERR"

JEV_STUB_ANSWERS="$(stub "$ANS_MECH")" dw --name lane-a --todo lane-a -- --model haiku --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.gauge | test("tier=mechanical")' >/dev/null && ok "haiku on a mechanical brief: dispatched" || bad "haiku mech" "rc=$RC out=$OUT err=$ERR"

dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.gauge | test("ungauged")' >/dev/null && ok "no key: dispatched ungauged" || bad "ungauged" "rc=$RC out=$OUT"

JEV_STUB_ANSWERS="$(stub "$ANS_ORD")" dw --name lane-a --todo lane-a --no-gauge -- --model haiku --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.gauge == ""' >/dev/null && ok "--no-gauge skips the gauge" || bad "no-gauge" "rc=$RC out=$OUT"

JEV_STUB_ANSWERS="$(stub "$ANS_MECH")" dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
S=$(grep '^agent start' "$HERDR_STUB_LOG" | tail -1)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--model haiku --effort medium' && ! printf '%s' "$S" | grep -q -- '--model sonnet' && printf '%s' "$OUT" | jq -e '.model == "haiku" and .effort == "medium"' >/dev/null && sh "$PLUGIN/scripts/board" get lane-a | grep -qF '[TIER-AUTO: haiku/medium, gauge reads the brief as mechanical]' && ok "no --model on a mechanical brief: the gauge's suggest=haiku/medium is used, [TIER-AUTO] filed" || bad "auto haiku" "rc=$RC out=$OUT start=$S"
JEV_STUB_ANSWERS="$(stub "$ANS_MECH")" dw --name lane-a --todo lane-a -- --model sonnet --permission-mode bypassPermissions
S=$(grep '^agent start' "$HERDR_STUB_LOG" | tail -1)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--model sonnet' && ok "explicit --model sonnet on a mechanical brief: kept" || bad "explicit sonnet kept" "rc=$RC start=$S"
JEV_STUB_ANSWERS="$(stub "$ANS_MECH")" dw --name lane-a --todo lane-a -- --effort high --permission-mode bypassPermissions
S=$(grep '^agent start' "$HERDR_STUB_LOG" | tail -1)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--model sonnet' && ok "explicit --effort on a mechanical brief: no auto haiku" || bad "explicit effort kept" "rc=$RC start=$S"
dw --name lane-a --todo lane-a --no-gauge -- --effort turbo --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'unknown effort' && ok "unknown --effort value: refused" || bad "unknown effort" "rc=$RC err=$ERR"
dw --name rev-i9-lane --todo lane-a --no-gauge -- --permission-mode bypassPermissions
S=$(grep '^agent start' "$HERDR_STUB_LOG" | tail -1)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--model opus --effort high' && ok "a rev- lane name implies --reviewer: opus at high" || bad "rev name" "rc=$RC err=$ERR start=$S"

dw --name 'Bad Name' --todo lane-a
[ $RC -eq 2 ] && ok "malformed --name: usage error" || bad "name" "rc=$RC"

HERDR_STUB_TRUST=1 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "prompt" and .submit == "launch-arg-unconfirmed"' >/dev/null && printf '%s' "$ERR" | grep -q -- '--accept-trust' && ! grep -q 'send-keys' "$HERDR_STUB_LOG"; then ok "exit 3: trust dialog without --accept-trust: state=trust-prompt, hint, no key sent"; else bad "trust prompt" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi

HERDR_STUB_TRUST=1 dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted" and .submit == "launch-arg" and .state == "working"' >/dev/null && [ "$keys" = "up enter " ]; then ok "--accept-trust, Yes above a selected No: up, verified ❯ Yes, enter; trust=accepted, submit confirmed"; else bad "accept trust" "rc=$RC out=$OUT keys=$keys"; fi
if ! grep -qE 'agent prompt|pane run' "$HERDR_STUB_LOG" && ! grep 'send-keys' "$HERDR_STUB_LOG" | grep -qvE ' (up|down|enter)$'; then ok "trust path sends content-free keys only (L11 exception)"; else bad "trust keys" "$(cat "$HERDR_STUB_LOG")"; fi

HERDR_STUB_TRUST=stuck dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
if [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed" and .state == "trust-prompt"' >/dev/null && [ "$keys" = "up down " ]; then ok "exit 3: --accept-trust, Yes never selected: one retry with the opposite key, enter NOT sent, trust=unconfirmed"; else bad "trust stuck" "rc=$RC out=$OUT keys=$keys"; fi

echo "--- --accept-trust, the key from the frame (O6b, i1171-doctor-sky) ----"
HERDR_STUB_TRUST=once dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed"' >/dev/null && [ "$keys" = "up down " ] && printf '%s' "$ERR" | grep -q 'enter withheld after the flipped key' && ok "exit 3: first move lost (dialog left on No): retried once with the opposite key; ❯ Yes after the flip is NOT entered (review M1-r2 b), trust=unconfirmed, the hint says why" || bad "trust once" "rc=$RC out=$OUT keys=$keys err=$ERR"
HERDR_STUB_TRUST=nofirst dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted"' >/dev/null && [ "$keys" = "down enter " ] && ok "No listed above Yes: down, then enter" || bad "trust nofirst" "rc=$RC out=$OUT keys=$keys"
HERDR_STUB_TRUST=yes dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted"' >/dev/null && [ "$keys" = "enter " ] && ok "Yes preselected: enter only, no blind move onto No (mark 589)" || bad "trust yes" "rc=$RC out=$OUT keys=$keys"
HERDR_STUB_TRUST=flicker dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed"' >/dev/null && [ "$keys" = "up down " ] && ok "exit 3: transient ❯ Yes between queued moves: the settled frame is still No, enter never sent (review M1)" || bad "trust flicker" "rc=$RC out=$OUT keys=$keys"
HERDR_STUB_TRUST=late dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed"' >/dev/null && [ "$keys" = "up down " ] && ok "exit 3: a lone ❯ Yes on the read a single-read check acts on: two identical reads are required, enter never sent (review M1-r2 a)" || bad "trust late" "rc=$RC out=$OUT keys=$keys"
HERDR_STUB_TRUST=hold2 dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed" and .state == "trust-prompt"' >/dev/null && [ "$keys" = "up down " ] && ok "exit 3: ❯ Yes held for 4 reads after the flipped key (a queued key may follow): no enter in the pass that flipped, trust=unconfirmed (review M1-r2 b)" || bad "trust hold2" "rc=$RC out=$OUT keys=$keys"

echo "--- the dialog of Claude Code 2.1.358 (#57) ----------------------------"
# Captured 2026-12-25 from herdr 0.9.5 `pane read --source visible` in panes split
# for the probe; paths and host redacted. A repo asks about the repository, any
# other folder about the folder. In a pane of 7 rows only the selected row is drawn
# (-short), which is the frame of #57.
FX="$HERE/fixtures"
tw() { # tw STUB_TRUST FIXTURE YES_ROW [args]: one dispatch onto that dialog
  tw_m=$1 tw_f=$2 tw_y=$3; shift 3
  HERDR_STUB_TRUST=$tw_m HERDR_STUB_TRUST_FRAME=$tw_f HERDR_STUB_TRUST_YES=$tw_y dw --name lane-a --todo lane-a --no-gauge "$@" -- --permission-mode bypassPermissions
  keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
}
for pair in "frame-trust-folder-358:Yes, I trust this folder" "frame-trust-folder-358-short:Yes, I trust this folder" "frame-trust-repo-358:Yes, I trust this repository"; do
  fx=${pair%%:*} yes=${pair#*:}
  tw 1 "$FX/$fx.txt" "$yes" --accept-trust
  [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted" and .submit == "launch-arg"' >/dev/null && [ "$keys" = "down enter " ] && ok "$fx, No selected: down, then enter on \"$yes\"" || bad "$fx, No selected" "rc=$RC out=$OUT keys=$keys err=$ERR"
  tw yes "$FX/$fx.txt" "$yes" --accept-trust
  [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted"' >/dev/null && [ "$keys" = "enter " ] && ok "$fx, Yes selected: enter only" || bad "$fx, Yes selected" "rc=$RC out=$OUT keys=$keys err=$ERR"
  tw 1 "$FX/$fx.txt" "$yes"
  [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "prompt"' >/dev/null && [ -z "$keys" ] && ok "exit 3: $fx without --accept-trust: state=trust-prompt, no key" || bad "$fx, no flag" "rc=$RC out=$OUT keys=$keys err=$ERR"
done
# BUILT, not captured: title and row are strings of the 2.1.358 binary, put into the
# captured repository frame. A Yes there also trusts the home folder, so it stays
# unknown on purpose, and its row starts with one the script does know.
HOMEQ='Trust this repository and your home folder?'; HOMEY='Yes, I trust this repository and my home folder'
sed -e "s/Trust this repository?/$HOMEQ/" -e "s/Yes, I trust this repository/$HOMEY/" "$FX/frame-trust-repo-358.txt" >"$TMP/home.txt"
sed -n '/Trust this/,$p' "$TMP/home.txt" >"$TMP/home-norule.txt"
for f in home home-norule; do for m in 1 yes; do
  tw $m "$TMP/$f.txt" "$HOMEY" --accept-trust
  [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "unknown"' >/dev/null && [ -z "$keys" ] && printf '%s' "$ERR" | grep -qF "does not know: \"$HOMEQ\"" && ok "exit 3: a trust dialog the script does not know ($f, stub $m): no key, the message quotes the title" || bad "unknown dialog ($f, stub $m)" "rc=$RC out=$OUT keys=$keys err=$ERR"
done; done
tw 1 "$TMP/home.txt" "$HOMEY"
[ $RC -eq 3 ] && [ -z "$keys" ] && printf '%s' "$ERR" | grep -qF "does not know: \"$HOMEQ\"" && ok "exit 3: the same without --accept-trust" || bad "unknown dialog, no flag" "rc=$RC out=$OUT keys=$keys err=$ERR"
# Two dialogs in one frame (built, review of PR 59, I1): only the last one counts, and
# the row under the cursor must be the whole listed row. In B the wide row wraps, so
# its first line is a listed one. C is B in a pane that draws only the selected row.
scan() { sh -c '. "$1"; trust_scan "$2"' scan "$PLUGIN/scripts/pane-lib.sh" "$(cat "$1")" | tr '\t' '|'; }
REPOQ=' Trust this repository?' REPOY='Yes, I trust this repository'
printf '%s\n' "$REPOQ" '   No, exit' " ❯ $REPOY" " $HOMEQ" '   No, exit' " ❯ $HOMEY" >"$TMP/two-a.txt"
printf '%s\n' "$REPOQ" ' ❯ No, exit' "   $REPOY" " $HOMEQ" '   No, exit' " ❯ $REPOY" '   and my home folder' >"$TMP/two-b.txt"
printf '%s\n' "$REPOQ" '   No, exit' " ❯ $REPOY" " $HOMEQ" " ❯ $REPOY" '   and my home folder' >"$TMP/two-c.txt"
# Below one title: a row that goes on in the next line, and a third row selected.
printf '%s\n' "$REPOQ" '   No, exit' " ❯ $REPOY" '   and every worktree of it' >"$TMP/longer.txt"
printf '%s\n' "$REPOQ" '   No, exit' "   $REPOY" ' ❯ Yes, and every worktree of it' >"$TMP/third.txt"
# Round 2: an old title without its options, above a home-folder dialog whose row is
# cut after its first line; and a low pane with only a longer Yes row (its text is in
# the binary, under which title is not known).
printf '%s\n' "$REPOQ" " $HOMEQ" '   No, exit' " ❯ $REPOY" >"$TMP/bare-title.txt"
printf '%s\n' ' Trust this folder?' ' ❯ Yes, I trust this folder and its repository' ' enter to confirm · esc to cancel' >"$TMP/longer-only.txt"
# M1: the title is out of view. The selected listed row is all that names the dialog.
printf '%s\n' ' Security guide' " ❯ $REPOY" ' enter to confirm · esc to cancel' >"$TMP/no-title.txt"
for c in "two-a:$HOMEQ" "two-b:$HOMEQ" "two-c:$HOMEQ" "longer:$REPOY" 'third:Yes, and every worktree of it' "no-title:$REPOY" "bare-title:$HOMEQ" 'longer-only:Yes, I trust this folder and its repository'; do
  f=${c%%:*} q=${c#*:}
  got=$(scan "$TMP/$f.txt")
  [ "$got" = "unknown|none|down|$q" ] && ok "scan of $f: unknown, quotes \"$q\"" || bad "scan $f" "$got"
  tw 1 "$TMP/$f.txt" "$REPOY" --accept-trust
  [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unknown"' >/dev/null && [ -z "$keys" ] && printf '%s' "$ERR" | grep -qF "does not know: \"$q\"" && ok "exit 3: --accept-trust on $f: no key" || bad "dispatch $f" "rc=$RC out=$OUT keys=$keys err=$ERR"
done
printf '%s\n' ' ❯ something else' "   $REPOY" >"$TMP/unselected.txt"
got=$(scan "$TMP/unselected.txt"); [ "$got" = 'none|none|down|' ] && ok "scan of a listed row that is not selected, no title: none" || bad "scan unselected" "$got"
# Two known dialogs: the newer one counts.
printf '%s\n' "$REPOQ" " ❯ $REPOY" ' Trust this folder?' ' ❯ No, exit' >"$TMP/two-known.txt"
got=$(scan "$TMP/two-known.txt"); [ "$got" = 'known|no|down|' ] && ok "scan of two known dialogs: the last one, No selected" || bad "scan two known" "$got"
# M3: the binary has more rows that say no. The dialog is seen, and gets no key.
printf '%s\n' "$REPOQ" ' ❯ No, continue without trusting the repository' ' enter to confirm · esc to cancel' >"$TMP/no-continue.txt"
got=$(scan "$TMP/no-continue.txt"); [ "$got" = 'known|none|down|' ] && ok "scan of a low pane with another No row selected: known, neither yes nor no" || bad "scan no-continue" "$got"
tw 1 "$TMP/no-continue.txt" "$REPOY" --accept-trust
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "unconfirmed"' >/dev/null && [ -z "$keys" ] && ok "exit 3: --accept-trust with another No row selected: no key, trust=unconfirmed" || bad "dispatch no-continue" "rc=$RC out=$OUT keys=$keys err=$ERR"
# The "Trusting:" row of a low pane, wrapped at a space and inside a name that says
# trust (built; whether Claude Code wraps or cuts that row is not known).
low() { printf '%s\n' ' Trust this folder?' ' /x/lane' ' Files here can run code without asking. Learn more' ' ❯ No, exit' ' enter to confirm · esc to cancel' "$@"; }
low ' Trusting:' ' /x/a-long-path/lane' >"$TMP/wrap-space.txt"
low ' Trusting: /x/a-long-path/i57-' ' trust-dialog' >"$TMP/wrap-name.txt"
for f in wrap-space wrap-name; do
  tw 1 "$TMP/$f.txt" 'Yes, I trust this folder' --accept-trust
  [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.trust == "accepted" and .submit == "launch-arg"' >/dev/null && [ "$keys" = "down enter " ] && ok "$f, a wrapped Trusting: row below the options: down, then enter" || bad "$f" "rc=$RC out=$OUT keys=$keys err=$ERR"
done
# A dialog that is up after the enter: a second one, or the same one still.
HERDR_STUB_TRUST_NEXT="$TMP/home.txt" tw yes "$FX/frame-trust-repo-358.txt" "$REPOY" --accept-trust
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "unknown"' >/dev/null && [ "$keys" = "enter " ] && printf '%s' "$ERR" | grep -qF "does not know: \"$HOMEQ\"" && ok "exit 3: an unknown trust dialog after an accepted one: no further key, the title is quoted" || bad "unknown after accepted" "rc=$RC out=$OUT keys=$keys err=$ERR"
HERDR_STUB_TRUST_NEXT="$FX/frame-trust-repo-358.txt" tw yes "$FX/frame-trust-repo-358.txt" "$REPOY" --accept-trust
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "unconfirmed"' >/dev/null && [ "$keys" = "enter " ] && printf '%s' "$ERR" | grep -q 'enter was sent.*trust dialog is still up' && ! printf '%s' "$ERR" | grep -q 'NOT sent' && ok "exit 3: a known trust dialog still up after the enter: no second enter, the message says enter was sent" || bad "known after accepted" "rc=$RC out=$OUT keys=$keys err=$ERR"
# An ordinary screen: a worker that writes about the dialog, title and rows in prose.
for talk in '⏺ The title is now "Trust this folder?" and the rows are "No, exit" and one more.' '⏺ Trust this folder? was the title; I pressed nothing on "❯ No, exit" or "Yes, I trust this folder".'; do
  HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_TALK="$(printf '%s\n' "$talk" '' '─────' '❯ ' '─────' '  ? for shortcuts')" dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
  printf '%s' "$OUT" | jq -e '.trust == "none" and .state == "working"' >/dev/null && ! grep -q 'send-keys' "$HERDR_STUB_LOG" && ok "a worker's own text about the dialog is no dialog: ${talk%%[?]*}?..." || bad "ordinary screen" "rc=$RC out=$OUT err=$ERR log=$(grep send-keys "$HERDR_STUB_LOG")"
done

echo "--- explicit effort and advisor (O5, L17) -----------------------------"
startline() { grep '^agent start' "$HERDR_STUB_LOG" | tail -1; }
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
if [ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--effort high' && grep '^pane split' "$HERDR_STUB_LOG" | grep -q -- '--env CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1' && printf '%s' "$OUT" | jq -e '.effort == "high" and .advisor_off == true and .defaulted == "model=sonnet,effort=high,advisor=off"' >/dev/null; then ok "no --effort/--advisor: sonnet at --effort high (its default), advisor turned off in the pane env"; else bad "defaults" "rc=$RC out=$OUT start=$S"; fi
dw --name lane-a --todo lane-a --no-gauge -- --effort low --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && [ "$(printf '%s' "$S" | grep -o -- '--effort' | wc -l | tr -d ' ')" = 1 ] && printf '%s' "$S" | grep -q -- '--effort low' && ok "explicit --effort low: kept, no second --effort" || bad "effort low" "rc=$RC start=$S"
dw --name lane-a --todo lane-a --no-gauge -- --reasoning-effort low --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && ! printf '%s' "$S" | grep -q -- '--effort medium' && ok "--reasoning-effort low: no --effort added" || bad "reasoning effort" "rc=$RC start=$S"
dw --name lane-a --todo lane-a --no-gauge --upgrade-reason "hard design" -- --advisor opus --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! grep '^pane split' "$HERDR_STUB_LOG" | grep -q 'CLAUDE_CODE_DISABLE_ADVISOR_TOOL' && printf '%s' "$OUT" | jq -e '.advisor == "opus" and .advisor_off == false' >/dev/null && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'ADVISOR: opus, hard design'; then ok "--advisor opus with --upgrade-reason: env not set, [ADVISOR] filed"; else bad "advisor on" "rc=$RC out=$OUT"; fi
dw --name lane-a --todo lane-a --no-gauge --upgrade-reason "eq form" -- --effort=xhigh --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && [ "$(printf '%s' "$S" | grep -o -- '--effort' | wc -l | tr -d ' ')" = 1 ] && printf '%s' "$OUT" | jq -e '.effort == "xhigh"' >/dev/null && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'EFFORT: xhigh, eq form' && ok "--effort=xhigh (= form): read as xhigh, no second --effort, [EFFORT] filed (review M2)" || bad "effort eq" "rc=$RC out=$OUT start=$S"
dw --name lane-a --todo lane-a --no-gauge -- --effort=xhigh --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'upgrade-reason' && ok "--effort=xhigh on sonnet without --upgrade-reason: refused (L17)" || bad "effort eq refuse" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge -- --model=opus --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'model=opus' && ok "--model=opus without --upgrade-reason: refused (L17)" || bad "model eq refuse" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge --upgrade-reason "eq advisor" -- --advisor=opus --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! grep '^pane split' "$HERDR_STUB_LOG" | grep -q 'CLAUDE_CODE_DISABLE_ADVISOR_TOOL' && printf '%s' "$OUT" | jq -e '.advisor == "opus" and .advisor_off == false' >/dev/null && ok "--advisor=opus (= form): advisor kept on, env not set" || bad "advisor eq" "rc=$RC out=$OUT"

echo "--- effort follows the model (1.9.0) --------------------------------"
dw --name lane-a --todo lane-a --no-gauge -- --effort high --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! sh "$PLUGIN/scripts/board" get lane-a | grep -q 'EFFORT: high' && ok "sonnet at --effort high: its default, no --upgrade-reason, nothing filed" || bad "sonnet high" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge -- --model haiku --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--effort medium' && printf '%s' "$OUT" | jq -e '.defaulted == "effort=medium,advisor=off"' >/dev/null && ok "haiku: defaulted to --effort medium (low skips checks)" || bad "haiku effort" "rc=$RC out=$OUT start=$S"
dw --name lane-a --todo lane-a --no-gauge -- --model haiku --effort high --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'upgrade-reason' && ok "haiku at --effort high: above haiku's default, refused without --upgrade-reason" || bad "haiku high" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge --upgrade-reason "opus lane probe" -- --model opus --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--effort high' && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'MODEL: opus, opus lane probe' && ! sh "$PLUGIN/scripts/board" get lane-a | grep -q 'EFFORT: high, opus lane probe' && ok "opus with --upgrade-reason: --effort high defaulted, [MODEL] filed, no [EFFORT]" || bad "opus effort" "rc=$RC out=$OUT start=$S"
dw --name lane-a --todo lane-a --no-gauge --upgrade-reason "opus xhigh probe" -- --model opus --effort xhigh --permission-mode bypassPermissions
[ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'EFFORT: xhigh, opus xhigh probe' && ok "opus at --effort xhigh: [EFFORT] filed" || bad "opus xhigh" "rc=$RC err=$ERR"

echo "--- reviewer lanes (1.9.0) ------------------------------------------"
dw --name rev-lane-a --todo lane-a --no-gauge --reviewer -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--model opus' && printf '%s' "$S" | grep -q -- '--effort high' && printf '%s' "$OUT" | jq -e '.model == "opus" and .defaulted == "model=opus,effort=high,advisor=off"' >/dev/null && ok "--reviewer: opus at high by default, no --upgrade-reason" || bad "reviewer default" "rc=$RC out=$OUT err=$ERR start=$S"
dw --name rev-lane-a --todo lane-a --no-gauge --reviewer -- --model sonnet --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'keep-tier' && ok "--reviewer on sonnet without --keep-tier: refused" || bad "reviewer sonnet refuse" "rc=$RC err=$ERR"
dw --name rev-lane-a --todo lane-a --no-gauge --reviewer --keep-tier "small mechanical diff" -- --model sonnet --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -q -- '--effort high' && sh "$PLUGIN/scripts/board" get lane-a | grep -qF '[TIER-KEPT: model=sonnet brief_tier=ungauged, small mechanical diff]' && ok "--reviewer on sonnet with --keep-tier: dispatched at high, [TIER-KEPT] filed" || bad "reviewer sonnet keep" "rc=$RC err=$ERR start=$S"
dw --name rev-lane-a --todo lane-a --no-gauge --reviewer -- --model fable --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'upgrade-reason' && ok "--reviewer on fable without --upgrade-reason: refused" || bad "reviewer fable" "rc=$RC err=$ERR"

echo "--- relay target in the pointer (W3) ----------------------------------"
dw --name lane-a --todo lane-a --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -qF 'relay_send to="orch-x"' && printf '%s' "$OUT" | jq -e '.relay_to == "orch-x"' >/dev/null && ok "--relay-to: the pointer names relay_send to=\"orch-x\"" || bad "relay-to" "rc=$RC start=$S"
HERDR_STUB_AGENTS="{\"result\":{\"agents\":[{\"name\":\"orch-y\",\"pane_id\":\"$HERDR_PANE_ID\"}]}}" dw --name lane-a --todo lane-a --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -qF 'relay_send to="orch-x"' && printf '%s' "$ERR" | grep -q "herdr agent is 'orch-y', the relay name is 'orch-x'" && ok "pane herdr name differs from the relay name: the relay name wins, a stderr note names both (review I3)" || bad "relay pane differs" "rc=$RC err=$ERR start=$S"
HERDR_STUB_AGENTS="{\"result\":{\"agents\":[{\"name\":\"orch-y\",\"pane_id\":\"$HERDR_PANE_ID\"}]}}" dw --name lane-a --todo lane-a --no-gauge --wake-target orch-w -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && ! printf '%s' "$S" | grep -qE 'relay_send to="orch-(y|w)"' && printf '%s' "$ERR" | grep -q 'no relay target' && printf '%s' "$OUT" | jq -e '.relay_to == ""' >/dev/null && ok "no relay name: neither the pane's herdr name nor --wake-target is guessed as the target (review I3)" || bad "relay no guess" "rc=$RC err=$ERR start=$S"
HERDR_ORG_RELAY_TO=orch-env dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -qF 'relay_send to="orch-env"' && ok "HERDR_ORG_RELAY_TO names the target" || bad "relay env" "rc=$RC start=$S"
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$ERR" | grep -q 'HERDR_ORG_RELAY_TO=<name>' && printf '%s' "$S" | grep -qF "orchestrator's relay name (the agent= of its relay_await) from the brief" && ok "no target resolvable: warned, the pointer says the relay name from the brief" || bad "relay none" "rc=$RC err=$ERR start=$S"

echo "--- gauge key warning (#23 B8) -----------------------------------------"
dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && printf '%s' "$ERR" | grep -q '^dispatch-worker: WARNING: TYPESAFE_API_KEY is not set' && [ "$(printf '%s' "$ERR" | grep -c 'WARNING: TYPESAFE_API_KEY')" = 1 ] && printf '%s' "$OUT" | jq -e '.gauge | test("verdict=ungauged") and test("reason=no-key")' >/dev/null && sh "$PLUGIN/scripts/board" get lane-a | grep -F 'TIER-GAUGE' | tail -1 | grep -q 'verdict=ungauged.* reason=no-key\]'; then ok "no key anywhere: one WARNING line, the [TIER-GAUGE] filing and the JSON gauge say reason=no-key"; else bad "gauge no key" "rc=$RC out=$OUT err=$ERR"; fi
TYPESAFE_API_KEY=dummy TYPESAFE_BASE_URL=http://127.0.0.1:9 JEV_TIMEOUT=2 dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING: TYPESAFE_API_KEY' && printf '%s' "$OUT" | jq -e '(.gauge | test("verdict=ungauged")) and (.gauge | test("reason=no-key") | not)' >/dev/null; then ok "key set but Jev unreachable: ungauged, no key warning, no reason=no-key"; else bad "gauge key set" "rc=$RC out=$OUT err=$ERR"; fi
printf 'dummy\n' >"$TMP/keyfile"
TYPESAFE_API_KEY_FILE="$TMP/keyfile" TYPESAFE_BASE_URL=http://127.0.0.1:9 JEV_TIMEOUT=2 dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING: TYPESAFE_API_KEY' && ok "key in the key file only: no warning (jev reads it there)" || bad "gauge key file" "rc=$RC err=$ERR"
JEV_STUB_ANSWERS="$(stub "$ANS_ORD")" dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING: TYPESAFE_API_KEY' && ! printf '%s' "$OUT" | jq -e '.gauge | test("reason=")' >/dev/null && ok "stubbed gauge answers: no key warning" || bad "gauge stub" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING: TYPESAFE_API_KEY' && ok "--no-gauge: no key warning" || bad "gauge off" "rc=$RC err=$ERR"
JEV_DISABLE=1 dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING: TYPESAFE_API_KEY' && ok "JEV_DISABLE=1: a deliberate off, no key warning" || bad "gauge disabled" "rc=$RC err=$ERR"

echo "--- relay-name collision (#23 B9) ----------------------------------------"
AG_CLASH='{"result":{"agents":[{"name":"orchestrator","pane_id":"w9:p1","workspace_id":"w9","agent_status":"idle"}]}}'
HERDR_STUB_AGENTS="$AG_CLASH" dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'workspace w9' && printf '%s' "$ERR" | grep -qF -- '--relay-to orch-<org>' && ! grep -q '^pane split' "$HERDR_STUB_LOG" && ! grep -q '^agent start' "$HERDR_STUB_LOG"; then ok "no relay target + live 'orchestrator' in another workspace: refused (exit 2) naming w9 and --relay-to orch-<org>, no split"; else bad "relay clash" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_AGENTS='{"result":{"agents":[{"name":"orchestrator","pane_id":"w9:p1","agent_status":"idle"}]}}' dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'workspace w9' && ! grep -q '^pane split' "$HERDR_STUB_LOG" && ok "the clash is read from the pane id when the agent row has no workspace_id" || bad "relay clash pane id" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS="$AG_CLASH" dw --name lane-a --todo lane-a --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && grep -q '^pane split' "$HERDR_STUB_LOG" && ok "--relay-to given: an 'orchestrator' elsewhere is no clash" || bad "relay clash with target" "rc=$RC err=$ERR"
HERDR_ORG_RELAY_TO=orch-env HERDR_STUB_AGENTS="$AG_CLASH" dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ok "HERDR_ORG_RELAY_TO given: an 'orchestrator' elsewhere is no clash" || bad "relay clash with env" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS="{\"result\":{\"agents\":[{\"name\":\"orchestrator\",\"pane_id\":\"${HERDR_PANE_ID%%:*}:p2\",\"workspace_id\":\"${HERDR_PANE_ID%%:*}\"}]}}" dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$ERR" | grep -q 'no relay target' && ok "'orchestrator' in this workspace: no refusal, today's warning stays" || bad "relay same ws" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS='{"result":{"agents":[{"name":"orch-z","pane_id":"w9:p1","workspace_id":"w9"}]}}' dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$ERR" | grep -q 'no relay target' && ok "no 'orchestrator' anywhere: today's warning, no refusal" || bad "relay no clash" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS_FAIL=1 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$ERR" | grep -q 'no relay target' && ok "agent list unreadable: no refusal (nothing to prove a clash), today's warning" || bad "relay list fail" "rc=$RC err=$ERR"
# Review I3-r2: ONE relay literal: the L18 rename in the orchestrator skill
# equals every bootstrap `export HERDR_ORG_RELAY_TO=` (orchestrator and
# herdr-setup), so the pointers' to= is the name the orchestrator awaits on.
ren=$(sed -n 's/^ *herdr agent rename "\$HERDR_PANE_ID" \([^ ]*\).*/\1/p' "$SKILLS/herdr-orchestrator/SKILL.md" | head -1)
exps=$(grep -h 'export HERDR_ORG_RELAY_TO=' "$SKILLS/herdr-orchestrator/SKILL.md" "$PLUGIN/skills/herdr-setup/SKILL.md")
vals=$(printf '%s\n' "$exps" | sed 's/.*export HERDR_ORG_RELAY_TO=\([^ `]*\).*/\1/' | sort -u)
[ -n "$ren" ] && [ "$vals" = "$ren" ] && [ "$(printf '%s\n' "$exps" | grep -c .)" -ge 3 ] && ok "one relay literal: the L18 rename '$ren' equals every bootstrap HERDR_ORG_RELAY_TO export (review I3-r2)" || bad "relay literal" "rename=$ren exports=$vals"

echo "--- launch budget and start robustness (O6a) --------------------------"
printf '%s' "$(startline)" | grep -oF "$HERDR_ORG_ROOT $PLUGIN/scripts/board" | wc -l | tr -d ' ' >"$TMP/n"
[ "$(cat "$TMP/n")" = 1 ] && ok "default pointer names the board command exactly once" || bad "board once" "count=$(cat "$TMP/n")"
dw --name lane-a --todo lane-a --no-gauge --direction right --relay-to orch-x -- --permission-mode bypassPermissions
pf=$(printf '%s' "$OUT" | jq -r '.pointer_filed'); full=$(printf '%s' "$OUT" | jq -r '.launch_bytes')
[ "$pf" = false ] && [ "$full" -le 900 ] && ok "default pointer fits the 900-byte budget ($full bytes)" || bad "default budget" "pf=$pf bytes=$full"
MAX=$((full - 1))
DISPATCH_LAUNCH_MAX=$MAX dw --name lane-a --todo lane-a --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions
S=$(startline)
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e --argjson m "$MAX" '.pointer_filed == true and .launch_bytes <= $m' >/dev/null && printf '%s' "$S" | grep -qF 'newest [POINTER] comment' && sh "$PLUGIN/scripts/board" get lane-a | grep -F '**[POINTER]** you own todo lane-a.' | grep -qF 'relay_send to="orch-x"'; then ok "over budget: the full pointer filed as **[POINTER]**, a short one launched"; else bad "budget file" "max=$MAX rc=$RC out=$OUT err=$ERR start=$S"; fi
DISPATCH_LAUNCH_MAX=300 dw --name lane-a --no-gauge --prompt "$(printf 'x%.0s' $(seq 1 400))" -- --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'over the 300-byte budget' && ! grep -q 'pane split' "$HERDR_STUB_LOG" && ok "over-budget --prompt with no todo to file on: refused before any split" || bad "budget prompt" "rc=$RC err=$ERR"
# Review M6: the typed line herdr 0.7.5 put into a probe pane's shell for this
# pointer and these args, captured live 2026-11-30 through zsh preexec
# (/tmp/org-doctrine-0-1-11_m6/probe.sh, a fake claude first on PATH): 173 bytes.
TYPED=$(cat <<'EOF'
claude --model sonnet --effort medium --permission-mode bypassPermissions 'you own todo m6-probe-lane. It'\''s a probe: "quoted" $HOME & | ; chars, board get m6-probe-lane.'
EOF
)
dw --name lane-a --no-gauge --prompt 'you own todo m6-probe-lane. It'"'"'s a probe: "quoted" $HOME & | ; chars, board get m6-probe-lane.' -- --model sonnet --effort medium --permission-mode bypassPermissions
tb=$(printf '%s' "$TYPED" | wc -c | tr -d ' ')
# The capture is older than ` --session-id <uuid>` (marketplace#20), which costs 50 bytes.
[ $RC -eq 0 ] && [ "$tb" = 173 ] && printf '%s' "$OUT" | jq -e --argjson t "$((tb + 50))" '.launch_bytes == $t' >/dev/null && ok "launch_len equals the live-captured herdr typed line (173 bytes, review M6) plus 50 for the session id" || bad "typed line pin" "rc=$RC tb=$tb out=$OUT"
np=$(sh "$PLUGIN/scripts/board" get lane-a | grep -c 'POINTER\]')
DISPATCH_LAUNCH_MAX=300 dw --name lane-a --todo lane-a --no-gauge --prompt "$(printf 'x%.0s' $(seq 1 400))" -- --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'custom --prompt over budget is refused' && ! grep -q 'pane split' "$HERDR_STUB_LOG" && [ "$(sh "$PLUGIN/scripts/board" get lane-a | grep -c 'POINTER\]')" = "$np" ] && ok "over-budget custom --prompt WITH a todo: refused, nothing filed as [POINTER] (review M3)" || bad "budget prompt todo" "rc=$RC err=$ERR"
DISPATCH_LAUNCH_MAX=60 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'even the short pointer' && ! grep -q 'pane split' "$HERDR_STUB_LOG" && ok "short pointer still over budget: refused before any split" || bad "budget short" "rc=$RC err=$ERR"
# START TIMEOUT (marketplace#18): the stub's `pane read` returns
# $HERDR_STUB_PANE_FRAME (empty = unreadable frame).
lastc() { sh "$PLUGIN/scripts/board" get lane-a | grep -E "$1" | tail -1; }
HERDR_STUB_PANE_FRAME="$(printf 'Restored session: Fri Oct 31 09:12:44 CET 2026\nclaude --permission-mode bypassPermissions you own todo lane-a\nxve@mac mkt %% ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.start_attempts == 2' >/dev/null && [ "$(grep -c '^pane split' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane read w1:p9' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, Restored session, no agent]**' && ! grep -qE '^(agent prompt|pane run|pane send|agent send)' "$HERDR_STUB_LOG"; then ok "#18 start timeout, pane shows Restored session: one pane read, closed, [DISPATCH-RETRY: w1:p9, Restored session, no agent] filed, ONE retry started, nothing typed"; else bad "#18 timeout once" "rc=$RC out=$OUT err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
[ $RC -eq 0 ] && printf '%s' "$rt" | grep -qF '[DISPATCH-RETRY: w1:p9, frame unreadable]' && ok "#18 start timeout, unreadable frame: retried once, why=frame unreadable" || bad "#18 unreadable" "rc=$RC rt=$rt"
HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
fl=$(lastc 'DISPATCH-FAILED')
[ $RC -eq 1 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane split' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane close w1:pA' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$fl" | grep -qF '**[DISPATCH-FAILED: w1:pA]**' && printf '%s' "$fl" | grep -qF 'second attempt; pane w1:pA closed, no third try' && printf '%s' "$ERR" | grep -qF '[DISPATCH-FAILED: w1:pA]' && ok "#18 start timeout twice: [DISPATCH-FAILED: w1:pA] filed, both splits closed (ruling 2246), exit 1, no third try" || bad "#18 timeout twice" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_CLOSE_FAIL=1 HERDR_STUB_PANE_FRAME="Restored session" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 1 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$ERR" | grep -q 'NOT retrying' && ok "#18 start timeout + failed close on attempt 1: no retry (unchanged I2 path)" || bad "#18 close fail" "rc=$RC err=$ERR"
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_PANE_FRAME="$(printf '╭───╮\n│ ✻ Welcome to Claude Code │\n> \n  ? for shortcuts')" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
fl=$(lastc 'DISPATCH-RECOVERED')
[ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane split' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF '[DISPATCH-RECOVERED: w1:p9, timeout:frame-only]' && ok "#18 start timeout, pane shows a live agent: NOT retried, NOT closed, [DISPATCH-RECOVERED] filed, exit 3" || bad "#18 live agent" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"
# Review F1 (bounce 1): the visible frame holds the shell's echo of the typed
# launch line, so a pointer carrying agent marker words must not make a bare
# shell read as a live agent. Echo wrapped at 40 columns, apostrophe quoted
# the way herdr types it ('\''), pointer naming "Claude Code" and "esc to
# interrupt": expect the no-agent path (close + ONE retry).
P18="you own todo lane-a: fix the Claude Code hook's esc to interrupt path"
HERDR_STUB_PANE_FRAME="$(printf '%s\n' 'Restored session: Fri Oct 31 09:12:44 CET 2026' "xve@mac mkt % claude --permission-mode bypa" "ssPermissions 'you own todo lane-a: fix th" "e Claude Code hook'\\''s esc to interrupt " "path'" 'xve@mac mkt % ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge --prompt "$P18" -- --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
if [ $RC -eq 0 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, Restored session, no agent]**'; then ok "#18 F1 echoed pointer with marker words (wrapped, quoted apostrophe): NOT a live agent, closed + retried once"; else bad "#18 F1 echoed pointer" "rc=$RC err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
# Same, but the restore output interleaves INTO the echo, so the typed line is
# not stripped: only TUI-shaped markers may count, not a bare "Claude Code".
HERDR_STUB_PANE_FRAME="$(printf '%s\n' "xve@mac mkt % claude --permission-mode bypassPermissions 'you own todo lane-a: fix the Claude Code" 'Restored session: Fri Oct 31 09:12:44 CET 2026' " hook'" 'xve@mac mkt % ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge --prompt "you own todo lane-a: fix the Claude Code hook" -- --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
if [ $RC -eq 0 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, Restored session, no agent]**'; then ok "#18 F1 interleaved echo naming Claude Code: NOT a live agent (TUI shapes only), closed + retried once"; else bad "#18 F1 interleaved echo" "rc=$RC err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
# The real TUI still counts when the pointer names the same words.
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_PANE_FRAME="$(printf '%s\n' "xve@mac mkt % claude --permission-mode bypassPermissions 'you own todo lane-a: fix the Claude Code hook'" '╭───╮' '│ ✻ Welcome to Claude Code │' '> ' '  ⏵⏵ bypass permissions on (shift+tab to cycle)')" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge --prompt "you own todo lane-a: fix the Claude Code hook" -- --permission-mode bypassPermissions
fl=$(lastc 'DISPATCH-RECOVERED')
if [ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF '[DISPATCH-RECOVERED: w1:p9, timeout:frame-only]'; then ok "#18 F1 real TUI behind a marker-word pointer: still a live agent, NOT closed"; else bad "#18 F1 real TUI" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"; fi
# marketplace#29 F6: a bare PHRASE from the pointer must not read as a live
# agent when the echo cut misses. Only a footer/banner/dialog ROW shape counts,
# and a row whose text (spaces ignored) is part of the typed launch line is the
# echo, never the TUI. P1: restore output interleaved into the echo, the
# continuation row starting with "? for shortcuts".
P29="you own todo lane-a: check the ? for shortcuts footer and the esc to interrupt spinner"
S29=29292929-2929-4929-8929-292929292929
HERDR_STUB_PANE_FRAME="$(printf '%s\n' "xve@mac mkt % claude --permission-mode bypassPermissions --model sonnet --effort high --session-id $S29 'you own todo lane-a: check the" 'Restored session: Fri Oct 31 09:12:44 CET 2026' " ? for shortcuts footer and the esc to interrupt spinner'" 'xve@mac mkt % ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge --prompt "$P29" -- --session-id $S29 --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
if [ $RC -eq 0 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, Restored session, no agent]**'; then ok "#29 F6 P1 interleaved echo, row starting with a footer phrase: bare shell, closed + retried once"; else bad "#29 F6 P1 interleaved" "rc=$RC err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
# P2: soft wrap with the trailing space trimmed, so the joined rows lose a
# space and the quoted-pointer cut misses.
HERDR_STUB_PANE_FRAME="$(printf '%s\n' "xve@mac mkt % claude --permission-mode bypassPermissions --model sonnet --effort high --session-id $S29 'you own todo lane-a: check the ? for" "shortcuts footer and the" "esc to interrupt spinner'" 'xve@mac mkt % ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge --prompt "$P29" -- --session-id $S29 --permission-mode bypassPermissions
rt=$(lastc 'DISPATCH-RETRY')
if [ $RC -eq 0 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, bare shell, no agent]**'; then ok "#29 F6 P2 trimmed soft wrap, row starting with esc to interrupt: bare shell, closed + retried once"; else bad "#29 F6 P2 trimmed wrap" "rc=$RC err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
# REAL FRAMES (marketplace#29), captured 2026-12-01 from herdr 0.7.5
# `pane read --format text` on Claude Code v2.1.333 in a pane split for the
# probe and closed after; paths and host redacted, trailing spaces trimmed.
FX="$HERE/fixtures"
# A bare shell holding a real 262-column hard-wrapped echo of a pointer that
# names all three phrases (typed with `:` so no claude started).
PFX="you own todo probe-lane: check the trust this folder dialog, the ? for shortcuts footer and the esc to interrupt spinner. aaaa bbbb cccc dddd eeee ffff gggg hhhh iiii jjjj kkkk llll mmmm nnnn oooo pppp qqqq rrrr ssss tttt uuuu vvvv wwww xxxx yyyy zzzz again the ? for shortcuts footer and the esc to interrupt spinner and the trust this folder dialog; aaaa bbbb cccc dddd eeee ffff gggg hhhh iiii jjjj kkkk llll mmmm nnnn oooo pppp qqqq rrrr ssss tttt uuuu vvvv wwww xxxx yyyy zzzz end of probe."
for fx in frame-bare-shell frame-bare-shell-wrapped; do
  HERDR_STUB_PANE_FRAME="$(cat "$FX/$fx.txt")" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge --prompt "$PFX" -- --permission-mode bypassPermissions
  rt=$(lastc 'DISPATCH-RETRY')
  if [ $RC -eq 0 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 2 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rt" | grep -qF '**[DISPATCH-RETRY: w1:p9, bare shell, no agent]**'; then ok "#29 real $fx: bare shell, closed + retried once"; else bad "#29 real $fx" "rc=$RC err=$ERR rt=$rt log=$(cat "$HERDR_STUB_LOG")"; fi
done
# P5 + the trust dialog: a live agent whose banner scrolled off (accept-edits
# footer only), the full start, and the trust dialog with No preselected (it
# renders only the selected row, so no "trust this folder" text).
for fx in frame-accept-edits-visible frame-accept-edits-recent frame-trust-no frame-trust-folder-358 frame-trust-folder-358-short frame-trust-repo-358; do
  HERDR_STUB_WAIT_FAIL=1   HERDR_STUB_PANE_FRAME="$(cat "$FX/$fx.txt")" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode acceptEdits
  fl=$(lastc 'DISPATCH-RECOVERED')
  if [ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF 'pane shows: agent)' && printf '%s' "$fl" | grep -qF '[DISPATCH-RECOVERED: w1:p9, timeout:frame-only]'; then ok "#29 real $fx: live agent, NOT retried, NOT closed"; else bad "#29 real $fx" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"; fi
done
# marketplace#31 (c): REAL default-mode ("⏸ manual mode on · ? for shortcuts")
# and bypass footers, captured 2026-12-06 from herdr `pane read --source recent`
# on Claude Code v2.1.337 in a 176-column split, started by a real
# `herdr agent start` (launch row `claude ... '<pointer>'`, no `:` prefix)
# whose pointer names both footer phrases. Host, cwd and plan redacted.
PREAL="reply with exactly: ok (this probe names the ? for shortcuts footer and the esc to interrupt spinner)"
for pair in frame-default-mode-176:default frame-bypass-176:bypassPermissions; do
  fx=${pair%%:*}; mode=${pair##*:}
  HERDR_STUB_WAIT_FAIL=1   HERDR_STUB_PANE_FRAME="$(cat "$FX/$fx.txt")" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge --prompt "$PREAL" -- --permission-mode "$mode"
  fl=$(lastc 'DISPATCH-RECOVERED')
  if [ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF 'pane shows: agent)'; then ok "#31 real $fx: live agent under a real launch row naming the footer, NOT retried, NOT closed"; else bad "#31 real $fx" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"; fi
done
# The echo ends where the typed text ends: a REAL default-mode footer below it
# still counts even when the pointer names the same phrase (a substring-only
# echo test would drop it and retry over a live agent).
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_PANE_FRAME="$(printf '%s\n' "xve@mac mkt % claude --permission-mode bypassPermissions --model sonnet --effort high 'you own todo lane-a: check the ? for" " shortcuts footer and the esc to interrupt spinner'" '' '─────' '❯ ' '─────' '  ? for shortcuts')" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge --prompt "$P29" -- --permission-mode bypassPermissions
fl=$(lastc 'DISPATCH-RECOVERED')
if [ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF 'pane shows: agent)'; then ok "#29 real footer below an echo naming the same phrase: live agent, NOT closed"; else bad "#29 footer after echo" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"; fi
# marketplace#31 (a): the launch row has scrolled off, so no row starts the
# echo; a real default-mode footer whose text lies inside a pointer that names
# the same phrase must still read as a live agent, not be swallowed as echo
# (only rows ABOVE the first TUI-shaped row may be echo).
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_PANE_FRAME="$(printf '%s\n' '─────' '❯ ' '─────' '  ? for shortcuts')" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge --prompt "$P29" -- --permission-mode bypassPermissions
fl=$(lastc 'DISPATCH-RECOVERED')
if [ $RC -eq 3 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$fl" | grep -qF 'pane shows: agent)'; then ok "#31 (a) no launch row in view, footer inside the pointer text: live agent, NOT closed"; else bad "#31 (a) scrolled-off launch row" "rc=$RC err=$ERR fl=$fl log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 1 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && ok "deterministic start failure: no retry, the split pane is closed" || bad "start bad" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_CLOSE_FAIL=1 HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
inc=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'INCIDENT' | tail -1)
if [ $RC -eq 1 ] && [ "$(grep -c '^pane split' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$ERR" | grep -q 'NOT retrying' && printf '%s' "$inc" | grep -q 'pane w1:p9 NOT closed (herdr pane close failed), no retry'; then ok "start timeout + failed pane close: no retry, exit 1 naming the stray pane, INCIDENT carries the real close outcome (review I2)"; else bad "timeout close fail" "rc=$RC err=$ERR inc=$inc log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_CLOSE_FAIL=1 HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q 'pane w1:p9 NOT closed' && ! printf '%s' "$ERR" | grep -q '(pane closed)' && ok "deterministic failure + failed pane close: the error names the stray pane, never says closed" || bad "bad close fail" "rc=$RC err=$ERR"
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
! grep -q '^pane close' "$HERDR_STUB_LOG" && ok "successful start: the pane is kept" || bad "pane kept" "$(cat "$HERDR_STUB_LOG")"
: >"$HERDR_STUB_LOG"
HERDR_STUB_START=slow sh "$DW" --name lane-a --todo lane-a --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions >/dev/null 2>&1 &
dwpid=$!
# Wait for the event, not for a time (#35). The start, not the split: its line
# is logged before dispatch-worker has read the pane id it has to close.
n=0; until grep -q '^agent start' "$HERDR_STUB_LOG" || [ $n -ge 150 ]; do sleep 0.2; n=$((n + 1)); done
kill -TERM "$dwpid" 2>/dev/null; wait "$dwpid"; RC=$?
[ "$RC" -ne 0 ] && grep -q '^pane close w1:p9' "$HERDR_STUB_LOG" && ok "TERM during a slow start: the split pane is closed (best-effort trap), non-zero exit" || bad "term" "rc=$RC log=$(cat "$HERDR_STUB_LOG")"
echo "--- herdr 0.9.5: not ready, busy worker, nothing closed over a live agent (#21) ---"
AG_WORK='{"result":{"agents":[{"agent":"claude","name":"lane-a","pane_id":"w1:p9","agent_status":"working"}]}}'
AG_IDLE_UNNAMED='{"result":{"agents":[{"agent":"claude","pane_id":"w1:p9","agent_status":"idle"}]}}'
AG_BLOCKED='{"result":{"agents":[{"agent":"claude","name":"lane-a","pane_id":"w1:p9","agent_status":"blocked"}]}}'
TUI_FRAME="$(printf '╭───╮\n│ ✻ Welcome to Claude Code │\n> \n  ? for shortcuts')"
nboard() { sh "$PLUGIN/scripts/board" get lane-a | grep -c "$1"; }
cnt() { grep -c "$1" "$HERDR_STUB_LOG"; }
# agent list reads after the agent start line: the relay-target read before the
# split is not part of the start-failure paths (#23 B9 added it).
cnt_sl() { awk '/^agent start/ { s = 1; next } s && /^agent list/ { c++ } END { print c + 0 }' "$HERDR_STUB_LOG"; }
# A2: a busy worker is success. herdr times out on its readiness check, but its own list shows the agent working.
nf=$(nboard 'DISPATCH-FAILED'); nr=$(nboard 'DISPATCH-RETRY'); nrc=$(nboard 'DISPATCH-RECOVERED')
HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.submit == "launch-arg" and .pane_id == "w1:p9" and .state == "working" and .start_note == "timeout:herdr-listed"' >/dev/null && [ "$(nboard 'DISPATCH-FAILED')" = "$nf" ] && [ "$(nboard 'DISPATCH-RETRY')" = "$nr" ] && [ "$(nboard 'DISPATCH-RECOVERED')" = "$nrc" ]; then ok "A2 start times out, herdr lists the agent working: started (submit=launch-arg), exit 0, no close, no retry, no [DISPATCH-FAILED], no [DISPATCH-RECOVERED] marker (F3)"; else bad "A2 busy worker" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
# A3: herdr's list wins over a frame that shows nothing; the frame is saved.
rm -f "$TMP"/dispatch-worker-w1_p9.*
HERDR_STUB_PANE_FRAME="$(printf 'Restored session: Fri Oct 31 09:12:44 CET 2026\nxve@mac mkt %% ')" HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && grep -q 'Restored session' "$TMP"/dispatch-worker-w1_p9.??????; then ok "A3 timeout, frame shows no agent, herdr lists one: no close, no retry, frame saved to a mktemp file dispatch-worker-w1_p9.XXXXXX"; else bad "A3 herdr wins" "rc=$RC err=$ERR frame=$(cat "$TMP"/dispatch-worker-w1_p9.* 2>&1) log=$(cat "$HERDR_STUB_LOG")"; fi
# B2 (#23): a symlink pre-placed at the old fixed frame name is never written through; the frame lands in a fresh mktemp file whose path the stderr line and the board filing name.
rm -f "$TMP"/dispatch-worker-w1_p9.*; printf 'victim-untouched\n' >"$TMP/victim"; ln -s "$TMP/victim" "$TMP/dispatch-worker-w1_p9.frame"
HERDR_STUB_PANE_FRAME="$(printf 'Restored session: Fri Oct 31 09:12:44 CET 2026\nxve@mac mkt %% ')" HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
ff=$(ls "$TMP"/dispatch-worker-w1_p9.* 2>/dev/null | grep -v '\.frame$' | head -1)
if [ "$(cat "$TMP/victim")" = victim-untouched ] && [ -L "$TMP/dispatch-worker-w1_p9.frame" ] && [ -n "$ff" ] && [ ! -L "$ff" ] && grep -q 'Restored session' "$ff" && printf '%s' "$ERR" | grep -qF "start timeout frame saved to $ff" && lastc 'DISPATCH-RETRY' | grep -qF "frame saved to $ff: "; then ok "B2 symlink pre-planted at the old frame name: target untouched, frame in a fresh mktemp file, path named on stderr and in the board filing"; else bad "B2 frame symlink" "victim=$(cat "$TMP/victim") ff=$ff err=$ERR retry=$(lastc 'DISPATCH-RETRY')"; fi
rm -f "$TMP"/dispatch-worker-w1_p9.* "$TMP/victim"
# A5: herdr confirms no agent: exactly one retry as before, and the lookup precedes the close.
HERDR_STUB_PANE_FRAME="xve@mac mkt % " HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^pane split')" = 2 ] && [ "$(cnt '^agent start')" = 2 ] && [ "$(cnt '^pane close w1:p9')" = 1 ] && awk '/^agent list/ { l = 1 } /^pane close/ { if (l) ok = 1; exit } END { exit ok ? 0 : 1 }' "$HERDR_STUB_LOG"; then ok "A5 herdr confirms no agent in the pane: exactly one retry, agent list read before the pane close"; else bad "A5 confirmed none" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
# A5: herdr cannot be asked: nothing closed, nothing retried, pane named.
HERDR_STUB_AGENTS_FAIL=1 HERDR_STUB_PANE_FRAME="xve@mac mkt % " HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$ERR" | grep -q 'could not be read' && sh "$PLUGIN/scripts/board" get lane-a | grep 'DISPATCH-FAILED' | tail -1 | grep -qF 'pane w1:p9 is NOT closed and NOT retried'; then ok "A5 herdr cannot be asked: pane left open and named, no retry, exit 1"; else bad "A5 unknown" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
# A3: a non-timeout start failure with an agent listed in the pane is not closed either.
HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.start_note == "failed:herdr-listed"' >/dev/null; then ok "A3 start fails for another reason but herdr lists an agent in the pane: kept, not closed"; else bad "A3 failed but listed" "rc=$RC out=$OUT err=$ERR"; fi
# F2 (bounce 1, R2): settle polling covers every start failure that is not a usage error. herdr's list says none twice, then working.
nf=$(nboard 'DISPATCH-FAILED'); nr=$(nboard 'DISPATCH-RETRY'); nrc=$(nboard 'DISPATCH-RECOVERED')
HERDR_STUB_AGENTS_AFTER=3 HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=namenf DISPATCH_SETTLE_SECS=3 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && [ "$(cnt_sl)" = 3 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.start_note == "failed:herdr-listed" and .submit == "launch-arg" and .start_attempts == 1' >/dev/null && [ "$(nboard 'DISPATCH-FAILED')" = "$nf" ] && [ "$(nboard 'DISPATCH-RETRY')" = "$nr" ] && [ "$(nboard 'DISPATCH-RECOVERED')" = "$nrc" ]; then ok "F2a agent_name_not_found, agent listed on the 3rd read, SETTLE>0: pane kept, no close, no retry, exit 0"; else bad "F2a name not found" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_AGENTS_AFTER=3 HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=timeout DISPATCH_SETTLE_SECS=3 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && [ "$(cnt_sl)" = 3 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.start_note == "timeout:herdr-listed" and .start_attempts == 1' >/dev/null && [ "$(nboard 'DISPATCH-FAILED')" = "$nf" ] && [ "$(nboard 'DISPATCH-RETRY')" = "$nr" ]; then ok "F2b start timeout, agent listed on the 3rd read, SETTLE>0: pane kept, no close, no retry, exit 0"; else bad "F2b timeout settle" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
for ue in bad badname nopane; do
  HERDR_STUB_START=$ue DISPATCH_SETTLE_SECS=3 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
  if [ $RC -eq 1 ] && [ "$(cnt_sl)" = 1 ] && [ "$(cnt '^pane close w1:p9')" = 1 ]; then ok "F2c usage error ($ue, herdr 0.9.5's real shape): one list read after the start, no settle wait, pane closed, exit 1"; else bad "F2c usage error $ue" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
done
# A1: agent_not_ready (trust dialog) never closes the pane.
HERDR_STUB_START=notready HERDR_STUB_TRUST=1 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 3 ] && [ "$(cnt '^pane split')" = 1 ] && [ "$(cnt '^agent start')" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && ! grep -q 'send-keys' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.state == "trust-prompt" and .trust == "prompt" and .start_note == "not-ready:unlisted"' >/dev/null && printf '%s' "$ERR" | grep -q -- '--accept-trust'; then ok "A1 agent_not_ready without --accept-trust: pane kept, state=trust-prompt, hint, no key sent, exit 3"; else bad "A1 not ready" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_START=notready HERDR_STUB_TRUST=1 dw --name lane-a --todo lane-a --no-gauge --accept-trust -- --permission-mode bypassPermissions
keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' ')
if [ $RC -eq 0 ] && [ "$(cnt '^agent start')" = 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && [ "$keys" = "up enter " ] && printf '%s' "$OUT" | jq -e '.trust == "accepted" and .submit == "launch-arg"' >/dev/null; then ok "A1 agent_not_ready with --accept-trust: trust keys sent (up, enter), start re-checked (working), exit 0, pane kept"; else bad "A1 accept" "rc=$RC out=$OUT keys=$keys err=$ERR"; fi
# B4 (#23): the not-ready path never polls: with a settle window the list read count after the start equals the no-settle count.
HERDR_STUB_START=notready HERDR_STUB_TRUST=1 DISPATCH_SETTLE_SECS=0 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
n_ns=$(cnt_sl); rc_ns=$RC
HERDR_STUB_START=notready HERDR_STUB_TRUST=1 DISPATCH_SETTLE_SECS=3 dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
n_st=$(cnt_sl)
if [ "$rc_ns" -eq 3 ] && [ $RC -eq 3 ] && [ "$n_ns" -ge 1 ] && [ "$n_ns" = "$n_st" ] && ! grep -q '^pane close' "$HERDR_STUB_LOG"; then ok "B4 agent_not_ready with DISPATCH_SETTLE_SECS=3: $n_st list read(s) after the start, the same as with no settle ($n_ns), exit 3, pane kept"; else bad "B4 not-ready no settle" "no-settle=$n_ns settle=$n_st rc=$rc_ns/$RC"; fi
# A4: a started-but-unconfirmed pane still gets the post-start bookkeeping.
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a someone-else >/dev/null 2>&1
SIDF="/tmp/claude-herdr-org-lanes-dwtest-$$"; rm -f "$SIDF"
HERDR_STUB_WAIT_FAIL=1 CLAUDE_CODE_SESSION_ID="dwtest-$$" HERDR_STUB_PANE_FRAME="$TUI_FRAME" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 3 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && grep -q '^pane rename w1:p9 lane-a: lane-a$' "$HERDR_STUB_LOG" && grep -q '^agent rename w1:p9 lane-a$' "$HERDR_STUB_LOG" && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "in_progress" and .owner == "lane-a"' >/dev/null && grep -q ' dispatch lane-a lane-a$' "$SIDF"; then ok "A4 frame shows an agent herdr does not list: exit 3, pane labelled, todo owned and in_progress, lane marker, agent renamed"; else bad "A4 bookkeeping" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG") marker=$(cat "$SIDF" 2>&1)"; fi
rm -f "$SIDF"
HERDR_STUB_PANE_FRAME="$TUI_FRAME" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e '.submit == "launch-arg" and .start_note == "timeout:frame-only"' >/dev/null; then ok "A4 frame shows an agent herdr did not list yet, but herdr then reports it working: confirmed, exit 0, start_note kept"; else bad "A4 late confirm" "rc=$RC out=$OUT err=$ERR"; fi
HERDR_STUB_AGENTS="$AG_IDLE_UNNAMED" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && grep -q '^agent rename w1:p9 lane-a$' "$HERDR_STUB_LOG"; then ok "A4 herdr lists the agent idle and unnamed: renamed, exit 0"; else bad "A4 rename" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
nrc=$(nboard 'DISPATCH-RECOVERED')
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_AGENTS="$AG_BLOCKED" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 3 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && ! grep -q '^agent rename' "$HERDR_STUB_LOG" && [ "$(nboard 'DISPATCH-RECOVERED')" = "$((nrc + 1))" ]; then ok "A4 herdr lists the agent blocked (named): kept, exit 3, no rename, [DISPATCH-RECOVERED] filed (F3)"; else bad "A4 blocked" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
# CLAIM TIMING: the todo is claimed before the start, and a late write never
# undoes what the orchestrator did while the start blocked (rev-ci-warnings
# 2026-12-13: [ORCH L9 ACCEPT] set verified, the returning start set it back).
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a "" >/dev/null 2>&1
HERDR_STUB_START=claimcheck dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cat "$HERDR_STUB_LOG.claim" 2>/dev/null)" = "in_progress lane-a" ]; then ok "C1 the todo is owned and in_progress before agent start returns"; else bad "C1 early claim" "rc=$RC during-start=$(cat "$HERDR_STUB_LOG.claim" 2>&1) err=$ERR"; fi
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a "" >/dev/null 2>&1
HERDR_STUB_START=orchacts dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "verified" and .owner == ""' >/dev/null; then ok "C2 the orchestrator verified the lane during the start: dispatch-worker leaves verified and the cleared owner alone"; else bad "C2 no flip-back" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a someone-else >/dev/null 2>&1
HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "pending" and .owner == "someone-else"' >/dev/null; then ok "C3 a failed start gives the claim back: status and owner as before the dispatch"; else bad "C3 claim restored" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a someone-else >/dev/null 2>&1
HERDR_STUB_START=stolen dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "in_progress" and .owner == "thief"' >/dev/null; then ok "C4 a failed start never overwrites a claim someone else changed meanwhile"; else bad "C4 stolen claim kept" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
sh "$PLUGIN/scripts/board" set-status lane-a pending >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a someone-else >/dev/null 2>&1
HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=timeout dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "in_progress" and .owner == "lane-a"' >/dev/null; then ok "C5 a recovered start (herdr lists the agent working) keeps the claim"; else bad "C5 recovered keeps claim" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
sh "$PLUGIN/scripts/board" set-status lane-a in_progress >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a lane-a >/dev/null 2>&1
HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && sh "$PLUGIN/scripts/board" get lane-a --json | jq -e '.status == "in_progress" and .owner == "lane-a"' >/dev/null; then ok "C6 a todo already owned by the lane and in_progress: no-op claim, a failed start leaves it as it was"; else bad "C6 no-op claim" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
# CLAIM HARDENING (#29). H1: a failed `board get` never claims blind.
bstate() { sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}'; }
pre() { sh "$PLUGIN/scripts/board" set-status lane-a "$1" >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a "$2" >/dev/null 2>&1; }
pre pending someone-else
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && printf '%s' "$ERR" | grep -q 'lane-a.*NOT claimed'; then ok "H1 board get fails twice on an existing todo: no blind claim, owner kept, one warning naming the todo"; else bad "H1 no blind claim" "rc=$RC board=$(bstate) err=$ERR"; fi
pre pending someone-else; rm -f "$HERDR_STUB_LOG.getfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get-once HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && ! printf '%s' "$ERR" | grep -q 'NOT claimed'; then ok "H1 one failed get is retried: the claim lands and a failed start restores it"; else bad "H1 get retried" "rc=$RC board=$(bstate) err=$ERR"; fi
dw --name ghost-todo --todo ghost-todo --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'NOT claimed'; then ok "H1 a todo that does not exist keeps today's behaviour: dispatch goes on, no claim warning"; else bad "H1 missing todo" "rc=$RC err=$ERR"; fi
# H2: set-owner ok, set-status fails: the owner is rolled back at once.
pre pending ""
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":""}' ]; then ok "H2 set-status fails, then the start fails: pending and no owner, as before the dispatch"; else bad "H2 rollback" "rc=$RC board=$(bstate) err=$ERR"; fi
pre pending ""
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(bstate)" = '{"status":"pending","owner":""}' ] && printf '%s' "$ERR" | grep -q 'NOT claimed'; then ok "H2 set-status fails, the start succeeds: owner rolled back, dispatch goes on unclaimed with a warning"; else bad "H2 unclaimed start" "rc=$RC board=$(bstate) err=$ERR"; fi
# H3: a live agent of the same name in another pane keeps the claim.
pre pending someone-else
HERDR_STUB_AGENT_LIVE=1 HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"in_progress","owner":"lane-a"}' ] && printf '%s' "$ERR" | grep -q 'live agent'; then ok "H3 a live same-name agent in another pane: the failed dispatch does not restore the board"; else bad "H3 live agent keeps claim" "rc=$RC board=$(bstate) err=$ERR"; fi
# H3 equality half (#29 I1): `agent get` names THIS dispatch's own split (herdr still
# binds the name to the closed pane): the claim is this dispatch's own leak, restored.
pre pending someone-else
HERDR_STUB_AGENT_LIVE=1 HERDR_STUB_AGENT_PANE=w1:p9 HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && ! printf '%s' "$ERR" | grep -q 'live agent'; then ok "H3 agent get names this dispatch's own split: not a live other agent, the failed dispatch restores the board"; else bad "H3 own split restores" "rc=$RC board=$(bstate) err=$ERR"; fi
# J1 (#31 item 1, probe T3): the owner rollback itself fails. No "rolled back", the recovery
# command is filed on the todo, and running it restores the snapshot.
pre pending someone-else; rm -f "$HERDR_STUB_LOG.ssfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rbc=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'CLAIM-ROLLBACK-FAILED' | tail -1 | sed 's/.* run: //')
left=$(bstate); rm -f "$HERDR_STUB_LOG.ssfail"
if [ $RC -eq 0 ] && [ "$left" = '{"status":"pending","owner":"lane-a"}' ] && ! printf '%s' "$ERR" | grep -q 'rolled back' && printf '%s' "$rbc" | grep -q "set-owner 'lane-a'" && sh -c "$rbc" >/dev/null 2>&1 && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ]; then ok "J1 the owner rollback fails: no 'rolled back' on stderr, [CLAIM-ROLLBACK-FAILED] carries a command that restores the owner"; else bad "J1 rollback failed" "rc=$RC left=$left now=$(bstate) rbc=$rbc err=$ERR"; fi
pre pending someone-else; rn=$(nboard 'CLAIM-ROLLBACK-FAILED')
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && printf '%s' "$ERR" | grep -q 'owner rolled back' && [ "$(nboard 'CLAIM-ROLLBACK-FAILED')" = "$rn" ]; then ok "J1 the rollback lands: 'owner rolled back' on stderr, nothing more to recover"; else bad "J1 rollback landed" "rc=$RC board=$(bstate) err=$ERR"; fi
# J2 (#31 item 2, probe T1): get fails twice AND board path fails: no claim, one warning.
pre pending someone-else
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get,path HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && printf '%s' "$ERR" | grep -q 'lane-a.*NOT claimed'; then ok "J2 get and board path both fail: no blind claim, owner kept, warning names the todo"; else bad "J2 empty root" "rc=$RC board=$(bstate) err=$ERR"; fi
# J4 (#31 item 4): herdr cannot be asked at release time: fail CLOSED, keep the claim.
pre pending someone-else; kn=$(nboard 'CLAIM-KEPT')
HERDR_STUB_AGENT_FAIL=1 HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"in_progress","owner":"lane-a"}' ] && [ "$(nboard 'CLAIM-KEPT: herdr unreadable at release, verify the lane by hand')" = "$((kn + 1))" ] && printf '%s' "$ERR" | grep -q 'herdr unreadable at release'; then ok "J4 herdr unreadable at release: the claim is kept, [CLAIM-KEPT: herdr unreadable at release, verify the lane by hand] filed"; else bad "J4 fail closed" "rc=$RC board=$(bstate) kept=$(nboard 'CLAIM-KEPT') err=$ERR"; fi
# J4: agent_not_found means no live agent: restored as before, nothing kept.
pre pending someone-else; kn=$(nboard 'CLAIM-KEPT')
HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && [ "$(nboard 'CLAIM-KEPT')" = "$kn" ] && ! printf '%s' "$ERR" | grep -q 'unreadable'; then ok "J4 agent_not_found at release: no live agent, the board is restored, no [CLAIM-KEPT]"; else bad "J4 not found restores" "rc=$RC board=$(bstate) err=$ERR"; fi
# K1 (#31 item 6, probe P2): another lane took the todo while the start blocked, then herdr is
# unreadable at release: the board shows THEIR claim, so no [CLAIM-KEPT] is filed and nothing is touched.
pre pending someone-else; kn=$(nboard 'CLAIM-KEPT')
HERDR_STUB_AGENT_FAIL=1 HERDR_STUB_START=stolen dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(bstate)" = '{"status":"in_progress","owner":"thief"}' ] && [ "$(nboard 'CLAIM-KEPT')" = "$kn" ] && printf '%s' "$ERR" | grep -q 'herdr unreadable at release'; then ok "K1 herdr unreadable at release but another lane holds the todo: no [CLAIM-KEPT] filed, board untouched, stderr note only"; else bad "K1 stolen then unreadable" "rc=$RC board=$(bstate) kept=$(nboard 'CLAIM-KEPT') kn=$kn err=$ERR"; fi
# K2 (#31 item 7, probe P1): the filed recovery command restores only while the owner is still the
# dispatch's name: another lane's claim made after the failure is left alone, and a second run is a no-op.
pre pending someone-else; rm -f "$HERDR_STUB_LOG.ssfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rbl=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'CLAIM-ROLLBACK-FAILED' | tail -1)
rbc=$(printf '%s' "$rbl" | sed 's/.* run: //'); rm -f "$HERDR_STUB_LOG.ssfail"
sh "$PLUGIN/scripts/board" set-owner lane-a other-lane >/dev/null 2>&1
sh -c "$rbc" >/dev/null 2>&1; rc1=$?
s1=$(bstate)
sh "$PLUGIN/scripts/board" set-owner lane-a lane-a >/dev/null 2>&1
sh -c "$rbc" >/dev/null 2>&1; rc2=$?; s2=$(bstate)
sh -c "$rbc" >/dev/null 2>&1; rc3=$?; s3=$(bstate)
if [ "$rc1" -eq 0 ] && [ "$s1" = '{"status":"pending","owner":"other-lane"}' ] && [ "$rc2" -eq 0 ] && [ "$s2" = '{"status":"pending","owner":"someone-else"}' ] && [ "$rc3" -eq 0 ] && [ "$s3" = "$s2" ] && printf '%s' "$rbl" | grep -qF 'only while the owner is still lane-a'; then ok "K2 the recovery command is guarded: another lane's owner untouched (rc 0), restores while the owner is still the dispatch's, a re-run is a no-op, the comment says the guard"; else bad "K2 guarded recovery" "rc1=$rc1 s1=$s1 rc2=$rc2 s2=$s2 rc3=$rc3 s3=$s3 rbl=$rbl"; fi
# K2 (review I1): the guard is owner AND status. After the failed rollback the todo is pending/lane-a;
# a later re-dispatch of the same name makes it in_progress/lane-a, and the filed command must leave that
# live lane alone and say so on one line.
pre pending someone-else; rm -f "$HERDR_STUB_LOG.ssfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rbl=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'CLAIM-ROLLBACK-FAILED' | tail -1)
rbc=$(printf '%s' "$rbl" | sed 's/.* run: //'); rm -f "$HERDR_STUB_LOG.ssfail"
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
s0=$(bstate); outk=$(sh -c "$rbc" 2>&1); rck=$?; s1=$(bstate)
if [ "$s0" = '{"status":"in_progress","owner":"lane-a"}' ] && [ "$rck" -eq 0 ] && [ "$s1" = "$s0" ] && [ "$(printf '%s\n' "$outk" | wc -l | tr -d ' ')" = 1 ] && printf '%s' "$outk" | grep -qF 'left alone: todo is no longer pending/lane-a' && printf '%s' "$rbl" | grep -qF 'status is still pending'; then ok "K2 re-dispatch of the name after the failure: the filed command leaves in_progress/lane-a alone, prints one 'left alone' line, the comment names the status guard"; else bad "K2 re-dispatch then recover" "s0=$s0 rck=$rck s1=$s1 out=$outk rbl=$rbl"; fi
# K2 (review M1): an old owner with a quote in it must not break the pasted command.
pre pending "o'brien"; rm -f "$HERDR_STUB_LOG.ssfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rbl=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'CLAIM-ROLLBACK-FAILED' | tail -1)
rbc=$(printf '%s' "$rbl" | sed 's/.* run: //'); rm -f "$HERDR_STUB_LOG.ssfail"
s0=$(bstate); outq=$(sh -c "$rbc" 2>&1); rcq=$?; s1=$(bstate)
if [ "$s0" = '{"status":"pending","owner":"lane-a"}' ] && [ "$rcq" -eq 0 ] && [ "$s1" = '{"status":"pending","owner":"o'\''brien"}' ] && [ "$(printf '%s\n' "$outq" | wc -l | tr -d ' ')" = 1 ] && printf '%s' "$outq" | grep -qF 'restored'; then ok "K2 old owner o'brien: the filed command runs, restores the owner, prints one 'restored' line"; else bad "K2 quoted owner" "s0=$s0 rcq=$rcq s1=$s1 out=$outq rbc=$rbc"; fi
# K2 (review I2, ruling R2): when the snapshot status is in_progress, the failed-rollback state
# (in_progress/name) is the same as a re-dispatch of the name, so no runnable command is filed: the
# comment gives manual instructions naming the name and the escaped old owner.
pre in_progress "o'brien"; rm -f "$HERDR_STUB_LOG.ssfail"
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
rbl=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'CLAIM-ROLLBACK-FAILED' | tail -1); rm -f "$HERDR_STUB_LOG.ssfail"
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
s0=$(bstate); rbc=$(printf '%s' "$rbl" | sed -n 's/.* run: //p'); outi=""; [ -z "$rbc" ] || outi=$(sh -c "$rbc" 2>&1); s1=$(bstate)
if [ -n "$rbl" ] && [ -z "$rbc" ] && [ "$s0" = '{"status":"in_progress","owner":"lane-a"}' ] && [ "$s1" = "$s0" ] && ! printf '%s' "$rbl" | grep -q "board set-owner 'lane-a' .*;" && printf '%s' "$rbl" | grep -qF 'herdr agent get lane-a' && printf '%s' "$rbl" | grep -qF "board set-owner 'lane-a' 'o'\\''brien'"; then ok "K2 snapshot in_progress: no runnable command filed, the comment gives manual steps naming lane-a and the escaped old owner, a re-dispatched lane keeps its owner"; else bad "K2 in_progress snapshot" "rbl=$rbl s0=$s0 s1=$s1 out=$outi"; fi
# K3 (#31 item 5, probe P5): two dispatch-worker processes of the same name run at once against one
# stub log. A's start blocks (hold), B starts and stays live; when A then fails, the todo is NOT
# restored: B's claim stands, and A names B's pane (pA, not A's own split p9).
pre pending someone-else; : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents" "$HERDR_STUB_LOG.release"
HERDR_STUB_START=hold sh "$DW" --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions >"$TMP/pa.out" 2>"$TMP/pa.err" &
pa=$!
for _ in $(seq 100); do grep -q '^agent start' "$HERDR_STUB_LOG" && break; sleep 0.1; done
sh "$DW" --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions >"$TMP/pb.out" 2>"$TMP/pb.err"; rcb=$?
: >"$HERDR_STUB_LOG.release"; wait "$pa"; rca=$?
if [ "$rca" -eq 1 ] && [ "$rcb" -eq 0 ] && grep -q '^agent start lane-a --kind claude --pane w1:p9' "$HERDR_STUB_LOG" && grep -q '^agent start lane-a --kind claude --pane w1:pA' "$HERDR_STUB_LOG" && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^pane close w1:pA' "$HERDR_STUB_LOG" && [ "$(bstate)" = '{"status":"in_progress","owner":"lane-a"}' ] && grep -q 'live agent lane-a in pane w1:pA' "$TMP/pa.err"; then ok "K3 two concurrent dispatches of one name: A's start fails after B's started, distinct splits (p9, pA), A's close leaves B's pane, the todo is not restored under B's claim"; else bad "K3 concurrent dispatches" "rca=$rca rcb=$rcb board=$(bstate) paerr=$(cat "$TMP/pa.err") log=$(cat "$HERDR_STUB_LOG")"; fi
# --timeout: short default, still overridable.
dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
grep '^agent start' "$HERDR_STUB_LOG" | grep -q -- '--timeout 20000' && ok "default agent start --timeout is 20000" || bad "default timeout" "$(cat "$HERDR_STUB_LOG")"
dw --name lane-a --todo lane-a --no-gauge --timeout 5000 -- --permission-mode bypassPermissions
grep '^agent start' "$HERDR_STUB_LOG" | grep -q -- '--timeout 5000' && ok "--timeout 5000 is passed through" || bad "explicit timeout" "$(cat "$HERDR_STUB_LOG")"

echo "--- leaving the start once the worker runs (#36) -----------------------"
AG_WORK_UNNAMED='{"result":{"agents":[{"agent":"claude","pane_id":"w1:p9","agent_status":"working"}]}}'
AG_WORK_ELSEWHERE='{"result":{"agents":[{"agent":"claude","name":"lane-a","pane_id":"w1:p7","agent_status":"working"}]}}'
AG_IDLE='{"result":{"agents":[{"agent":"claude","name":"lane-a","pane_id":"w1:p9","agent_status":"idle"}]}}'
client_gone() { [ -s "$HERDR_STUB_LOG.startpid" ] && ! kill -0 "$(cat "$HERDR_STUB_LOG.startpid")" 2>/dev/null; }
# E1: the start never reports ready, herdr lists the pane's agent working: the normal case, not a recovery.
nrc=$(nboard 'DISPATCH-RECOVERED'); rm -f "$TMP"/dispatch-worker-w1_p9.*; t0=$SECONDS
HERDR_STUB_AGENTS="$AG_WORK" HERDR_STUB_START=hang dw --name lane-a --todo lane-a --no-gauge --timeout 60000 -- --permission-mode bypassPermissions
el=$((SECONDS - t0))
if [ $RC -eq 0 ] && [ "$el" -lt 15 ] && printf '%s' "$OUT" | jq -e '.submit == "launch-arg" and .state == "working" and .start_note == "" and .start_attempts == 1' >/dev/null && [ "$(cnt '^agent start')" = 1 ] && ! grep -qE '^(pane close|agent rename)' "$HERDR_STUB_LOG"; then ok "E1 start never ready, herdr lists the pane's agent working: exit 0, submit=launch-arg, well under --timeout 60000"; else bad "E1 early leave" "rc=$RC elapsed=$el out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
if [ "$(nboard 'DISPATCH-RECOVERED')" = "$nrc" ] && ! printf '%s' "$ERR" | grep -qE 'DISPATCH-RECOVERED|timeout frame|Terminated' && ! ls "$TMP"/dispatch-worker-w1_p9.* >/dev/null 2>&1 && ! grep -q '^pane read' "$HERDR_STUB_LOG"; then ok "E1 no recovery filing, no timeout frame, nothing about the ended client on stderr"; else bad "E1 quiet" "err=$ERR"; fi
client_gone && ok "E1 the start client is ended: no process left behind" || bad "E1 client left" "pid=$(cat "$HERDR_STUB_LOG.startpid" 2>&1)"
# E2: herdr left the agent unnamed: it is renamed before anything looks it up by name.
HERDR_STUB_AGENTS="$AG_WORK_UNNAMED" HERDR_STUB_START=hang dw --name lane-a --todo lane-a --no-gauge --timeout 60000 -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && awk '/^agent rename w1:p9 lane-a$/ { r = 1 } s && /^agent (wait|get|read) lane-a/ { exit } /^agent start/ { s = 1 } END { exit !r }' "$HERDR_STUB_LOG"; then ok "E2 agent listed working but unnamed: renamed before the first lookup by name"; else bad "E2 rename" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
# E3: only working, and only in this pane, ends the wait. The slow start (2 s) registers its agent when it runs to the end.
for ag in "$AG_IDLE" "$AG_WORK_ELSEWHERE"; do
  HERDR_STUB_AGENTS="$ag" HERDR_STUB_START=slow dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
  if [ $RC -eq 0 ] && [ "$(cnt_sl)" -ge 1 ] && grep -q '^lane-a w1:p9$' "$HERDR_STUB_LOG.agents"; then ok "E3 the start is waited out: $(printf '%s' "$ag" | jq -r '.result.agents[0] | "\(.name) \(.agent_status) in \(.pane_id)"')"; else bad "E3 left early" "rc=$RC ag=$ag err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
done
# E4: an interrupt while the start blocks: client ended, split closed, claim given back.
pre pending someone-else; : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents" "$HERDR_STUB_LOG.startpid"
HERDR_STUB_START=hang sh "$DW" --name lane-a --todo lane-a --no-gauge --timeout 60000 -- --permission-mode bypassPermissions >/dev/null 2>"$TMP/int.err" &
dwpid=$!
for _ in $(seq 100); do [ -s "$HERDR_STUB_LOG.startpid" ] && break; sleep 0.1; done
t0=$SECONDS; kill -TERM "$dwpid" 2>/dev/null; wait "$dwpid"; RC=$?; el=$((SECONDS - t0))
if [ "$RC" -eq 130 ] && [ "$el" -lt 15 ] && [ "$(cnt '^pane close w1:p9')" = 1 ] && [ "$(bstate)" = '{"status":"pending","owner":"someone-else"}' ] && client_gone; then ok "E4 TERM while the start blocks: exit 130 at once, pane closed, claim restored, start client ended"; else bad "E4 interrupt" "rc=$RC elapsed=$el board=$(bstate) err=$(cat "$TMP/int.err") log=$(cat "$HERDR_STUB_LOG")"; fi

echo "--- claim/restore follow-ups (#35) -------------------------------------"
# rollback_failed STATUS OWNER [TODO]: a dispatch whose set-status and owner rollback both fail; RBC = the filed command.
rollback_failed() {
  t=${3:-lane-a}; rm -f "$HERDR_STUB_LOG.ssfail"
  sh "$PLUGIN/scripts/board" set-status "$t" "$1" >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner "$t" "$2" >/dev/null 2>&1
  PATH="$WBIN:$PATH" BOARD_STUB_FAIL=set-status,rollback dw --name lane-a --todo "$t" --no-gauge -- --permission-mode bypassPermissions
  RBC=$(sh "$PLUGIN/scripts/board" get "$t" | grep 'CLAIM-ROLLBACK-FAILED' | tail -1 | sed 's/.* run: //'); rm -f "$HERDR_STUB_LOG.ssfail"
}
# L1: the board cannot be read at release: the message says so and does not blame another lane.
pre pending someone-else; kn=$(nboard 'CLAIM-KEPT')
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get-late HERDR_STUB_AGENT_FAIL=1 HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q 'herdr unreadable at release.*board get lane-a failed too' && ! printf '%s' "$ERR" | grep -q 'no longer shows' && [ "$(nboard 'CLAIM-KEPT')" = "$kn" ] && [ "$(bstate)" = '{"status":"in_progress","owner":"lane-a"}' ]; then ok "L1 board get fails at release: stderr names the failed read, nothing filed or written"; else bad "L1 failed read" "rc=$RC board=$(bstate) err=$ERR"; fi
# L1 (review M1): the same when herdr says no agent holds the name, so the claim would be given back.
pre blocked someone-else
PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get-late HERDR_STUB_START=bad dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 1 ] && [ "$(printf '%s\n' "$ERR" | grep -c "board get lane-a failed at release.*status 'blocked', owner 'someone-else'")" = 1 ] && [ "$(bstate)" = '{"status":"in_progress","owner":"lane-a"}' ]; then ok "L1 board get fails when the claim would be restored: one line names the todo and its status and owner before the dispatch"; else bad "L1 unread restore" "rc=$RC board=$(bstate) err=$ERR"; fi
# L2: the guarded command tells an unreadable todo from a changed one.
rollback_failed pending someone-else
outu=$(PATH="$WBIN:$PATH" BOARD_STUB_FAIL=get sh -c "$RBC" 2>/dev/null); rcu=$?
if [ "$rcu" -eq 0 ] && printf '%s' "$outu" | grep -q '^left alone: todo lane-a could not be read' && [ "$(bstate)" = '{"status":"pending","owner":"lane-a"}' ]; then ok "L2 restore command, todo unreadable: says it could not be read, writes nothing"; else bad "L2 unreadable" "rc=$rcu out=$outu board=$(bstate) rbc=$RBC"; fi
# L3: the restore command from every snapshot status that gets one.
for st in blocked verified complete; do
  rollback_failed "$st" someone-else
  s0=$(bstate); outs=$(sh -c "$RBC" 2>&1); rcs=$?; s1=$(bstate)
  if [ "$s0" = "{\"status\":\"$st\",\"owner\":\"lane-a\"}" ] && [ "$rcs" -eq 0 ] && [ "$s1" = "{\"status\":\"$st\",\"owner\":\"someone-else\"}" ] && printf '%s' "$outs" | grep -q '^restored: '; then ok "L3 restore command from a $st snapshot: owner back, status kept"; else bad "L3 $st" "s0=$s0 rc=$rcs s1=$s1 out=$outs rbc=$RBC"; fi
done
# L4: an in_progress snapshot gets a WARNING with manual steps on stderr, and no command.
rollback_failed in_progress someone-else
if printf '%s' "$ERR" | grep -q "^dispatch-worker: WARNING: board set-status lane-a failed and so did the owner rollback: .*(was 'someone-else').*No restore command is safe here.*herdr agent get lane-a"; then ok "L4 in_progress snapshot: the stderr WARNING says why no command is safe and gives the manual steps"; else bad "L4 warning" "err=$ERR"; fi
# L5: a todo file made by hand can have any name; the filed command must quote it.
odd="lane q'x"; cp "$HERDR_ORG_ROOT/todos/lane-a.md" "$HERDR_ORG_ROOT/todos/$odd.md"
rollback_failed pending someone-else "$odd"
outo=$(sh -c "$RBC" 2>&1); own=$(sh "$PLUGIN/scripts/board" get "$odd" --json | jq -r .owner)
if [ "$own" = someone-else ] && printf '%s' "$outo" | grep -q '^restored: '; then ok "L5 a todo name with a space and a quote: the filed command still restores the owner"; else bad "L5 todo quoting" "owner=$own out=$outo rbc=$RBC"; fi
rm -f "$HERDR_ORG_ROOT/todos/$odd.md"
# L6: the stub itself under simultaneous calls: every split gets its own id, no registry line is lost.
: >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents"
pids=""; for _ in $(seq 20); do "$STUBBIN/herdr" pane split >>"$TMP/ids" & pids="$pids $!"; done; wait $pids
for i in $(seq 10); do "$STUBBIN/herdr" agent start "old$i" --pane "o:p$i" >/dev/null; done
pids=""; for i in $(seq 10); do "$STUBBIN/herdr" agent start "new$i" --pane "n:p$i" >/dev/null & pids="$pids $!"; "$STUBBIN/herdr" pane close "o:p$i" & pids="$pids $!"; done; wait $pids
nid=$(jq -r .result.pane.pane_id "$TMP/ids" | sort -u | wc -l | tr -d ' '); nnew=$(grep -c '^new' "$HERDR_STUB_LOG.agents"); nold=$(grep -c '^old' "$HERDR_STUB_LOG.agents")
if [ "$nid" = 20 ] && [ "$nnew" = 10 ] && [ "$nold" = 0 ]; then ok "L6 stub under simultaneous calls: 20 splits, 20 ids; 10 starts and 10 closes, registry exact"; else bad "L6 stub races" "ids=$nid new=$nnew old=$nold"; fi

echo "--- board root, no silent default (item 11) --------------------------"
mkdir -p "$TMP/nowhere"
OUT=$(cd "$TMP/nowhere" && env -u HERDR_ORG_ROOT sh "$PLUGIN/scripts/board" get lane-a 2>"$TMP/err"); RC=$?
if [ $RC -ne 0 ] && [ "$(wc -l <"$TMP/err" | tr -d ' ')" = 1 ] && grep -q 'export HERDR_ORG_ROOT=' "$TMP/err" && [ ! -e "$HOME/.herdr-org/default" ]; then ok "no HERDR_ORG_ROOT, no ./.herdr-org: one-line error naming the fix, non-zero, nothing created"; else bad "board no root" "rc=$RC out=$OUT err=$(cat "$TMP/err")"; fi
OUT=$(cd "$TMP/nowhere" && env -u HERDR_ORG_ROOT sh "$PLUGIN/scripts/board" path 2>/dev/null); RC=$?
[ $RC -ne 0 ] && [ -z "$OUT" ] && ok "board path with no root: fails, prints no guessed path" || bad "board path" "rc=$RC out=$OUT"
sh "$PLUGIN/scripts/board" init "$TMP/here/.herdr-org" >/dev/null 2>&1
OUT=$(cd "$TMP/here" && env -u HERDR_ORG_ROOT sh "$PLUGIN/scripts/board" list 2>&1); RC=$?
[ $RC -eq 0 ] && ok "explicit ./.herdr-org still resolves without HERDR_ORG_ROOT" || bad "board pwd root" "rc=$RC out=$OUT"

echo "--- hard brief below the top tier (item 9) ----------------------------"
JEV_STUB_ANSWERS="$(stub "$ANS_HARD")" dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
if [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--keep-tier' && [ "$(printf '%s\n' "$ERR" | grep -c 'dispatch-worker:')" = 1 ] && ! grep -q 'pane split' "$HERDR_STUB_LOG"; then ok "hard brief, no choice: one-line refusal before any pane"; else bad "hard no choice" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
JEV_STUB_ANSWERS="$(stub "$ANS_HARD")" dw --name lane-a --todo lane-a --keep-tier "long, not hard" -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'TIER-KEPT: model=sonnet brief_tier=hard, long, not hard'; then ok "--keep-tier: dispatched, [TIER-KEPT: model=<m> brief_tier=hard, <why>] filed"; else bad "keep-tier" "rc=$RC err=$ERR"; fi
JEV_STUB_ANSWERS="$(stub "$ANS_HARD")" dw --name lane-a --todo lane-a --upgrade-reason "design work" -- --model opus --permission-mode bypassPermissions
if [ $RC -eq 0 ] && ! printf '%s' "$OUT" | jq -e '.gauge | test("upgrade=advised")' >/dev/null; then ok "--model opus --upgrade-reason: top tier, no stop"; else bad "hard opus" "rc=$RC out=$OUT err=$ERR"; fi

echo "--- --relaunch (item 10) ---------------------------------------------"
mkdir -p "$TMP/lane"
export HERDR_STUB_CWD="$TMP/lane" HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"lane-a: lane-a"}]}}'
dw --relaunch lane-a --model opus --upgrade-reason "needs design" --no-gauge
order=$(grep -nE '^(pane close w1:p5|agent start lane-a)' "$HERDR_STUB_LOG" | cut -d' ' -f1-2 | tr '\n' ';')
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.relaunched_from == "w1:p5" and .model == "opus" and .todo == "lane-a"' >/dev/null && printf '%s' "$order" | grep -qE '^[0-9]+:pane close;[0-9]+:agent start;$'; then ok "--relaunch: old pane closed, then the same name started"; else bad "relaunch" "rc=$RC out=$OUT err=$ERR order=$order"; fi
grep 'agent start lane-a' "$HERDR_STUB_LOG" | grep -q -- '--model opus' && grep 'agent start lane-a' "$HERDR_STUB_LOG" | grep -q -- '--permission-mode bypassPermissions' && grep 'agent start lane-a' "$HERDR_STUB_LOG" | grep -q 'you own todo lane-a' && grep -q "pane split .*--cwd $(cd -P "$TMP/lane" && pwd) " "$HERDR_STUB_LOG" && ok "--relaunch: same lane tree, same todo pointer, new model" || bad "relaunch args" "$(cat "$HERDR_STUB_LOG")"
sh "$PLUGIN/scripts/board" get lane-a | grep -q 'MODEL: opus, needs design' && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'RELAUNCH: w1:p5 -> w1:p9, needs design' && ok "--relaunch: [MODEL] and [RELAUNCH] filed" || bad "relaunch filing" "$(sh "$PLUGIN/scripts/board" get lane-a | tail -4)"
dw --relaunch lane-a --model sonnet --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--keep-tier' && ! grep -q 'pane close' "$HERDR_STUB_LOG" && ok "--relaunch downgrade without --keep-tier: refused, nothing closed" || bad "relaunch no reason" "rc=$RC err=$ERR"
dw --relaunch lane-a --model sonnet --keep-tier "opus not needed" --no-gauge
[ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-a | grep -q 'TIER-KEPT: model=sonnet brief_tier=ungauged, opus not needed' && ok "--relaunch downgrade with --keep-tier: [TIER-KEPT: model=sonnet brief_tier=ungauged, <why>] filed" || bad "relaunch keep" "rc=$RC err=$ERR"
HERDR_STUB_CWD=/nonexistent dw --relaunch lane-a --model opus --upgrade-reason x --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'lane tree' && ! grep -q 'pane close' "$HERDR_STUB_LOG" && ok "--relaunch with the lane tree missing: refused" || bad "relaunch no tree" "rc=$RC err=$ERR"
# Target guard (review I2): never close a pane that is not this lane's.
HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"other-x: other-todo"}]}}' dw --relaunch lane-a --todo lane-a --model opus --upgrade-reason x --no-gauge
[ $RC -eq 2 ] && ! grep -q 'pane close' "$HERDR_STUB_LOG" && ok "--relaunch R1: pane labelled for another lane is refused, nothing closed" || bad "relaunch R1" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
HERDR_PANE_ID=w1:p5 dw --relaunch lane-a --model opus --upgrade-reason x --no-gauge
[ $RC -eq 2 ] && ! grep -q 'pane close' "$HERDR_STUB_LOG" && ok "--relaunch R2: the caller's own pane is refused, nothing closed" || bad "relaunch R2" "rc=$RC err=$ERR"
# Reap before split (review I3): a failed split leaves a board record and the exact re-dispatch.
HERDR_STUB_SPLIT_FAIL=1 dw --relaunch lane-a --model opus --upgrade-reason "split probe" --no-gauge
trail=$(sh "$PLUGIN/scripts/board" get lane-a)
if [ $RC -ne 0 ] && printf '%s' "$trail" | grep -q 'RELAUNCH: w1:p5 reaped, split probe' && printf '%s' "$trail" | grep -q 'RELAUNCH-FAILED' && printf '%s' "$ERR" | grep -q 'dispatch-worker --name lane-a --todo lane-a'; then ok "--relaunch R3: failed split after the reap files the reap and the failure, names the re-dispatch"; else bad "relaunch R3" "rc=$RC err=$ERR trail=$(printf '%s' "$trail" | tail -4)"; fi
# Review I2-r2: a start failure after the reap closes the new split FIRST, and
# the RELAUNCH-FAILED record carries the real close outcome; a stray pane is
# named with "close it by hand" before the re-dispatch.
HERDR_STUB_START=bad dw --relaunch lane-a --model opus --upgrade-reason "close ok probe" --no-gauge
rf=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'RELAUNCH-FAILED' | tail -1)
[ $RC -eq 1 ] && printf '%s' "$rf" | grep -q 'agent start failed on pane w1:p9; pane closed' && printf '%s' "$rf" | grep -q 're-dispatch: dispatch-worker --name lane-a' && ok "--relaunch + start failure: the split is closed before RELAUNCH-FAILED, which says so (review I2-r2)" || bad "relaunch bad closed" "rc=$RC err=$ERR rf=$rf"
# H5 (#29): a relaunch of a live lane (owned by the lane, in_progress) is a no-op claim, so a failed relaunch never restores the board to something older.
sh "$PLUGIN/scripts/board" set-status lane-a in_progress >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a lane-a >/dev/null 2>&1
HERDR_STUB_START=bad dw --relaunch lane-a --model opus --upgrade-reason "claim probe" --no-gauge
if [ $RC -eq 1 ] && [ "$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}')" = '{"status":"in_progress","owner":"lane-a"}' ]; then ok "H5 --relaunch of a live lane: no-op claim, a failed relaunch leaves in_progress and the owner as they were"; else bad "H5 relaunch claim" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-a --json | jq -c '{status,owner}') err=$ERR"; fi
# J3 (#31 item 3): the name-release wait gives up (herdr keeps answering the old pane):
# one warning names the pane herdr still binds, and it is filed on the todo.
sh "$PLUGIN/scripts/board" set-status lane-a in_progress >/dev/null 2>&1; sh "$PLUGIN/scripts/board" set-owner lane-a lane-a >/dev/null 2>&1
wn=$(nboard 'NAME-RELEASE-TIMEOUT')
HERDR_STUB_AGENT_LIVE=1 dw --relaunch lane-a --model opus --upgrade-reason "name wait probe" --no-gauge
if [ $RC -eq 0 ] && [ "$(printf '%s\n' "$ERR" | grep -c 'still binds lane-a to pane w1:p5')" = 1 ] && [ "$(nboard 'NAME-RELEASE-TIMEOUT')" = "$((wn + 1))" ]; then ok "J3 --relaunch: the reap wait gives up, one warning names the pane herdr still binds, filed on the todo"; else bad "J3 relaunch wait" "rc=$RC wn=$wn now=$(nboard 'NAME-RELEASE-TIMEOUT') err=$ERR"; fi
wn=$(nboard 'NAME-RELEASE-TIMEOUT')
HERDR_STUB_AGENT_LIVE=1 HERDR_STUB_PANE_FRAME="xve@mac mkt % " HERDR_STUB_START=timeout-once dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ "$(cnt '^agent start')" = 2 ] && [ "$(printf '%s\n' "$ERR" | grep -c 'still binds lane-a to pane w1:p5')" = 1 ] && [ "$(nboard 'NAME-RELEASE-TIMEOUT')" = "$((wn + 1))" ]; then ok "J3 start retry: the wait before the second attempt gives up with the same warning and filing"; else bad "J3 retry wait" "rc=$RC wn=$wn now=$(nboard 'NAME-RELEASE-TIMEOUT') err=$ERR"; fi
HERDR_STUB_CLOSE_FAIL=w1:p9 HERDR_STUB_START=bad dw --relaunch lane-a --model opus --upgrade-reason "close fail probe" --no-gauge
rf=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'RELAUNCH-FAILED' | tail -1)
if [ $RC -eq 1 ] && [ "$(grep -c '^pane close w1:p5' "$HERDR_STUB_LOG")" = 1 ] && [ "$(grep -c '^pane close w1:p9' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$rf" | grep -q 'pane w1:p9 NOT closed' && printf '%s' "$rf" | grep -q 'close pane w1:p9 by hand' && printf '%s' "$ERR" | grep -q 'close pane w1:p9 by hand' && ! printf '%s' "$ERR" | grep -q 'no live agent'; then ok "--relaunch + start failure + failed close: RELAUNCH-FAILED names the stray pane, close it by hand, then re-dispatch (review I2-r2)"; else bad "relaunch bad close fail" "rc=$RC err=$ERR rf=$rf log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_CLOSE_FAIL=w1:p9 HERDR_STUB_START=timeout-once dw --relaunch lane-a --model opus --upgrade-reason "timeout close fail probe" --no-gauge
rf=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'RELAUNCH-FAILED' | tail -1)
if [ $RC -eq 1 ] && [ "$(grep -c '^agent start' "$HERDR_STUB_LOG")" = 1 ] && printf '%s' "$ERR" | grep -q 'NOT retrying' && printf '%s' "$rf" | grep -q 'timed out on pane w1:p9' && printf '%s' "$rf" | grep -q 'close pane w1:p9 by hand' && printf '%s' "$rf" | grep -q 're-dispatch: dispatch-worker --name lane-a'; then ok "--relaunch + start timeout + failed close: no retry, RELAUNCH-FAILED filed with the stray pane and the re-dispatch (review I2-r2)"; else bad "relaunch timeout close fail" "rc=$RC err=$ERR rf=$rf"; fi
# Review F4 (bounce 1): --relaunch + a live agent in the new split. The pane is
# left alone, so RELAUNCH-FAILED must not tell the orchestrator to close it.
rfn=$(sh "$PLUGIN/scripts/board" get lane-a | grep -c 'RELAUNCH-FAILED')
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_PANE_FRAME="$(printf '╭───╮\n│ ✻ Welcome to Claude Code │\n> \n  ? for shortcuts')" HERDR_STUB_START=timeout dw --relaunch lane-a --model opus --upgrade-reason "live agent probe" --no-gauge
rl=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'RELAUNCH: ' | tail -1)
if [ $RC -eq 3 ] && ! grep -q '^pane close w1:p9' "$HERDR_STUB_LOG" && [ "$(sh "$PLUGIN/scripts/board" get lane-a | grep -c 'RELAUNCH-FAILED')" = "$rfn" ] && printf '%s' "$rl" | grep -qF '[RELAUNCH: w1:p5 -> w1:p9, live agent probe]'; then ok "--relaunch + live agent in the new split: kept, [RELAUNCH] bookkeeping filed, exit 3, no RELAUNCH-FAILED, no close (#21)"; else bad "relaunch live agent" "rc=$RC err=$ERR rl=$rl log=$(cat "$HERDR_STUB_LOG")"; fi
# herdr cannot be asked (#21): the new split is left open and named, never closed.
HERDR_STUB_AGENTS_FAIL=1 HERDR_STUB_PANE_FRAME="xve@mac mkt % " HERDR_STUB_START=timeout dw --relaunch lane-a --model opus --upgrade-reason "unknown probe" --no-gauge
rf=$(sh "$PLUGIN/scripts/board" get lane-a | grep 'RELAUNCH-FAILED' | tail -1)
if [ $RC -eq 1 ] && ! grep -q '^pane close w1:p9' "$HERDR_STUB_LOG" && printf '%s' "$rf" | grep -qF 'a worker may be running in pane w1:p9 (herdr could not be asked), NOT closed' && ! printf '%s' "$rf" | grep -q 'close pane w1:p9'; then ok "--relaunch + herdr cannot be asked: pane kept, RELAUNCH-FAILED says a worker may run there, no close order (#21)"; else bad "relaunch unknown" "rc=$RC err=$ERR rf=$rf"; fi
sh "$PLUGIN/scripts/board" set-status lane-a verified >/dev/null 2>&1
dw --relaunch lane-a --model opus --upgrade-reason x --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'is verified' && ! grep -q 'pane close' "$HERDR_STUB_LOG" && ok "--relaunch on a verified todo: refused, nothing closed" || bad "relaunch verified" "rc=$RC err=$ERR"
unset HERDR_STUB_CWD HERDR_STUB_PANES

echo "--- --replacer [--bounce N] (marketplace#11) ---------------------------"
bd() { sh "$PLUGIN/scripts/board" "$@" >/dev/null 2>&1; }
RLANE="$(cd -P "$TMP" && pwd)/rlane"; git init -q -b main "$RLANE"
git -C "$RLANE" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "wip: predecessor's work"
RTIP=$(git -C "$RLANE" rev-parse --short HEAD)
BCMD="env HERDR_ORG_ROOT=$HERDR_ORG_ROOT $PLUGIN/scripts/board"
bd create lane-r --title "lane r" --body-file "$TMP/brief.md"
printf '**[BOUNCE 1/3]**\nDIGEST\n- tip: aaa1111\n\nRULING: fix F1.\n' | bd comment lane-r --stdin
printf '**[BOUNCE 2/3]**\nDIGEST\n- tip: bbb2222\n\nRULING: fix F2 "as listed".\n' | bd comment lane-r --stdin
bd comment lane-r "**[BOUNCE 2/3 FIXES]** F2 fixed, 9 passed"
bd create lane-q --title "lane q" --body-file "$TMP/brief.md"
startline() { grep '^agent start' "$HERDR_STUB_LOG"; }
# C7: the same flip-back guard on the --replacer path (i1304: "the closed replacer had re-set it").
HERDR_STUB_START=orchactsr dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-r --json | jq -e '.status == "verified" and .owner == ""' >/dev/null; then ok "C7 --replacer: the orchestrator verified the lane during the start: left verified, owner cleared"; else bad "C7 replacer no flip-back" "rc=$RC board=$(sh "$PLUGIN/scripts/board" get lane-r --json | jq -c '{status,owner}') err=$ERR"; fi
bd set-status lane-r pending; bd set-owner lane-r ""
dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
if [ $RC -eq 0 ] && printf '%s' "$S" | grep -q 'herdr-replacer' && printf '%s' "$S" | grep -qF "REPLACER for todo lane-r, bounce 2/3" && printf '%s' "$S" | grep -qF "$BCMD get lane-r" && printf '%s' "$S" | grep -qF "tip $RTIP" && printf '%s' "$S" | grep -q 'ONLY its FIXES' && ! printf '%s' "$S" | grep -q 'you own todo'; then ok "--replacer: pointer names herdr-replacer, the exact board command, the tip SHA and the round"; else bad "replacer pointer" "rc=$RC err=$ERR start=$S"; fi
printf '%s' "$OUT" | jq -e --arg t "$RTIP" '.replacer == true and .tip == $t and .bounce == 2' >/dev/null && ok "--replacer: JSON reports replacer, tip, bounce (auto-detected 2 from [BOUNCE 2/3], the FIXES milestone ignored)" || bad "replacer json" "out=$OUT"
# O6a: the replacer pointer used to carry the board command 3x (~1070 bytes,
# lore 565); one copy keeps the typed line inside the tty's 1024-byte limit.
[ "$(printf '%s' "$S" | grep -oF "$BCMD" | wc -l | tr -d ' ')" = 1 ] && printf '%s' "$OUT" | jq -e '.launch_bytes <= 900 and .pointer_filed == false' >/dev/null && ok "--replacer pointer: board command once, launch line within the 900-byte budget ($(printf '%s' "$OUT" | jq -r .launch_bytes) bytes)" || bad "replacer budget" "out=$OUT start=$S"
printf '%s' "$S" | grep -qF "$BCMD get lane-r (minus get: your board command in every shell; lane-clean for board: your cleanup; " && [ -x "$(dirname "${BCMD##* }")/lane-clean" ] && ok "the pointer says how to call lane-clean in a shell without HERDR_ORG_ROOT, and it is there" || bad "pointer lane-clean" "start=$S"
DISPATCH_LAUNCH_MAX=700 dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions
S=$(startline)
trail=$(sh "$PLUGIN/scripts/board" get lane-r)
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.pointer_filed == true and .bounce == 2' >/dev/null && printf '%s' "$S" | grep -q 'herdr-replacer' && printf '%s' "$S" | grep -qF 'bounce 2/3' && printf '%s' "$trail" | grep -F '**[POINTER]** you are the REPLACER for todo lane-r, bounce 2/3' | grep -q 'ONLY its FIXES' && [ "$(sh "$PLUGIN/scripts/tier-gauge" --todo lane-r --round-only 2>/dev/null)" = 2 ]; then ok "--replacer over budget: short pointer keeps herdr-replacer + round, [POINTER] filed, tier-gauge round still 2"; else bad "replacer over budget" "rc=$RC out=$OUT err=$ERR start=$S"; fi
dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --bounce 3 --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$S" | grep -qF 'bounce 3/3' && printf '%s' "$OUT" | jq -e '.bounce == 3' >/dev/null && ok "--bounce N overrides the detected round" || bad "replacer --bounce" "rc=$RC out=$OUT start=$S"
dw --name lane-q --todo lane-q --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
if [ $RC -eq 0 ] && printf '%s' "$S" | grep -q 'REPLACER for todo lane-q:' && ! printf '%s' "$S" | grep -qi 'bounce' && printf '%s' "$OUT" | jq -e '.replacer == true and .bounce == null' >/dev/null; then ok "--replacer, no [BOUNCE r/3] on the todo: the bounce clause is omitted, bounce=null"; else bad "replacer no bounce" "rc=$RC out=$OUT start=$S"; fi
dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --prompt "do it" --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--prompt' && [ ! -s "$HERDR_STUB_LOG" ] && ok "--replacer with --prompt: refused (exit 2) before any herdr call" || bad "replacer+prompt" "rc=$RC err=$ERR"
dw --name lane-r --cwd "$RLANE" --replacer --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--todo' && [ ! -s "$HERDR_STUB_LOG" ] && ok "--replacer without --todo: refused (exit 2) before any herdr call" || bad "replacer no todo" "rc=$RC err=$ERR"
dw --name lane-r --todo lane-r --replacer --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--cwd' && [ ! -s "$HERDR_STUB_LOG" ] && ok "--replacer without --cwd: refused (exit 2)" || bad "replacer no cwd" "rc=$RC err=$ERR"
dw --name lane-r --todo lane-r --cwd "$TMP/nowhere" --replacer --no-gauge
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'git' && [ ! -s "$HERDR_STUB_LOG" ] && ok "--replacer on a --cwd that is no git tree: refused (exit 2), no tip to name" || bad "replacer no git" "rc=$RC err=$ERR"
JEV_STUB_ANSWERS="$(stub "$ANS_HARD")" dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --keep-tier "precise fix list" -- --permission-mode bypassPermissions
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.replacer == true and (.gauge | test("source=bounce"))' >/dev/null && sh "$PLUGIN/scripts/board" get lane-r | grep -q 'TIER-KEPT: model=sonnet brief_tier=hard, precise fix list'; then ok "--replacer + gauge + --keep-tier: gauged on the bounce, [TIER-KEPT] filed"; else bad "replacer keep-tier" "rc=$RC out=$OUT err=$ERR"; fi
# marketplace#15: a bounce DIGEST (tier ordinary) on a high-risk surface stops
# the dispatch below the top tier, exactly like a hard brief.
riskb() { printf '{"tier-gauge":{"tier":{"choice":"ordinary","confidence":0.3},"risky":{"noul":%s},"names_lane_tree":{"noul":0.9},"orders_milestones":{"noul":0.9},"inlines_board_snippets":{"noul":0.9}}}' "$1"; }
JEV_STUB_ANSWERS="$(stub "$(riskb 0.93)")" dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer -- --permission-mode bypassPermissions
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -qF 'tier-gauge advises an upgrade below the top tier' && printf '%s' "$ERR" | grep -qF 'risky=0.93 requested=default verdict=warn source=bounce upgrade=advised' && ! grep -q 'pane split' "$HERDR_STUB_LOG" && ok "#15 replacer on a bounce, risky 0.93, sonnet: stopped (exit 2) before any pane" || bad "#15 bounce stop" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
JEV_STUB_ANSWERS="$(stub "$(riskb 0.93)")" dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --keep-tier "fix list is exact" -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && sh "$PLUGIN/scripts/board" get lane-r | grep -qF '[TIER-KEPT: model=sonnet brief_tier=ordinary, fix list is exact]' && ok "#15 same with --keep-tier: dispatched, [TIER-KEPT: model=sonnet brief_tier=ordinary, fix list is exact] filed" || bad "#15 bounce keep" "rc=$RC err=$ERR"
JEV_STUB_ANSWERS="$(stub "$(riskb 0.93)")" dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --model opus --upgrade-reason "key storage surface" -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$OUT" | jq -e '.gauge | test("upgrade=advised")' >/dev/null && ok "#15 same on opus with --upgrade-reason: no stop" || bad "#15 bounce opus" "rc=$RC out=$OUT err=$ERR"
JEV_STUB_ANSWERS="$(stub "$(riskb 0.54)")" dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! printf '%s' "$OUT" | jq -e '.gauge | test("upgrade=advised")' >/dev/null && ok "#15 bounce, risky 0.54 (below 0.7): dispatched unchanged" || bad "#15 bounce low" "rc=$RC err=$ERR"
JEV_STUB_ANSWERS="$(stub "$(riskb 0.93)")" dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.gauge | test("source=body") and (test("upgrade=advised") | not)' >/dev/null && ok "#15 fresh brief (no bounce), risky 0.93: dispatched unchanged" || bad "#15 fresh risky" "rc=$RC out=$OUT err=$ERR"
HERDR_STUB_TRUST=1 dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --no-gauge --accept-trust --model opus --upgrade-reason "approach was wrong twice" -- --permission-mode bypassPermissions
S=$(startline)
if [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.replacer == true and .model == "opus" and .trust == "accepted"' >/dev/null && printf '%s' "$S" | grep -q -- '--model opus' && printf '%s' "$S" | grep -q 'herdr-replacer' && sh "$PLUGIN/scripts/board" get lane-r | grep -q 'MODEL: opus, approach was wrong twice'; then ok "--replacer + --model + --upgrade-reason + --accept-trust: all still apply"; else bad "replacer flags" "rc=$RC out=$OUT err=$ERR"; fi
dw --name lane-a --todo lane-q --no-gauge -- --permission-mode bypassPermissions
printf '%s' "$OUT" | jq -e '.replacer == false and .tip == "" and .bounce == null' >/dev/null && ok "fresh dispatch: replacer=false, tip empty, bounce=null" || bad "fresh json" "out=$OUT"

echo "--- one bounce parser, shared with tier-gauge (review I4 m4 m6) ---------"
TGS="$PLUGIN/scripts/tier-gauge"
RNAME=$(sed -n 's/^name: *//p' "$SKILLS/herdr-replacer/SKILL.md" | head -1)
# D1: a body that quotes a trail (its own ## Comments and a bounce) and no
# real bounce comment: once with one ordinary comment, once with none.
printf 'Brief.\n\n## Comments\n\n### 2026-01-01T00:00:00Z\n\n**[BOUNCE 9/3]**\nDIGEST\n- quoted from another lane\n' >"$TMP/quote.md"
bd create lane-d1 --title "d1" --body-file "$TMP/quote.md"
bd comment lane-d1 "**[ORIENT DONE]** started"
bd create lane-d1z --title "d1z" --body-file "$TMP/quote.md"
for l in lane-d1 lane-d1z; do
  dw --name "$l" --todo "$l" --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
  S=$(startline)
  [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == null' >/dev/null && ! printf '%s' "$S" | grep -qi 'bounce' && ok "D1 $l: a bounce quoted in the body is no bounce (pointer has no round)" || bad "D1 $l" "rc=$RC out=$OUT start=$S"
done
# D2: a real [BOUNCE 1/3], then a prose comment naming another lane's 3/3.
bd create lane-d2 --title "d2" --body-file "$TMP/brief.md"
printf '**[BOUNCE 1/3]**\nDIGEST\n- fix F1\n' | bd comment lane-d2 --stdin
bd comment lane-d2 "note: unlike the [BOUNCE 3/3] on lane-x, this one is small"
dw --name lane-d2 --todo lane-d2 --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == 1' >/dev/null && printf '%s' "$S" | grep -qF 'bounce 1/3' && ! printf '%s' "$S" | grep -qF '3/3' && ok "D2: a prose mention of [BOUNCE 3/3] is not a bounce; the round is 1" || bad "D2" "rc=$RC out=$OUT start=$S"
# Round 4: the ESCALATION comment, never 4/3.
bd create lane-e4 --title "e4" --body-file "$TMP/brief.md"
printf '**[BOUNCE 2/3]**\nDIGEST\n- fix F2\n' | bd comment lane-e4 --stdin
printf '**[BOUNCE 4 / ESCALATION]**\nDIGEST\n- tier-up\n' | bd comment lane-e4 --stdin
# The long temp paths put this pointer near the 900-byte budget, which is not the subject here.
DISPATCH_LAUNCH_MAX=1000 dw --name lane-e4 --todo lane-e4 --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == 4' >/dev/null && printf '%s' "$S" | grep -qF '[BOUNCE 4 / ESCALATION]' && ! printf '%s' "$S" | grep -qF '4/3' && ok "round 4: the pointer names the [BOUNCE 4 / ESCALATION] comment, never 4/3" || bad "escalation" "rc=$RC out=$OUT start=$S"
# Parity: dispatch-worker's round is tier-gauge's round, same todo.
for l in lane-r lane-d1 lane-d1z lane-d2 lane-e4; do
  tg=$(sh "$TGS" --todo "$l" --round-only 2>/dev/null); tgrc=$?
  dw --name "$l" --todo "$l" --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
  b=$(printf '%s' "$OUT" | jq -r '.bounce // ""')
  [ $tgrc -eq 0 ] && [ "$tg" = "$b" ] && ok "parity $l: tier-gauge --round-only '${tg}' == dispatch-worker bounce '${b}'" || bad "parity $l" "tier-gauge rc=$tgrc '$tg' vs dispatch '$b'"
done
# m4: --bounce takes 1-3 only.
for n in 0 4 007 02; do
  dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --bounce "$n" --no-gauge -- --permission-mode bypassPermissions
  [ $RC -eq 2 ] && [ ! -s "$HERDR_STUB_LOG" ] && ok "--bounce $n: refused (exit 2), rounds are 1-3" || bad "bounce $n" "rc=$RC err=$ERR"
done
# m6: the exact skill phrase, the name read from the replacer skill itself.
dw --name lane-r --todo lane-r --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ -n "$RNAME" ] && printf '%s' "$S" | grep -qF "replacer skill ($RNAME)" && ! printf '%s' "$S" | grep -q 'herdr-worker skill' && ok "pointer says 'replacer skill ($RNAME)' (name from skills/replacer/SKILL.md) and never 'herdr-worker skill'" || bad "skill phrase" "name=$RNAME start=$S"

echo "--- round 2: last bounce wins, a bad round warns (m-f m-g m-h) ---------"
# m-h: a later [BOUNCE 1/3] after a [BOUNCE 2/3] is the round (LAST, not
# highest), from both surfaces.
bd create lane-h --title "h" --body-file "$TMP/brief.md"
printf '**[BOUNCE 2/3]**\nDIGEST\n- fix F2\n' | bd comment lane-h --stdin
printf '**[BOUNCE 1/3]**\nDIGEST\n- restarted at round 1\n' | bd comment lane-h --stdin
tg=$(sh "$TGS" --todo lane-h --round-only 2>/dev/null)
dw --name lane-h --todo lane-h --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
S=$(startline)
[ "$tg" = 1 ] && [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == 1' >/dev/null && printf '%s' "$S" | grep -qF 'bounce 1/3' && ok "m-h: [BOUNCE 2/3] then [BOUNCE 1/3]: round 1 from tier-gauge --round-only and from --replacer (last, not highest)" || bad "m-h last bounce" "tg=$tg rc=$RC out=$OUT start=$S"
# m-g: a detected round outside 1-4 warns and is omitted.
for r in 0 5; do
  bd create "lane-g$r" --title "g$r" --body-file "$TMP/brief.md"
  printf '**[BOUNCE %s/3]**\nDIGEST\n- odd round\n' "$r" | bd comment "lane-g$r" --stdin
  dw --name "lane-g$r" --todo "lane-g$r" --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
  S=$(startline)
  [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == null' >/dev/null && ! printf '%s' "$S" | grep -qi 'bounce' && printf '%s' "$ERR" | grep -q "round '$r'" && ok "m-g: a detected [BOUNCE $r/3] is outside 1-4: warned, the pointer has no round" || bad "m-g round $r" "rc=$RC out=$OUT err=$ERR start=$S"
done
# m-f: tier-gauge --round-only failing (an empty-body todo exits 2) warns.
: >"$TMP/empty.md"
bd create lane-f --title "f" --body-file "$TMP/empty.md"
printf '**[BOUNCE 2/3]**\nDIGEST\n- fix F2\n' | bd comment lane-f --stdin
sh "$TGS" --todo lane-f --round-only >/dev/null 2>&1; tgrc=$?
dw --name lane-f --todo lane-f --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions
[ $tgrc -ne 0 ] && [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e '.bounce == null' >/dev/null && printf '%s' "$ERR" | grep -q "round-only exited $tgrc" && ok "m-f: tier-gauge --round-only exiting $tgrc warns (the pointer omits the round; pass --bounce N)" || bad "m-f gauge failure" "tgrc=$tgrc rc=$RC out=$OUT err=$ERR"
# Called through a chain of symlinks, two of them relative: pane-lib.sh is next
# to the script, not next to the link (claudecode-jev-marketplace#19).
mkdir -p "$TMP/links" "$TMP/far"
ln -s "$DW" "$TMP/links/abs"; ln -s abs "$TMP/links/same"; ln -s ../links/same "$TMP/far/dispatch-worker"
DW="$TMP/far/dispatch-worker" dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && grep -q '^agent start lane-a ' "$HERDR_STUB_LOG" && ok "called through symlinks, relative ones included, the dispatch works" || bad "symlink" "rc=$RC err=$ERR"
# A link target can go through a directory symlink and then "..", which the
# kernel resolves from where that symlink points. "last": such a path is the
# script itself. "loop": it is one more link, a relative one.
mkdir -p "$TMP/deep/sub" "$TMP/deep/hop"
ln -s "$PLUGIN/tests" "$TMP/links/tests"; ln -s tests/../scripts/dispatch-worker "$TMP/links/last"
ln -s "$DW" "$TMP/deep/hop/abs"; ln -s abs "$TMP/deep/hop/dispatch-worker"
ln -s "$TMP/deep/sub" "$TMP/links/sub"; ln -s sub/../hop/dispatch-worker "$TMP/links/loop"
for l in last loop; do
  DW="$TMP/links/$l" dw --name lane-a --todo lane-a --no-gauge -- --permission-mode bypassPermissions
  [ $RC -eq 0 ] && grep -q '^agent start lane-a ' "$HERDR_STUB_LOG" && ok "called through a directory symlink and .. ($l), the dispatch works" || bad "directory symlink, $l" "rc=$RC err=$ERR"
done
# The gauge and waker-ctl next to the script count for a linked call too.
mkdir -p "$TMP/copy"; cp -R "$PLUGIN/scripts" "$TMP/copy/scripts"
printf '#!/bin/sh\necho "tier-gauge: the stub refuses"\nexit 3\n' >"$TMP/copy/scripts/tier-gauge"
printf '#!/bin/sh\n[ "$1" = present ] || echo "$*" >>"%s"\n' "$TMP/waker.log" >"$TMP/copy/scripts/waker-ctl"
ln -s "$TMP/copy/scripts/dispatch-worker" "$TMP/links/copy"
for how in scripts/dispatch-worker ../links/copy; do
  DW="$TMP/copy/$how" JEV_STUB_ANSWERS=/dev/null dw --name lane-a --todo lane-a -- --permission-mode bypassPermissions
  [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'refused by tier-gauge' && [ ! -s "$HERDR_STUB_LOG" ] && ok "a gauge that refuses stops the call of $how" || bad "gauge, $how" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
  : >"$TMP/waker.log"
  DW="$TMP/copy/$how" dw --name lane-a --todo lane-a --wake-target orch-x --no-gauge -- --permission-mode bypassPermissions
  [ $RC -eq 0 ] && grep -q '^register .*--lane lane-a --target orch-x' "$TMP/waker.log" && ok "waker-ctl registers the lane for the call of $how" || bad "waker, $how" "rc=$RC err=$ERR log=$(cat "$TMP/waker.log")"
done
# Placement needs the caller's pane. A shell that is not the orchestrator's
# pane (an MCP tool shell, a daemon) has HERDR_PANE_ID empty; the split then
# went to whatever pane herdr picked, in another workspace.
bd create lane-p --title "p" --body-file "$TMP/brief.md"
HERDR_PANE_ID= dw --name lane-p --todo lane-p --no-gauge -- --permission-mode bypassPermissions
[ $RC -ne 0 ] && printf '%s' "$ERR" | grep -q 'HERDR_PANE_ID' && ! grep -q '^pane split' "$HERDR_STUB_LOG" && ! grep -q '^agent start' "$HERDR_STUB_LOG" && ok "empty HERDR_PANE_ID: refused before any split, naming the fix" || bad "pane guard" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
HERDR_PANE_ID= dw --name lane-p --todo lane-p --direction right --no-gauge -- --permission-mode bypassPermissions
[ $RC -ne 0 ] && ! grep -q '^pane split' "$HERDR_STUB_LOG" && ok "empty HERDR_PANE_ID with --direction: refused too (no --current split)" || bad "pane guard direction" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
# Placement is about the tab of the caller's pane, with or without HERDR_WORKSPACE_ID.
unset HERDR_WORKSPACE_ID
HERDR_PANE_ID=wq9:p1 dw --name lane-p --todo lane-p --no-gauge -- --permission-mode bypassPermissions
grep -q '^pane layout --pane wq9:p1$' "$HERDR_STUB_LOG" && grep -q '^pane split --pane wq9:p1 ' "$HERDR_STUB_LOG" && ok "placement asks for the layout of the caller's pane and splits there" || bad "workspace scope" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
echo "--- a session id per start (marketplace#20 A) ---------------------------"
SESS="$HERDR_ORG_ROOT/sessions.tsv"
bd create lane-s --title "s" --body-file "$TMP/brief.md"
UU='[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}'
U1=11111111-1111-4111-8111-111111111111; U2=22222222-2222-4222-8222-222222222222
# Field $2 of the line of session $1; the ids started, in order; the ids on lane-s, in order.
tsv() { awk -F'\t' -v u="$1" -v f="$2" '$3 == u { print $f }' "$SESS"; }
started() { grep '^agent start' "$HERDR_STUB_LOG" | sed -n 's/.* --session-id \([^ ]*\).*/\1/p'; }
filed() { sh "$PLUGIN/scripts/board" get lane-s | sed -n 's/^session: \([^ ]*\) .*/\1/p'; }
ds() { dw --name lane-s --todo lane-s --cwd "$RLANE" --no-gauge "$@"; }
n0=$(wc -l <"$SESS" | tr -d ' ')
ds -- --permission-mode bypassPermissions
sid=$(printf '%s' "$OUT" | jq -r .session)
if [ $RC -eq 0 ] && printf '%s' "$sid" | grep -qE "^$UU$" && [ "$(started)" = "$sid" ] && sh "$PLUGIN/scripts/board" get lane-s | grep -qxF "session: $sid name=lane-s cwd=$RLANE"; then ok "S1 a start gets its own --session-id, in the JSON and as the session: line on the todo"; else bad "S1 session id" "rc=$RC out=$OUT err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
row=$(awk -F'\t' -v u="$sid" '$3 == u' "$SESS")
if [ "$(wc -l <"$SESS" | tr -d ' ')" = "$((n0 + 1))" ] && printf '%s\n' "$row" | grep -qE "^lane-s	lane-s	$sid	$RLANE	w1:p9	[0-9-]{10}T[0-9:]{8}Z	live	--permission-mode bypassPermissions --model sonnet --effort high$"; then ok "S1 one line in sessions.tsv: slug, name, uuid, cwd, pane, started, state live, args"; else bad "S1 tsv" "row=$row"; fi
# S2: the caller's own session flags win.
for a in "--session-id $U1" "--session-id=$U1"; do
  ds -- $a --permission-mode bypassPermissions
  if [ $RC -eq 0 ] && [ "$(started)" = "$U1" ] && printf '%s' "$OUT" | jq -e --arg u "$U1" '.session == $u' >/dev/null; then ok "S2 an agent arg $a wins"; else bad "S2 $a" "rc=$RC out=$OUT log=$(cat "$HERDR_STUB_LOG")"; fi
done
ds -- --resume "$U2" --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ -z "$(started)" ] && grep -q "^agent start .* --resume $U2 " "$HERDR_STUB_LOG" && printf '%s' "$OUT" | jq -e --arg u "$U2" '.session == $u' >/dev/null && [ "$(filed | tail -1)" = "$U2" ]; then ok "S2 an agent arg --resume wins: no id added, the resumed one is filed"; else bad "S2 resume arg" "rc=$RC out=$OUT log=$(cat "$HERDR_STUB_LOG")"; fi
n0=$(filed | wc -l)
ds -- --continue --permission-mode bypassPermissions
if [ $RC -eq 0 ] && [ -z "$(started)" ] && printf '%s' "$OUT" | jq -e '.session == ""' >/dev/null && [ "$(filed | wc -l)" = "$n0" ]; then ok "S2 --continue: no id added (claude refuses the pair), none claimed"; else bad "S2 continue" "rc=$RC out=$OUT log=$(cat "$HERDR_STUB_LOG")"; fi
# S3: no generator. Linux always has the /proc one.
mkdir -p "$TMP/noid"; printf '#!/bin/sh\nexit 1\n' >"$TMP/noid/uuidgen"; chmod +x "$TMP/noid/uuidgen"
PATH="$TMP/noid:$PATH" ds -- --permission-mode bypassPermissions
if [ -r /proc/sys/kernel/random/uuid ]; then
  [ $RC -eq 0 ] && started | grep -qE "^$UU$" && ok "S3 no uuidgen: the id comes from /proc" || bad "S3 proc" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
else
  [ $RC -eq 0 ] && [ -z "$(started)" ] && printf '%s' "$OUT" | jq -e '.session == ""' >/dev/null && printf '%s' "$ERR" | grep -q 'starts without a session id' && ok "S3 no id source: started without one, stderr says so" || bad "S3 none" "rc=$RC out=$OUT err=$ERR"
fi
# S4: every start its own id, a failed one marked, the last one on the todo the live one.
for how in timeout-once busy-once; do
  HERDR_STUB_START=$how ds -- --permission-mode bypassPermissions
  a=$(started | sed -n 1p); b=$(started | sed -n 2p)
  if [ $RC -eq 0 ] && [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] && [ "$(tsv "$a" 7) $(tsv "$b" 7)" = "failed live" ] && [ "$(filed | tail -2 | tr '\n' ' ')" = "$a $b " ] && printf '%s' "$OUT" | jq -e --arg u "$b" '.session == $u' >/dev/null; then ok "S4 $how: two starts, two ids, the first failed, the second live"; else bad "S4 $how" "rc=$RC a=$a($(tsv "$a" 7)) b=$b($(tsv "$b" 7)) err=$ERR"; fi
done
HERDR_STUB_START=timeout-once ds -- --session-id "$U1" --permission-mode bypassPermissions
[ $RC -eq 0 ] && [ "$(started | sed -n 1p)" = "$U1" ] && [ "$(started | sed -n 2p)" != "$U1" ] && ok "S4 the caller's id is used for the first start only" || bad "S4 own id retry" "rc=$RC log=$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_START=bad ds -- --permission-mode bypassPermissions
[ $RC -eq 1 ] && [ "$(tsv "$(started)" 7)" = failed ] && ok "S4 a start that failed is failed in sessions.tsv" || bad "S4 bad" "rc=$RC state=$(tsv "$(started)" 7)"
HERDR_STUB_AGENTS_FAIL=1 HERDR_STUB_START=timeout ds -- --permission-mode bypassPermissions
[ $RC -eq 1 ] && [ "$(tsv "$(started)" 7)" = unknown ] && ok "S4 herdr cannot say whether it started: unknown, not failed" || bad "S4 unknown" "rc=$RC state=$(tsv "$(started)" 7)"
# S5: a relaunch is a new session, and the reaped one is closed.
ds -- --permission-mode bypassPermissions; a=$(started)
HERDR_STUB_SESSION=$a HERDR_STUB_CWD="$RLANE" HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"lane-s: lane-s"}]}}' dw --relaunch lane-s --model sonnet --keep-tier x --no-gauge
b=$(started)
[ $RC -eq 0 ] && [ -n "$b" ] && [ "$a" != "$b" ] && [ "$(tsv "$a" 7) $(tsv "$b" 7)" = "closed live" ] && ok "S5 --relaunch: a new id, the old session is closed" || bad "S5 relaunch" "rc=$RC a=$(tsv "$a" 7) b=$(tsv "$b" 7) err=$ERR"
# S6: dispatches side by side lose no line and no state.
n0=$(wc -l <"$SESS" | tr -d ' '); : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents"; pids=""
for i in 1 2 3 4 5 6; do sh "$DW" --name "par-$i" --prompt hi --no-gauge -- --permission-mode bypassPermissions >/dev/null 2>&1 & pids="$pids $!"; done; wait $pids
[ "$(wc -l <"$SESS" | tr -d ' ')" = "$((n0 + 6))" ] && [ "$(grep -cE '^-	par-[1-6]	.*	live	' "$SESS")" = 6 ] && [ ! -e "$SESS.lock" ] && ok "S6 six dispatches at once: six lines, all live, no lock left" || bad "S6 parallel" "$(tail -6 "$SESS")"
: >"$SESS.lock"
ds -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && [ "$(tsv "$(started)" 7)" = live ] && [ ! -e "$SESS.lock" ] && ok "S6 the lock of a killed writer is removed" || bad "S6 stale lock" "rc=$RC err=$ERR"
echo "--- --park (marketplace#20 B) -------------------------------------------"
# A worker and a reviewer in one lane tree, each with its own todo (the incident
# of 2026-12-24). HERDR_STUB_LIST_LIVE=1: a pane that closed leaves the agent list.
bd create lane-w --title "w" --body-file "$TMP/brief.md"; bd create rev-w --title "rw" --body-file "$TMP/brief.md"
bd set-owner lane-w lane-w; bd set-status lane-w in_progress; bd set-owner rev-w rev-w; bd set-status rev-w in_progress
UW=aaaaaaaa-1111-4111-8111-111111111111; UR=bbbbbbbb-2222-4222-8222-222222222222; UX=cccccccc-3333-4333-8333-333333333333
bd comment lane-w "session: $UW name=lane-w cwd=$RLANE"; bd comment rev-w "session: $UR name=rev-w cwd=$RLANE"
export HERDR_STUB_CWD="$RLANE" HERDR_STUB_LIST_LIVE=1
W5='{"pane_id":"w1:p5","label":"lane-w: lane-w"}'; W6='{"pane_id":"w1:p6","label":"rev-w: rev-w"}'
export HERDR_STUB_PANES="{\"result\":{\"panes\":[$W5,$W6]}}"
# agents STATUS UUID: lane-w in w1:p5 with these, next to an idle rev-w.
agents() { printf '{"result":{"agents":[{"name":"rev-w","pane_id":"w1:p6","agent_status":"idle","agent_session":{"value":"%s"}},{"name":"lane-w","pane_id":"w1:p5","agent_status":"%s","agent_session":%s}]}}' "$UR" "$1" "$([ -z "${2:-}" ] && echo null || printf '{"value":"%s"}' "$2")"; }
wtodo() { sh "$PLUGIN/scripts/board" get lane-w; }
now_is() { wtodo; cat "$SESS"; }
# refused LABEL TEXT: the last call exited 2, said TEXT, and changed nothing since BEFORE.
refused() {
  if [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -qF -- "$2" && [ "$(now_is)" = "$BEFORE" ] && ! grep -qE '^(pane close|pane split|agent start)' "$HERDR_STUB_LOG"; then ok "$1"; else bad "$1" "rc=$RC err=$ERR out=$OUT log=$(cat "$HERDR_STUB_LOG")"; fi
}
BEFORE=$(now_is)
for st in working unknown; do
  HERDR_STUB_AGENTS=$(agents $st $UW) dw --park lane-w; refused "P1 an agent listed as $st is not parked" "herdr lists it as $st"
done
HERDR_STUB_AGENTS_FAIL=1 dw --park lane-w; refused "P2 agent list fails: not parked" "could not be read"
HERDR_STUB_AGENTS='not json' dw --park lane-w; refused "P2 agent list is no JSON: not parked" "could not be read"
HERDR_STUB_AGENTS="{\"result\":{\"agents\":[]}}" dw --park lane-w; refused "P2 the list does not have the agent in that pane: not parked" "has no lane-w in pane w1:p5"
HERDR_PANE_ID=w1:p5 HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; refused "P3 the caller's own pane is not parked" "own pane"
HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"other: other"}]}}' HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; refused "P4 a pane without this lane's label is not parked" "carries no 'lane-w: <todo>' label"
HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5"}]}}' HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w --todo lane-w; refused "P4 a pane with no label is not parked, --todo or not" "is labelled ''"
HERDR_STUB_PANES="{\"result\":{\"panes\":[$W6]}}" HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; refused "P4 a pane of another workspace is not parked" "not in this workspace"
HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w --cwd "$RLANE"; refused "P4 --cwd does not stand in for the label" "takes only"
HERDR_STUB_AGENTS=$(agents idle) dw --park lane-w; refused "P5 herdr has no session id: not proven" "herdr says 'none'"
HERDR_STUB_AGENTS=$(agents idle $UR) dw --park lane-w; refused "P5 herdr's id is not the one on the todo: not proven" "says '$UR'"
HERDR_STUB_AGENTS=$(agents idle $UR) dw --park lane-w --session "$UX"; refused "P5 --session with an id neither of them names" "neither of the two"
for st in verified complete; do
  bd set-status lane-w $st; BEFORE=$(now_is)
  HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; refused "P6 a $st todo is reaped, not parked" "is $st"
done
bd set-status lane-w in_progress
bd create lane-n --title "n" --body-file "$TMP/brief.md"; BEFORE=$(now_is)
HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"lane-w: lane-n"}]}}' HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; refused "P7 no session: line on the todo: not proven" "says 'none'"
# The good case: the worker goes, the reviewer in the same tree stays.
meta() { sh "$PLUGIN/scripts/board" get "$1" --json | jq -c '{status,owner}'; }
m0=$(meta lane-w)
HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w --why "waits on review"
if [ $RC -eq 0 ] && wtodo | grep -qxF "[PARKED-SESSION: uuid=$UW name=lane-w cwd=$RLANE] waits on review" && [ "$(tsv $UW 7)" = parked ] && [ "$(grep '^pane close' "$HERDR_STUB_LOG")" = "pane close w1:p5" ] && [ "$(meta lane-w)" = "$m0" ] && printf '%s' "$OUT" | jq -e --arg u "$UW" '.parked == true and .session == $u' >/dev/null; then ok "P8 an idle worker is parked: line on the todo, state parked, its own pane closed, status and owner kept"; else bad "P8 park" "rc=$RC out=$OUT err=$ERR state=$(tsv $UW 7) log=$(cat "$HERDR_STUB_LOG")"; fi
[ "$(grep -nE '^(agent list|pane close)' "$HERDR_STUB_LOG" | tail -1 | cut -d: -f2-)" = "agent list" ] && ok "P8 herdr is asked after the close whether the name is gone" || bad "P8 check" "$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_AGENT_PANE=w1:p6 HERDR_STUB_AGENTS=$(agents done $UW) dw --park rev-w
[ $RC -eq 0 ] && [ "$(tsv $UR 7)" = parked ] && sh "$PLUGIN/scripts/board" get rev-w | grep -q "^\[PARKED-SESSION: uuid=$UR name=rev-w " && ok "P8 the reviewer of the same tree is parked with its own session" || bad "P8 reviewer" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS=$(agents idle $UR) dw --park lane-w --session "$UW"
[ $RC -eq 0 ] && wtodo | grep '^\[PARKED-SESSION' | tail -1 | grep -q "uuid=$UW " && ok "P9 --session names one of the two: parked with that one" || bad "P9 session" "rc=$RC err=$ERR"
HERDR_STUB_CLOSE_FAIL=1 HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q 'pane close w1:p5 failed.*NOT parked' && [ "$(tsv $UW 7)" = park-failed ] && wtodo | grep -q 'PARK-FAILED: w1:p5' && ok "P10 a pane that does not close: exit 1, said, state park-failed" || bad "P10 close fail" "rc=$RC err=$ERR state=$(tsv $UW 7)"
HERDR_STUB_LIST_LIVE= HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q 'does not say that lane-w is gone' && [ "$(tsv $UW 7)" = park-failed ] && ok "P10 herdr keeps the name after the close: exit 1, said, state park-failed" || bad "P10 name stays" "rc=$RC err=$ERR state=$(tsv $UW 7)"
echo "--- --resume (marketplace#20 C) -----------------------------------------"
export HERDR_STUB_CWD="$RLANE" HERDR_STUB_LIST_LIVE=1 HERDR_STUB_PANES="{\"result\":{\"panes\":[$W5,$W6]}}"
TR="$HOME/.claude/projects/-lane"; mkdir -p "$TR"
# transcript UUID TODO [LEAD]: what the session's first prompt was.
transcript() { printf '{"type":"user","message":{"content":"%s %s. Read the brief"}}\n{"message":{"model":"claude-opus-5-6"},"effort":"high"}\n{"message":{"model":"claude-haiku-5-5"},"effort":"low"}\n{"text":"you own todo other-lane"}\n' "${3:-you own todo}" "$2" >"$TR/$1.jsonl"; }
start1() { grep '^agent start' "$HERDR_STUB_LOG" | tail -1; }
# not_back LABEL TEXT: refused as above, and the message names the other way.
not_back() { refused "$1" "$2"; printf '%s' "$ERR" | grep -q -- '--replacer .*--todo ' || bad "$1: the way out" "err=$ERR"; }
# not_live LABEL TEXT: refused because somebody is live: the way out is that agent, no --replacer.
not_live() { refused "$1" "$2"; printf '%s' "$ERR" | grep -q 'park or reap that agent first$' && ! printf '%s' "$ERR" | grep -q -- '--replacer' || bad "$1: the way out" "err=$ERR"; }
transcript $UW lane-w; bd set-status lane-w in_progress
HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w; BEFORE=$(now_is)
HERDR_STUB_AGENTS=$(agents idle $UX) dw --resume lane-w; not_live "R1 the name is live: refused" "lane-w is live in pane w1:p5"
HERDR_STUB_AGENTS="{\"result\":{\"agents\":[{\"name\":\"zz\",\"pane_id\":\"w1:p7\",\"agent_session\":{\"value\":\"$UW\"}}]}}" dw --resume lane-w; not_live "R1 the session is live under another name: refused" "$UW is live in pane w1:p7"
HERDR_STUB_AGENTS_FAIL=1 dw --resume lane-w; not_back "R1 agent list fails: refused" "could not be read"
dw --resume lane-w --model opus; not_back "R1 a model of its own: refused" "drop those flags"
dw --resume no-such; not_back "R1 no such todo: refused" "no such todo"
dw --resume lane-n; not_back "R1 a todo without a session: refused" "name no session"
mv "$TR/$UW.jsonl" "$TMP/tr"; dw --resume lane-w; not_back "R2 no transcript: refused" "has no transcript"
transcript $UW lane-x; dw --resume lane-w; not_back "R2 the transcript's first pointer names another todo: refused" "belongs to todo lane-x"
transcript $UW lane-x "you are the REPLACER for todo"; dw --resume lane-w; not_back "R2 a replacer's pointer for another todo: refused" "belongs to todo lane-x"
mv "$TMP/tr" "$TR/$UW.jsonl"
mv "$RLANE" "$RLANE.gone"; dw --resume lane-w; mv "$RLANE.gone" "$RLANE"; not_back "R2 the lane tree is missing: refused" "is missing"
for st in verified complete; do
  bd set-status lane-w $st; BEFORE=$(now_is); dw --resume lane-w; not_back "R2 a $st todo: refused" "is $st"
done
bd set-status lane-w in_progress
# The good case. lane-w has a line in sessions.tsv from --park only, so no args:
# the last model and effort come from the transcript.
dw --resume lane-w; S=$(start1)
if [ $RC -eq 0 ] && printf '%s' "$S" | grep -q "^agent start lane-w .* --permission-mode bypassPermissions --model claude-haiku-5-5 --effort low --resume $UW " && ! printf '%s' "$S" | grep -qE -- '--(session-id|fork-session)' && printf '%s' "$S" | grep -q 'Your scratch files may be gone; lane-clean for board in that command: your cleanup' && printf '%s' "$S" | grep -q 'Read the comments on it since you were parked, .* get lane-w, and your relay_inbox(agent="lane-w"), and go on'; then ok "R3 the parked session is resumed under its name, last model and effort from the transcript, default prompt"; else bad "R3 resume" "rc=$RC err=$ERR start=$S"; fi
if grep '^pane split' "$HERDR_STUB_LOG" | grep -q -- "--cwd $RLANE --env HERDR_ORG_ROOT=$HERDR_ORG_ROOT --env PATH=.* --env CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1" && grep -q '^pane rename w1:p9 lane-w: lane-w$' "$HERDR_STUB_LOG" && wtodo | grep -q '^\[RESUMED: w1:p9\]' && [ "$(tsv $UW 7) $(tsv $UW 5)" = "live w1:p9" ] && [ "$(meta lane-w)" = "$m0" ] && printf '%s' "$OUT" | jq -e --arg u "$UW" '.session == $u and .pane_id == "w1:p9"' >/dev/null; then ok "R3 same tree, env and label, [RESUMED: w1:p9] filed, state live in the new pane"; else bad "R3 bookkeeping" "out=$OUT row=$(awk -v u=$UW '$3 == u' "$SESS") log=$(cat "$HERDR_STUB_LOG")"; fi
dw --resume lane-w --prompt "the review is in"
[ $RC -eq 0 ] && start1 | grep -q -- "--resume $UW the review is in$" && ok "R3 --prompt replaces the default prompt" || bad "R3 prompt" "rc=$RC err=$ERR start=$(start1)"
# R4: a start that fails leaves the session resumable; a failed newer start is no session.
bd comment lane-w "session: $UX name=lane-w cwd=$RLANE"; printf 'lane-w\tlane-w\t%s\t%s\tw1:p9\t-\tfailed\t\n' "$UX" "$RLANE" >>"$SESS"
HERDR_STUB_AGENTS=$(agents idle $UW) dw --park lane-w
HERDR_STUB_START=bad dw --resume lane-w
[ $RC -eq 1 ] && [ "$(tsv $UW 7)" = parked ] && ok "R4 the resume does not start: state parked again" || bad "R4 failed resume" "rc=$RC state=$(tsv $UW 7) err=$ERR"
dw --resume lane-w
[ $RC -eq 0 ] && start1 | grep -q -- "--resume $UW " && ok "R4 the next --resume works, and an id whose start failed is passed over" || bad "R4 again" "rc=$RC err=$ERR start=$(start1)"
# R5: agents started here, whole circle, one tree, the reviewer the newest: each
# --resume brings back its own (binary-skyline i1482, i1501). Above-default tiers
# need no second reason.
bd create lane-v --title "v" --body-file "$TMP/brief.md"; bd create rev-v --title "rv" --body-file "$TMP/brief.md"
dw --name lane-v --todo lane-v --cwd "$RLANE" --no-gauge --upgrade-reason "hard" -- --permission-mode acceptEdits --model opus --effort xhigh --advisor opus; V=$(started)
dw --name rev-v --todo rev-v --cwd "$RLANE" --no-gauge --keep-tier "small" -- --permission-mode bypassPermissions --model sonnet; R=$(started)
transcript "$V" lane-v; transcript "$R" rev-v
export HERDR_STUB_PANES='{"result":{"panes":[{"pane_id":"w1:p5","label":"lane-v: lane-v"},{"pane_id":"w1:p6","label":"rev-v: rev-v"}]}}'
AGV="{\"result\":{\"agents\":[{\"name\":\"lane-v\",\"pane_id\":\"w1:p5\",\"agent_status\":\"done\",\"agent_session\":{\"value\":\"$V\"}},{\"name\":\"rev-v\",\"pane_id\":\"w1:p6\",\"agent_status\":\"idle\",\"agent_session\":{\"value\":\"$R\"}}]}}"
HERDR_STUB_AGENTS=$AGV dw --park lane-v; r1=$RC
HERDR_STUB_AGENT_PANE=w1:p6 HERDR_STUB_AGENTS=$AGV dw --park rev-v; r2=$RC
nm=$(sh "$PLUGIN/scripts/board" get lane-v | grep -c 'MODEL: ')
dw --resume lane-v; r3=$RC; s3=$(start1); sp3=$(grep '^pane split' "$HERDR_STUB_LOG")
dw --resume rev-v; r4=$RC; s4=$(start1)
if [ "$r1$r2$r3$r4" = 0000 ] && [ "$V" != "$R" ] && printf '%s' "$s3" | grep -q "^agent start lane-v .* --permission-mode acceptEdits --model opus --effort xhigh --advisor opus --resume $V " && printf '%s' "$s4" | grep -q "^agent start rev-v .* --model sonnet --effort high --resume $R "; then ok "R5 worker and reviewer in one tree, parked and resumed: each comes back as itself, with its own args"; else bad "R5 the incident" "rcs=$r1$r2$r3$r4 V=$V R=$R s3=$s3 s4=$s4 err=$ERR"; fi
[ "$(sh "$PLUGIN/scripts/board" get lane-v | grep -c 'MODEL: ')" = "$nm" ] && ! printf '%s' "$sp3" | grep -q DISABLE_ADVISOR && ok "R5 no second [MODEL] filing, the advisor of the lane stays on" || bad "R5 tier" "split=$sp3"
# R6: park, resume and park again hold on to one id; a replacer's session is newer than a parked one.
HERDR_STUB_AGENTS=$AGV dw --park lane-v; r1=$RC; dw --resume lane-v; r2=$RC
[ "$r1$r2" = 00 ] && [ "$(awk -F'\t' '$1 == "lane-v"' "$SESS" | wc -l | tr -d ' ')" = 1 ] && start1 | grep -q -- "--resume $V " && ok "R6 a second park and resume: same id, still one line in sessions.tsv" || bad "R6 twice" "r=$r1$r2 err=$ERR"
HERDR_STUB_AGENTS=$AGV dw --park lane-v
dw --name lane-v --todo lane-v --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions; N=$(started)
transcript "$N" lane-v "you are the REPLACER for todo"
dw --resume lane-v
[ $RC -eq 0 ] && start1 | grep -q -- "--resume $N " && ok "R6 the replacer that came after the park is the one that comes back" || bad "R6 replacer" "rc=$RC N=$N err=$ERR start=$(start1)"
echo "--- one candidate or none (marketplace#20, bounce 1) ---------------------"
# T is the todo that now_is reads. pn PANE LABEL, ag NAME(as JSON) PANE STATUS UUID, lst panes|agents ITEM...
now_is() { sh "$PLUGIN/scripts/board" get "$T"; cat "$SESS"; }
pn() { printf '{"pane_id":"%s","label":"%s"}' "$1" "$2"; }
ag() { printf '{"name":%s,"pane_id":"%s","agent_status":"%s","agent_session":{"value":"%s"}}' "$1" "$2" "$3" "$4"; }
lst() { (IFS=,; printf '{"result":{"%s":[%s]}}' "$1" "${*:2}"); }
# lane NAME: a fresh todo NAME with its agent, started here. The id lands in I, its pane and list entry in PL and AL.
lane() {
  T=$1; bd create "$T" --title t --body-file "$TMP/brief.md"
  dw --name "$T" --todo "$T" --cwd "$RLANE" --no-gauge -- --permission-mode bypassPermissions
  I=$(started); transcript "$I" "$T"
  PL=$(lst panes "$(pn w1:p5 "$T: $T")"); AL=$(lst agents "$(ag "\"$T\"" w1:p5 idle "$I")")
  export HERDR_STUB_PANES=$PL
}
# CL: the cleanup after a park (1.11.6). cl GREP: how many lines of the todo match.
cl() { sh "$PLUGIN/scripts/board" get "$T" | grep -c "$1"; }
scr() { SCR=$(sh "$PLUGIN/scripts/lane-clean" path "$T"); echo x >"$SCR/log"; echo x >"$SCR/review.diff"; }
lane lane-k1; scr; mkdir -p "$PT/probe-k1" "$RLANE/target"; sh "$PLUGIN/scripts/lane-clean" add $T "$PT/probe-k1" >/dev/null; echo e >"$SCR/keep/e"
HERDR_STUB_AGENTS=$AL dw --park $T
if [ $RC -eq 0 ] && [ "$(printf '%s\n' "$OUT" | jq -r .parked)" = true ] && [ ! -e "$SCR/log" ] && [ ! -e "$PT/probe-k1" ] && [ -f "$SCR/review.diff" ] && [ -f "$SCR/keep/e" ] && [ -d "$RLANE/target" ] && [ "$(cl '^\[CLEANED: 2 path')" = 1 ] && [ "$(cl CLEAN-SKIPPED)" = 0 ]; then ok "CL1 a parked lane is cleaned: scratch and added paths go, the review package, keep/ and the build dirs stay, stdout is the JSON alone"; else bad "CL1 clean" "rc=$RC out=$OUT err=$ERR scr=$(ls "$SCR") todo=$(sh "$PLUGIN/scripts/board" get $T | tail -5)"; fi
rmdir "$RLANE/target"
lane lane-k2; scr; mkdir -p "$TMP/not-yours"; echo "$TMP/not-yours" >"$SCR/paths.list"
HERDR_STUB_AGENTS=$AL dw --park $T
[ $RC -eq 0 ] && [ "$(tsv "$I" 7)" = parked ] && [ -f "$SCR/log" ] && [ -d "$TMP/not-yours" ] && [ "$(cl '^\[CLEAN-SKIPPED: .*refused: ')" = 1 ] && ok "CL2 a refused cleanup: parked all the same, nothing deleted, one line on the todo" || bad "CL2 refused" "rc=$RC err=$ERR todo=$(sh "$PLUGIN/scripts/board" get $T | tail -5)"
lane lane-k3; scr
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "$T: $T")" "$(pn w1:p6 "rev-$T: $T")") HERDR_STUB_AGENTS=$(lst agents "$(ag "\"$T\"" w1:p5 idle "$I")" "$(ag "\"rev-$T\"" w1:p6 working "$UX")") dw --park $T
[ $RC -eq 0 ] && [ "$(tsv "$I" 7)" = parked ] && [ -f "$SCR/log" ] && [ "$(cl '^\[CLEAN-SKIPPED: .*an agent is on this todo in pane w1:p6')" = 1 ] && ok "CL3 another agent on the todo: no cleanup, one line says so" || bad "CL3 other agent" "rc=$RC err=$ERR todo=$(sh "$PLUGIN/scripts/board" get $T | tail -5)"
lane lane-k4; scr; rm -f "$SCR/review.diff"; mkdir "$SCR/ro"; echo x >"$SCR/ro/f"; chmod 555 "$SCR/ro"
HERDR_STUB_AGENTS=$AL dw --park $T; chmod 755 "$SCR/ro" 2>/dev/null
[ $RC -eq 0 ] && [ "$(tsv "$I" 7)" = parked ] && { [ ! -e "$SCR/ro" ] || [ "$(cl '^\[CLEANED: 1 path(s), .* scratch/lane-k4/log; NOT deleted: scratch/lane-k4/ro') $(cl CLEAN-SKIPPED)" = "1 0" ]; } && ok "CL4 a cleanup that fails: parked, one line on the todo" || bad "CL4 failed" "rc=$RC err=$ERR todo=$(sh "$PLUGIN/scripts/board" get $T | tail -5)"
# Q1: a worker and a reviewer on ONE todo, both orders.
for T in two-a two-b; do
  bd create "$T" --title t --body-file "$TMP/brief.md"
  who="$T rev-$T"; [ "$T" = two-a ] || who="rev-$T $T"
  for n in $who; do
    dw --name "$n" --todo "$T" --cwd "$RLANE" --no-gauge -- --permission-mode bypassPermissions
    I=$(started); transcript "$I" "$T"
    if [ "$n" = "$T" ]; then IW=$I; else IR=$I; fi
  done
  bd set-owner "$T" "$T"; m0=$(meta "$T")
  HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "$T: $T")" "$(pn w1:p6 "rev-$T: $T")")
  BOTH=$(lst agents "$(ag "\"$T\"" w1:p5 idle "$IW")" "$(ag "\"rev-$T\"" w1:p6 idle "$IR")")
  BEFORE=$(now_is)
  HERDR_STUB_AGENTS=$BOTH dw --resume "$T"; not_back "Q1 $who on one todo, both live: refused" "more than one agent"
  HERDR_STUB_AGENTS=$BOTH dw --park "$T"; r1=$RC
  HERDR_STUB_AGENT_PANE=w1:p6 HERDR_STUB_AGENTS=$BOTH dw --park "rev-$T"; r2=$RC
  [ "$r1$r2 $(tsv "$IW" 7) $(tsv "$IR" 7)" = "00 parked parked" ] && ok "Q1 $who: each is parked with its own last session: line" || bad "Q1 park $who" "rc=$r1$r2 err=$ERR"
  BEFORE=$(now_is)
  dw --resume "$T"; not_back "Q1 $who, both parked: refused, the worker listed" "$T ($IW, parked)"
  printf '%s' "$ERR" | grep -qF "rev-$T ($IR, parked)" && ok "Q1 $who: the reviewer listed too" || bad "Q1 list $who" "err=$ERR"
  dw --resume "$T" --name nobody; not_back "Q1 $who, --name of nobody on the todo: refused" "no session of nobody"
  dw --resume "$T" --name "$T"
  [ $RC -eq 0 ] && start1 | grep -q "^agent start $T .* --resume $IW " && [ "$(meta "$T")" = "$m0" ] && ok "Q1 $who: --name brings back the worker" || bad "Q1 worker $who" "rc=$RC err=$ERR start=$(start1) meta=$(meta "$T")"
  dw --resume "$T" --name "rev-$T"
  [ $RC -eq 0 ] && start1 | grep -q "^agent start rev-$T .* --resume $IR " && [ "$(meta "$T")" = "$m0" ] && ok "Q1 $who: --name brings back the reviewer, the owner of the todo stays" || bad "Q1 reviewer $who" "rc=$RC err=$ERR start=$(start1) meta=$(meta "$T")"
done
# Q2: somebody else on the todo, named or not.
lane lane-t; HERDR_STUB_AGENTS=$AL dw --park lane-t; BEFORE=$(now_is)
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "lane-t2: lane-t")") HERDR_STUB_AGENTS=$(lst agents "$(ag '"lane-t2"' w1:p5 working "$UX")") dw --resume lane-t; not_live "Q2 another name on the same todo: refused" "pane w1:p5 (lane-t2: lane-t)"
HERDR_STUB_AGENTS=$(lst agents "$(ag null w1:p5 working "")") dw --resume lane-t; not_live "Q2 the lane's own pane, its agent without a name: refused" "pane w1:p5 (lane-t: lane-t)"
HERDR_STUB_PANES='not json' dw --resume lane-t; not_back "Q2 pane list is no JSON: refused" "pane list could not be read"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "lane-t: lane-t")" "$(pn w1:p6 "zz: my-lane-t")") HERDR_STUB_AGENTS=$(lst agents "$(ag '"zz"' w1:p6 working "$UX")") dw --resume lane-t
[ $RC -eq 0 ] && start1 | grep -q -- "--resume $I " && ok "Q2 an empty pane of the lane and an agent on another todo: resumed" || bad "Q2 control" "rc=$RC err=$ERR"
# Q3: a later note that cannot be read. IB is the session it is about.
for how in empty middle; do
  if [ $how = empty ]; then IB=dddddddd-4444-4444-8444-444444444444; else IB=eeeeeeee-5555-4555-8555-555555555555; fi
  lane "note-$how"; HERDR_STUB_AGENTS=$AL dw --park "$T"
  if [ $how = empty ]; then note="session:  name=$T (replacer, bounce 1)"; else note="[ORCH] received. [PARKED-SESSION: uuid=$IB cwd=$RLANE] pane closed"; fi
  bd comment "$T" "$note"; BEFORE=$(now_is)
  dw --resume "$T"; not_back "Q3 $how: refused, the line quoted" "cannot be read: '$note'"
  transcript $IB lane-x; dw --resume "$T" --session $IB; not_back "Q3 $how: --session of another todo: refused" "belongs to todo lane-x"
  transcript $IB "$T"; dw --resume "$T" --session $IB
  [ $RC -eq 0 ] && start1 | grep -q "^agent start $T .* --resume $IB " && ok "Q3 $how: --session $IB brings that one back" || bad "Q3 $how --session" "rc=$RC err=$ERR start=$(start1)"
  bd comment "$T" "session: $I name=$T cwd=$RLANE"; dw --resume "$T"
  [ $RC -eq 0 ] && start1 | grep -q -- "--resume $I " && ok "Q3 $how: a readable line after it counts again" || bad "Q3 $how later" "rc=$RC err=$ERR"
done
IB=ffffffff-6666-4666-8666-666666666666; UZ=99999999-7777-4777-8777-777777777777
T=note-only; bd create $T --title t --body-file "$TMP/brief.md"; bd set-status $T in_progress; transcript $IB $T
bd comment $T "[PARKED-SESSION: uuid=$IB cwd=$RLANE] by hand"; BEFORE=$(now_is)
dw --resume $T; not_back "Q3 only a note without a name: refused as unreadable" "cannot be read"
printf '%s' "$ERR" | grep -q 'name no session' && bad "Q3 only: wording" "err=$ERR" || ok "Q3 only a note without a name: not called a todo without a session"
dw --resume $T --session nonsense; not_back "Q3 --session that is no uuid: refused" "is no uuid"
dw --resume $T --session $IB; not_back "Q3 --session, and nothing gives the name: refused" "add --name"
printf '{"text":"hello"}\n' >"$TR/$UZ.jsonl"; dw --resume $T --session $UZ --name lane-u; not_back "Q3 --session that neither the todo nor a pointer ties to it: refused" "nothing ties session $UZ"
dw --resume $T --session $IB --name lane-u
[ $RC -eq 0 ] && start1 | grep -q "^agent start lane-u .* --resume $IB " && ok "Q3 --session with --name: back" || bad "Q3 --session --name" "rc=$RC err=$ERR start=$(start1)"
# Q5: the agent goes to work between the check and the close.
lane lane-k
for late in "$(lst agents "$(ag '"lane-k"' w1:p5 working "$I")")" 'not json'; do
  HERDR_STUB_AGENTS=$AL HERDR_STUB_AGENTS_LATE=$late dw --park lane-k
  [ $RC -eq 1 ] && ! grep -q '^pane close' "$HERDR_STUB_LOG" && [ "$(tsv "$I" 7)" = live ] && sh "$PLUGIN/scripts/board" get lane-k | tail -3 | grep -q 'PARK-FAILED: w1:p5.*nothing was closed' && ok "Q5 no longer known to be idle right before the close (${late%% *}): not closed, said, state live" || bad "Q5 late" "rc=$RC err=$ERR state=$(tsv "$I" 7) log=$(cat "$HERDR_STUB_LOG")"
done
# Q6: an agent that waits for a relay message is not idle, whatever herdr says.
mkdir -p "$TMP/curlbin"
printf '#!/bin/sh\necho "$*" >>"$CURL_LOG"\n[ -n "${CURL_OUT:-}" ] || exit 7\necho "$CURL_OUT"\n' >"$TMP/curlbin/curl"; chmod +x "$TMP/curlbin/curl"
export CURL_LOG="$TMP/curl.log"
rpark() { : >"$CURL_LOG"; PATH="$TMP/curlbin:$PATH" ORG_RELAY_PORT=7999 CURL_OUT=$1 HERDR_STUB_AGENTS=$AL dw --park lane-k; }
BEFORE=$(now_is)
rpark '{"awaiting":["orch-x","lane-k"]}'; refused "Q6 the relay has it under awaiting: not parked" "relay_await"
grep -q -- '-m 2 http://127.0.0.1:7999/status' "$CURL_LOG" && ok "Q6 asked at ORG_RELAY_PORT, 2 s at most" || bad "Q6 call" "$(cat "$CURL_LOG")"
rpark '{"awaiting":["orch-x","lane-k2"]}'
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q relay && ok "Q6 others wait, it does not: parked" || bad "Q6 others" "rc=$RC err=$ERR"
for out in "" "not json"; do
  rpark "$out"
  [ $RC -eq 0 ] && [ "$(printf '%s\n' "$ERR" | grep -c 'relay')" = 1 ] && ok "Q6 no answer from the relay ('$out'): parked, one line on stderr" || bad "Q6 no answer '$out'" "rc=$RC err=$ERR"
done
dw --resume lane-k
[ $RC -eq 0 ] && start1 | grep -q 'relay_inbox(agent="lane-k")' && ok "Q6 the default prompt of --resume names relay_inbox" || bad "Q6 prompt" "rc=$RC start=$(start1)"
# Q9: three rules that had no test.
HERDR_STUB_START=filedcheck ds -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && [ "$(cat "$HERDR_STUB_LOG.filed")" = "1 1" ] && ok "Q9 the id is on the todo and in sessions.tsv when the start begins" || bad "Q9 before" "rc=$RC filed=$(cat "$HERDR_STUB_LOG.filed")"
lane lane-j; BEFORE=$(now_is)
HERDR_STUB_AGENTS=$(lst agents "$(ag '"zz"' w1:p5 idle "$I")") dw --park lane-j; refused "Q9 the list has another name in that pane: not parked" "has no lane-j in pane w1:p5"
UE=88888888-8888-4888-8888-888888888888   # not UX: that one is failed in sessions.tsv
T=lane-i; printf 'File it like this:\nsession: %s name=lane-i cwd=%s\n' $UE "$RLANE" >"$TMP/example.md"
bd create $T --title t --body-file "$TMP/example.md"; bd set-status $T in_progress; bd comment $T "a comment"; transcript $UE $T; BEFORE=$(now_is)
dw --resume $T; not_back "Q9 an example in the brief is no session of the todo (--resume)" "name no session"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "$T: $T")") HERDR_STUB_AGENTS=$(lst agents "$(ag "\"$T\"" w1:p5 idle $UE)") dw --park $T; refused "Q9 an example in the brief is no session of the todo (--park)" "says 'none'"
# Q10: ids in another case, and two --resume at once.
lane lane-q10; bd comment lane-q10 "session: $(printf '%s' "$I" | tr a-f A-F) name=lane-q10 cwd=$RLANE"
HERDR_STUB_AGENTS=$AL dw --park lane-q10
[ $RC -eq 0 ] && [ "$(tsv "$I" 7)" = parked ] && ok "Q10 an upper-case id on the todo is the lower-case one of herdr" || bad "Q10 case" "rc=$RC err=$ERR"
HERDR_STUB_AGENTS=$(lst agents "$(ag '"zz"' w1:p7 idle "$I")") dw --resume lane-q10
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'is live in pane w1:p7' && ok "Q10 the same id in lower case is live under another name: not resumed" || bad "Q10 live case" "rc=$RC err=$ERR"
lane lane-o; HERDR_STUB_AGENTS=$AL dw --park lane-o
dw --resume lane-o; w0=$RC
HERDR_STUB_START=taken sh "$DW" --resume lane-o >/dev/null 2>&1; l0=$?
[ "$w0$l0 $(tsv "$I" 7) $(tsv "$I" 5)" = "01 live w1:p9" ] && ok "Q10 a second --resume that loses the name: sessions.tsv keeps the pane of the first" || bad "Q10 loser after" "rc=$w0$l0 row=$(tsv "$I" 7) $(tsv "$I" 5)"
HERDR_STUB_AGENTS=$AL dw --park lane-o; : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents" "$HERDR_STUB_LOG.release"
HERDR_STUB_START=holdok sh "$DW" --resume lane-o >/dev/null 2>&1 & p=$!
i=0; until grep -q '^agent start' "$HERDR_STUB_LOG" || [ $i -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
HERDR_STUB_START=taken sh "$DW" --resume lane-o >/dev/null 2>&1; l0=$?
: >"$HERDR_STUB_LOG.release"; wait $p; w0=$?
[ "$w0$l0 $(tsv "$I" 7) $(tsv "$I" 5)" = "01 live w1:p9" ] && ok "Q10 the same while the first one still starts" || bad "Q10 loser during" "rc=$w0$l0 row=$(tsv "$I" 7) $(tsv "$I" 5) log=$(cat "$HERDR_STUB_LOG")"
echo "--- bounce 2 (marketplace#20) --------------------------------------------"
# todo NAME: a fresh in_progress todo, now T. said ID NAME: its session: line, transcript.
# nohow ID: a transcript without a pointer. row SLUG ID STATE: a sessions.tsv line.
todo() { T=$1; bd create "$T" --title t --body-file "$TMP/brief.md"; bd set-status "$T" in_progress; }
said() { bd comment "$T" "session: $1 name=$2 cwd=$RLANE"; transcript "$1" "$T"; }
nohow() { printf '{"text":"hello"}\n' >"$TR/$1.jsonl"; }
row() { printf '%s\t%s\t%s\t%s\tw1:p5\t-\t%s\t\n' "$1" "$1" "$2" "$RLANE" "$3" >>"$SESS"; }
back() { [ $RC -eq 0 ] && start1 | grep -q "^agent start $2 .* --resume $3 " && ok "$1" || bad "$1" "rc=$RC err=$ERR start=$(start1)"; }
n=0
uid() { n=$((n + 1)); U=$(printf 'abcdef%02d-0000-4000-8000-000000000000' $n); }
# B1: the one agent the readable notes name is not called like the todo.
for how in noname nonote failed session; do
  todo "one-$how"; uid; IW=$U; uid; IR=$U; transcript $IW $T
  case $how in
    noname|session) bd comment $T "[PARKED-SESSION: uuid=$IW cwd=$RLANE] by hand" ;;
    failed) said $IW $T; row $T $IW failed ;;
  esac
  said $IR rev-$T; BEFORE=$(now_is)
  if [ $how = session ]; then dw --resume $T --session $IW; else dw --resume $T; fi
  not_back "B1 $how: only the reviewer has a readable note: refused, named" "name is rev-$T"
  printf '%s' "$ERR" | grep -qF -- "--name rev-$T" && ok "B1 $how: asks for --name" || bad "B1 $how --name" "err=$ERR"
  dw --resume $T --name rev-$T; back "B1 $how: --name brings the reviewer back" rev-$T $IR
done
# B4: sessions.tsv knows the id as one of another todo; - is no todo.
uid; IO=$U; nohow $IO; row lane-other $IO live
todo mention; bd comment $T "lane-other runs as $IO, do not touch it"; BEFORE=$(now_is)
dw --resume $T --session $IO; not_back "B4 --session of another todo's line in sessions.tsv: refused" "is of todo lane-other"
uid; IO=$U; printf '{"type":"user","cwd":"%s","message":{"content":"hello"}}\n' "$RLANE" >"$TR/$IO.jsonl"; printf -- '-\tnotodo\t%s\t%s\tw1:p5\t-\tlive\t\n' $IO "$RLANE" >>"$SESS"
todo notodo; bd comment $T "started by hand as $IO"
dw --resume $T --session $IO --name notodo; back "B4 a line without a todo is no other todo" notodo $IO
# B6: five rules that held and had no test.
todo ownerless; uid; said $U rev-ownerless; m0=$(meta $T)
dw --resume $T --name rev-ownerless; back "B6 a reviewer comes back to a todo without an owner" rev-ownerless $U
[ "$(meta $T)" = "$m0" ] && ok "B6 and does not become its owner" || bad "B6 owner" "before=$m0 after=$(meta $T)"
todo nocwd; uid; bd comment $T "session: $U name=nocwd"
printf '{"type":"user","cwd":"%s","message":{"content":"you own todo nocwd. Read the brief"}}\n' "$RLANE" >"$TR/$U.jsonl"
dw --resume $T; back "B6 a note without a cwd: resumed" nocwd $U
grep '^pane split' "$HERDR_STUB_LOG" | grep -q -- "--cwd $RLANE " && ok "B6 in the cwd of the transcript" || bad "B6 cwd" "log=$(cat "$HERDR_STUB_LOG")"
todo pair; uid; said $U pair; BEFORE=$(now_is)
dw --resume $T --session $U --name rev-pair; not_back "B6 --session of one agent with --name of another: refused" "is of pair, not of rev-pair"
todo upper; uid; IG=$U; said $IG upper; uid; IF=$U; up=$(printf '%s' $IF | tr a-f A-F)
bd comment $T "session: $up name=upper cwd=$RLANE"; transcript $IF $T; row upper $IF failed
dw --resume $T; back "B6 a failed id written in upper case on the todo is passed over" upper $IG
todo mix; uid; said $U mix; bd comment $T "session:  name=mix (replacer)"; uid; said $U rev-mix; BEFORE=$(now_is)
dw --resume $T --name mix; not_back "B6 an unreadable line, then another agent's: still refused" "cannot be read"
# B7: --session is a way out, and the refusal says so.
todo nofile; uid; bd comment $T "session: $U name=nofile cwd=$RLANE"; BEFORE=$(now_is)
dw --resume $T; not_back "B7 no transcript: refused" "--session UUID"
todo bare; bd comment $T "a comment"; BEFORE=$(now_is)
dw --resume $T; not_back "B7 no session in the comments: refused" "--session UUID"
dw --resume $T --name bare; not_back "B7 the same with --name" "--session UUID"
todo others; uid; said $U rev-others; BEFORE=$(now_is)
dw --resume $T --name others; not_back "B7 sessions of others only: refused" "--session UUID"
echo "--- a name that herdr lost (#60) ----------------------------------------"
# un [PANE STATUS UUID]...: the agent list, every agent in it without a name.
un() { local a=(); while [ $# -gt 0 ]; do a+=("$(ag null "$1" "$2" "$3")"); shift 3; done; lst agents "${a[@]}"; }
lane lane-u60; BEFORE=$(now_is)
upark() { HERDR_STUB_UNNAMED=1 HERDR_STUB_AGENTS=$1 dw --park lane-u60 "${@:2}"; }
upark "$(un w1:p5 idle "$UX")"; refused "U1 the unnamed agent has another session: not parked" "no agent has its session $I"
refused "U1 its pane has an agent with another session: said, with the pane" "pane w1:p5 ('lane-u60: lane-u60') has an agent with session $UX"
printf '%s' "$ERR" | grep -q 'dispatch it fresh' && bad "U1 a second agent advised" "err=$ERR" || ok "U1 and no fresh dispatch is advised"
upark "$(un w1:p6 idle "$UX")"; refused "U1 its pane has no agent: a fresh dispatch is advised" "no agent has its session $I; dispatch it fresh instead"
HERDR_STUB_PANES='not json' upark "$(un w1:p5 idle "$UX")" --todo lane-u60; refused "U1 the pane list cannot be read: said" "herdr's pane list could not be read"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "lane-u60: one")" "$(pn w1:p6 "lane-u60: two")") upark "$(un w1:p5 idle "$I")"; refused "U1 two labels, two todos: said" "its pane labels name more than one todo (one, two)"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "zz: zz")") upark "$(un w1:p5 idle "$I")"; refused "U1 no label" "no pane label says which todo it has"
upark "$(un w1:p5 idle "$I" w1:p6 idle "$I")"; refused "U1 two panes with that session: not parked" "2 agents have its session $I"
upark "$(un w1:p5 idle "$I" w9:p1 idle "$I")"; refused "U1 the second one in another workspace: not parked" "2 agents have its session $I"
upark "$(lst agents "$(ag '"zz"' w1:p5 idle "$I")")"; refused "U1 the agent with that session has another name: not parked" "is called zz"
upark "$(un w1:p5 working "$I")"; refused "U2 unnamed but working: not parked" "herdr lists it as working"
upark 'not json'; refused "U2 the list cannot be read: not parked" "could not be read"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p6 "zz: zz")") upark "$(un w9:p1 idle "$I")" --todo lane-u60; refused "U2 its pane is in another workspace: not parked" "pane w9:p1 is not in this workspace"
HERDR_STUB_PANES=$(lst panes "$(pn w1:p5 "zz: zz")") upark "$(un w1:p5 idle "$I")" --todo lane-u60; refused "U2 its pane has the label of another lane: not parked" "is labelled 'zz: zz'"
PATH="$TMP/curlbin:$PATH" ORG_RELAY_PORT=7999 CURL_OUT='{"awaiting":["lane-u60"]}' upark "$(un w1:p5 idle "$I")"; refused "U2 unnamed with a live relay_await: not parked" "relay_await"
bd set-status lane-u60 blocked; BEFORE=$(now_is)
upark "$(un w1:p5 idle "$I")"; refused "U2 the todo is not in progress: not parked" "todo lane-u60 is blocked"
bd set-status lane-u60 in_progress
upark "$(un w1:p5 idle "$I" w1:p6 idle "$UX")" --why "waits on review"
if [ $RC -eq 0 ] && [ "$(grep '^pane close' "$HERDR_STUB_LOG")" = "pane close w1:p5" ] && [ "$(tsv "$I" 7)" = parked ] && sh "$PLUGIN/scripts/board" get lane-u60 | grep -qxF "[PARKED-SESSION: uuid=$I name=lane-u60 cwd=$RLANE] waits on review" && printf '%s' "$ERR" | grep -qF "pane w1:p5 has its session $I"; then ok "U3 the one unnamed agent with the lane's session: parked, and said"; else bad "U3 park" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"; fi
HERDR_STUB_LIST_LIVE= upark "$(un w1:p5 idle "$I")"
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q 'does not say that lane-u60 is gone' && ok "U3 herdr still lists its session after the close: exit 1, said" || bad "U3 session stays" "rc=$RC err=$ERR"
# At work by the read right before the close. That is the third list read here: the
# lookup has the first.
HERDR_STUB_LATE_AT=3 HERDR_STUB_AGENTS_LATE=$(un w1:p5 working "$I") upark "$(un w1:p5 idle "$I")"
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q "herdr now says 'working'" && ! grep -q '^pane close' "$HERDR_STUB_LOG" && ok "U3 at work right before the close: not closed" || bad "U3 late" "rc=$RC err=$ERR"
HERDR_STUB_LATE_AT=3 HERDR_STUB_AGENTS_LATE=$(un w1:p5 idle "$UX") upark "$(un w1:p5 idle "$I")"
[ $RC -eq 1 ] && printf '%s' "$ERR" | grep -q "herdr now says 'unlisted'" && ! grep -q '^pane close' "$HERDR_STUB_LOG" && ok "U3 another session right before the close (/clear): not closed" || bad "U3 clear" "rc=$RC err=$ERR"
# The resume: herdr gives up the pending launch, and the name with it, during the call.
HERDR_STUB_PENDING=2 dw --resume lane-u60
[ $RC -eq 0 ] && [ "$(grep -E '^agent (get|rename) w1:p9' "$HERDR_STUB_LOG" | cut -d' ' -f2 | tr '\n' ' ')" = "get get get rename " ] && grep -qx 'agent rename w1:p9 lane-u60' "$HERDR_STUB_LOG" && ok "U4 --resume: named again once the launch is no longer pending" || bad "U4 resume" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_PENDING=1 HERDR_STUB_IDLED=1 dw --resume lane-u60
[ $RC -eq 0 ] && [ "$(grep -c '^agent get w1:p9' "$HERDR_STUB_LOG")" = 2 ] && ! grep -q '^agent rename' "$HERDR_STUB_LOG" && ok "U4 --resume: the first turn ended in time and the name stayed: no rename" || bad "U4 idled" "rc=$RC log=$(cat "$HERDR_STUB_LOG")"
HERDR_STUB_PENDING=99 HERDR_STUB_STATUS=blocked dw --resume lane-u60 --timeout 4000
[ $RC -eq 0 ] && [ "$(grep -c '^agent get w1:p9' "$HERDR_STUB_LOG")" = 1 ] && ! grep -q '^agent rename' "$HERDR_STUB_LOG" && ! printf '%s' "$ERR" | grep -q WARNING && ok "U4 --resume: blocked on a question: no wait, no warning" || bad "U4 blocked" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
# Killed in the wait: the todo has the line all the same.
resumed() { sh "$PLUGIN/scripts/board" get lane-u60 | grep -c '^\[RESUMED: w1:p9\] lane-u60, session '; }
r0=$(resumed); : >"$HERDR_STUB_LOG"; rm -f "$HERDR_STUB_LOG.agents"
HERDR_STUB_PENDING=99 sh "$DW" --resume lane-u60 >/dev/null 2>&1 & p=$!
i=0; while ! grep -q '^agent get w1:p9' "$HERDR_STUB_LOG" && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
kill "$p"; wait "$p" 2>/dev/null; RC=$?
[ $RC -ne 0 ] && [ "$(resumed)" = $((r0 + 1)) ] && ok "U4 --resume killed in the wait: [RESUMED] is on the todo" || bad "U4 killed" "rc=$RC before=$r0 now=$(resumed)"
HERDR_STUB_PENDING=99 dw --name lane-u61 --prompt hi --no-gauge -- --permission-mode bypassPermissions
[ $RC -eq 0 ] && ! grep -q '^agent get w1:' "$HERDR_STUB_LOG" && ok "U4 a fresh start with a pending launch does not wait" || bad "U4 fresh" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
# --relaunch finds its pane with the same helper.
HERDR_STUB_SESSION=$I HERDR_STUB_UNNAMED=1 HERDR_STUB_AGENTS=$(un w1:p5 working "$I") dw --relaunch lane-u60 --model sonnet --keep-tier x --no-gauge
[ $RC -eq 0 ] && grep -qx 'pane close w1:p5' "$HERDR_STUB_LOG" && [ "$(tsv "$I" 7)" = closed ] && ok "U5 --relaunch of an unnamed lane: its own pane is reaped" || bad "U5 relaunch" "rc=$RC err=$ERR"
unset HERDR_STUB_CWD HERDR_STUB_PANES HERDR_STUB_LIST_LIVE
echo "--- placement: beside the orchestrator (operator order 2026-12-25) ------"
ORC=$HERDR_PANE_ID
export HERDR_STUB_TREE="$TMP/tree.json"
# tab W H [SPLIT...]: a tab with the orchestrator alone, then one worker for each
# PANE:DIRECTION[:RATIO], where PANE is o or the number of a worker.
tab() {
  jq -n --arg o "$ORC" --argjson w "$1" --argjson h "$2" '{w: $w, h: $h, n: 0, labels: {($o): "orchestrator: x"}, other: [], tree: {id: $o}}' >"$HERDR_STUB_TREE"
  shift 2; k=0
  for s in "$@"; do
    k=$((k + 1)); at=${s%%:*}; s=${s#*:}; r=${s#*:}; [ "$r" != "$s" ] || r=0.5
    [ "$at" = o ] && at=$ORC || at="w1:w$at"
    "$STUBBIN/herdr" pane split --pane "$at" --direction "${s%%:*}" --ratio "$r" --no-focus >/dev/null
    "$STUBBIN/herdr" pane rename "w1:w$k" "old-$k: old-$k"
  done
}
FOUR="o:right:0.4 1:right 2:down 1:down"   # what the rule makes of 326x185 with four workers
first() { printf '%s\n' "$FOUR" | cut -d' ' -f"1-$1"; }
# splits: where the panes of the last call went, "o right 0.4;w1 right;".
splits() { sed -n 's/^pane split --pane \([^ ]*\) --direction \([a-z]*\)\( --ratio \([^ ]*\)\)\{0,1\} --no-focus.*/\1 \2 \4/p' "$HERDR_STUB_LOG" | sed -e "s/^$ORC /o /" -e 's/^w1://' -e 's/ $//' | tr '\n' ';'; }
size() { "$STUBBIN/herdr" pane layout --pane "$ORC" | jq -r --arg p "$1" '.result.layout.panes[] | select(.pane_id == $p) | "\(.rect.width)x\(.rect.height)"'; }
go() { dw --name "$@" --prompt hi --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions; }
# went LABEL SPLITS: the last call was good and split exactly there.
went() { if [ $RC -eq 0 ] && [ "$(splits)" = "$2" ]; then ok "$1: $2"; else bad "$1" "rc=$RC want=$2 got=$(splits) err=$ERR"; fi; }

tab 326 185; n=0
for want in "o right 0.4;" "w1 right;" "w2 down;" "w1 down;" "w2 down;"; do
  n=$((n + 1)); go "new-$n"; went "L1 326 columns, worker $n" "$want"
done
[ "$(size "$ORC")" = 130x185 ] && ok "L1 with five workers the orchestrator has 130 columns and its full height" || bad "L1 orchestrator" "$(size "$ORC")"
# One of 2, 3 and 4 workers reaped, the next one comes.
while read -r n gone want; do
  # shellcheck disable=SC2046
  tab 326 185 $(first "$n"); "$STUBBIN/herdr" pane close "w1:w$gone"
  go next; went "L2 $n workers, w$gone reaped" "$want;"
done <<'EOF'
2 1 w2 right
2 2 w1 right
3 1 w2 right
3 2 w3 down
3 3 w2 down
4 1 w4 down
4 2 w3 down
4 3 w2 down
4 4 w1 down
EOF
tab 326 185 $(first 2); "$STUBBIN/herdr" pane close w1:w1; "$STUBBIN/herdr" pane close w1:w2
go next; went "L2 every worker reaped: a first worker again" "o right 0.4;"
# Too narrow for two panes of 80 columns beside each other.
tab 150 185; n=0
for want in "o down 0.6;" "w1 down;" "w2 down;"; do n=$((n + 1)); go "new-$n"; went "L3 150 columns, worker $n" "$want"; done
[ "$(size "$ORC")" = 150x111 ] && ok "L3 150 columns: the orchestrator is split once and keeps 0.6 of the height" || bad "L3 orchestrator" "$(size "$ORC")"
tab 159 185; go next; went "L3 159 columns: no room for two of 80" "o down 0.6;"
tab 160 185; go next; went "L3 160 columns: beside, both have 80" "o right 0.5;"
tab 199 185; go next; went "L3 199 columns: 0.4 of it is under 80, it keeps 80" "o right 0.4021;"
[ "$(size "$ORC") $(size w1:w1)" = "80x185 119x185" ] && ok "L3 199 columns: 80 and 119" || bad "L3 199 sizes" "$(size "$ORC") $(size w1:w1)"
tab 200 185; go next; went "L3 200 columns: 0.4 of it is 80" "o right 0.4;"
tab 180 185 o:down:0.6; go next; went "L3 180 columns: the workers' row has room for two" "w1 right;"
# The layout cannot be read.
tab 326 185 $(first 2); HERDR_STUB_LAYOUT_FAIL=1 go next; went "L4 no layout, two workers: a worker is split" "w2 down;"
tab 326 185; HERDR_STUB_LAYOUT_FAIL=1 go next; went "L4 no layout, no worker" "o right 0.4;"
# Only the orchestrator's own tab counts.
far() { jq -c '.other = [{pane_id: "w1:far", tab_id: "w1:t2", label: "far: far"}]' "$HERDR_STUB_TREE" >"$TMP/far.json" && mv "$TMP/far.json" "$HERDR_STUB_TREE"; }
tab 326 185; far; go next; went "L5 a worker in another tab is not counted" "o right 0.4;"
tab 326 185; far; HERDR_STUB_LAYOUT_FAIL=1 go next; went "L5 the same without a layout" "o right 0.4;"
tab 326 185; "$STUBBIN/herdr" pane split --pane "$ORC" --direction right --no-focus >/dev/null
go next; went "L5 a pane without a lane label is not a worker, and the orchestrator's own width counts" "o right 0.4908;"
[ "$(size "$ORC")" = 80x185 ] && ok "L5 it keeps 80 of its 163 columns and its full height" || bad "L5 size" "$(size "$ORC")"
# The pane list fails, or does not have the caller's pane: the layout says who is there.
tab 326 185 $(first 1); HERDR_STUB_LIST_FAIL=1 go next; went "L5 no pane list, one other pane: that one" "w1 right;"
tab 326 185 $(first 3); HERDR_STUB_LIST_FAIL=1 go next; went "L5 no pane list, three other panes: the largest" "w1 down;"
tab 326 185; HERDR_STUB_LIST_FAIL=1 go next; went "L5 no pane list, the orchestrator alone" "o right 0.4;"
tab 326 185 $(first 2); HERDR_WORKSPACE_ID=w7 go next; went "L5 HERDR_WORKSPACE_ID of another workspace" "w2 down;"
tab 326 185 $(first 2); HERDR_PANE_ID=w1:gone go next
[ $RC -eq 1 ] && [ "$(splits)" = "gone right 0.4;" ] && ok "L5 the caller's pane is gone: no other pane is split" || bad "L5 gone" "rc=$RC got=$(splits)"
# --direction keeps its meaning.
tab 326 185 $(first 1); go next --direction down; went "L6 --direction splits the caller's pane, without a ratio" "o down;"
# Every path that opens a pane.
bd create lane-place --title "q" --body-file "$TMP/brief.md"; bd set-owner lane-place lane-place; bd set-status lane-place in_progress
UQ=dddddddd-4444-4444-8444-444444444444
bd comment lane-place "session: $UQ name=lane-place cwd=$RLANE"; transcript "$UQ" lane-place
tab 326 185 $(first 2); dw --resume lane-place; went "L7 --resume" "w2 down;"
tab 326 185 $(first 2); dw --name lane-place --todo lane-place --cwd "$RLANE" --replacer --no-gauge -- --permission-mode bypassPermissions; went "L7 --replacer" "w2 down;"
tab 326 185 $(first 3); "$STUBBIN/herdr" pane rename w1:w3 "lane-place: lane-place"
HERDR_STUB_AGENT_PANE=w1:w3 HERDR_STUB_CWD="$RLANE" dw --relaunch lane-place --model sonnet --keep-tier x --no-gauge; went "L7 --relaunch: placed after the reap" "w2 down;"
tab 326 185 $(first 2); HERDR_STUB_START=timeout-once HERDR_STUB_REAP=w1:w2 go next
went "L7 the retry looks again: w2 went during the first start" "w2 down;w1 right;"
# Dispatches side by side: the label is there before the start, which can take 20 s.
tab 326 185; go next
awk '/^pane rename w1:w1 next$/ { l = 1 } /^agent start/ { exit !l }' "$HERDR_STUB_LOG" && ok "L8 the pane is labelled before the start: the next dispatch counts it" || bad "L8 label" "log=$(cat "$HERDR_STUB_LOG")"
[ ! -s "$HERDR_STUB_LOG.held" ] && ok "L8 no placement lock is held during the start" || bad "L8 held" "$(cat "$HERDR_STUB_LOG.held")"
# Two at the same moment: one places its pane after the other.
wrong=""
for i in 1 2 3 4 5 6 7 8 9 10; do
  tab 326 185; : >"$HERDR_STUB_LOG"; pids=""
  for l in par-a par-b; do sh "$DW" --name "$l" --prompt hi --no-gauge --relay-to orch-x -- --permission-mode bypassPermissions >/dev/null 2>&1 & pids="$pids $!"; done; wait $pids
  [ "$(splits) $(size "$ORC")" = "o right 0.4;w1 right; 130x185" ] || wrong="$wrong [$i: $(splits) $(size "$ORC")]"
done
[ -z "$wrong" ] && ok "L9 two dispatches at the same moment, ten times: the orchestrator is split once" || bad "L9 side by side" "$wrong"
PLOCK="$HERDR_ORG_ROOT/place-${ORC%%:*}.lock"
echo 999999 >"$PLOCK"; tab 326 185; go next; went "L9 the lock of a killed dispatch does not block" "o right 0.4;"
[ ! -e "$PLOCK" ] && ok "L9 and it is gone" || bad "L9 stale lock" "$(cat "$PLOCK")"
mkdir "$PLOCK"; tab 326 185; go next; went "L9 no lock to be had: the dispatch goes on without it" "o right 0.4;"; rmdir "$PLOCK"
unset HERDR_STUB_TREE
HERDR_STUB_SPLIT_FAIL=1 go next
[ $RC -eq 1 ] && [ ! -e "$PLOCK" ] && ok "L9 a refused split leaves no lock" || bad "L9 refused split" "rc=$RC err=$ERR"
# orch* is the name of a conductor, and place_pane takes no pane with that label for a worker.
for a in "--name orch-fix --prompt hi" "--relaunch orch-fix --model sonnet --keep-tier x"; do
  dw $a --no-gauge; [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -qF "'orch-fix'" && printf '%s' "$ERR" | grep -q 'conductor' && [ ! -s "$HERDR_STUB_LOG" ] && ok "L10 $a: refused before any herdr call" || bad "L10 $a" "rc=$RC err=$ERR log=$(cat "$HERDR_STUB_LOG")"
done
echo "--- trust by default for a copy of a trusted repo (1.11.4) -------------"
unset HERDR_STUB_PANES HERDR_STUB_AGENTS HERDR_STUB_CWD HERDR_STUB_LIST_LIVE
mkdir -p "$TMP/trust"; G=$(cd -P "$TMP/trust" && pwd); CFG="$HOME/.claude.json"
# repo NAME: a git repo with a worktree NAME-wt and a skyrift workspace NAME-workspaces/ws.
marker() { printf 'id = "ws1"\nsource_root = "%s"\nsource_id = "%s"\n' "$2" "$3" >"$1/.skyrift-workspace"; }   # DIR SOURCE ID
repo() {
  git init -q "$G/$1" && git -C "$G/$1" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m a
  git -C "$G/$1" worktree add -q "$G/$1-wt" 2>/dev/null
  printf 'id = "id-%s"\nsource_root = "%s"\nworkspaces_dir = "%s"\n' "$1" "$G/$1" "$G/$1-workspaces" >"$G/$1/.skyrift"
  mkdir -p "$G/$1-workspaces/ws/.git"; marker "$G/$1-workspaces/ws" "$G/$1" "id-$1"
}
repo good; repo other
GOOD=$(jq -n --arg g "$G/good" --arg o "$G/other" --arg p "$G" '{projects: {($g): {hasTrustDialogAccepted: true}, ($o): {hasTrustDialogAccepted: false}, ($p): {hasTrustDialogAccepted: true}}}')
printf '%s\n' "$GOOD" >"$CFG"; sum0=$(cksum <"$CFG")
# tl DIR [flags]: one dispatch into DIR, onto the trust dialog with Yes selected.
tl() { tl_d=$1; shift; HERDR_STUB_TRUST=${tl_m:-yes} dw --name lane-a --todo lane-a --cwd "$tl_d" --no-gauge "$@" -- --permission-mode bypassPermissions; keys=$(grep 'send-keys' "$HERDR_STUB_LOG" | awk '{print $NF}' | tr '\n' ' '); }
answered() { [ $RC -eq 0 ] && printf '%s' "$OUT" | jq -e --arg b "$2" '.trust == "accepted" and .accepted_by == $b and .state == "working"' >/dev/null && [ "$keys" = "enter " ] && ok "$1" || bad "$1" "rc=$RC keys=$keys out=$OUT err=$ERR"; }
# asked LABEL REASON: no key, and stderr says why.
asked() { [ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "prompt" and .state == "trust-prompt" and .accepted_by == ""' >/dev/null && [ -z "$keys" ] && printf '%s' "$ERR" | grep -qF -- "$2" && ok "exit 3, no key: $1" || bad "$1" "rc=$RC keys=$keys out=$OUT err=$ERR"; }
tl "$G/good-workspaces/ws"; answered "T1 a skyrift workspace of a trusted repo: answered by default" default
tl "$G/good-wt"; answered "T1 a linked worktree of a trusted repo: answered by default" default
ln -s "$G/good-wt" "$G/link"; tl "$G/link"; answered "T1 the same worktree through a symlink" default
tl "$G/good-wt" --accept-trust; answered "T1 with --accept-trust it is the flag" flag
tl "$G/other-wt" --accept-trust; answered "T1 --accept-trust on a copy of an untrusted repo" flag
tl "$G/good-workspaces/ws" --no-accept-trust; asked "T2 --no-accept-trust, workspace of a trusted repo" "Not answered: --no-accept-trust"
tl "$G/good-wt" --no-accept-trust; asked "T2 --no-accept-trust, worktree of a trusted repo" "Not answered: --no-accept-trust"
for f in "--accept-trust --no-accept-trust" "--no-accept-trust --accept-trust"; do
  tl "$G/good-wt" $f; [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'exclude each other' && [ ! -s "$HERDR_STUB_LOG" ] && ok "T2 $f: exit 2 before any herdr call" || bad "T2 $f" "rc=$RC err=$ERR"
done
for w in other-workspaces/ws other-wt; do tl "$G/$w"; asked "T3 $w: the source is not trusted, only its parent folder is" "$G/other is not trusted in"; done
mkdir "$G/plain"; tl "$G/plain"; asked "T3 a folder without a source" "is not a skyrift workspace or a linked git worktree"
tl "$G/good"; asked "T3 a repo itself is no copy" "is not a skyrift workspace or a linked git worktree"
# Forged: whoever writes into the lane folder can write these files.
mkdir -p "$G/fake"; marker "$G/fake" "$G/good" id-good; tl "$G/fake"; asked "T4 a copied marker outside the workspaces folder" "does not have $G/fake as its copy"
mkdir -p "$G/good-workspaces/fake/deep"; marker "$G/good-workspaces/fake" "$G/good" id-other; tl "$G/good-workspaces/fake"; asked "T4 a marker with another source_id" "as its copy"
marker "$G/good-workspaces/fake" "$G/good" ""; tl "$G/good-workspaces/fake"; asked "T4 a marker without a source_id" "as its copy"
marker "$G/good-workspaces/fake/deep" "$G/good" id-good; tl "$G/good-workspaces/fake/deep"; asked "T4 a marker one folder too deep" "as its copy"
marker "$G/good-workspaces/fake" good id-good; tl "$G/good-workspaces/fake"; asked "T4 a marker with a relative source" "is no folder"
mv "$G/good/.skyrift" "$G/reg"; tl "$G/good-workspaces/ws"; asked "T4 a source that is not registered" "as its copy"
sed "s|^source_root = .*|source_root = \"$G/other\"|" "$G/reg" >"$G/good/.skyrift"; tl "$G/good-workspaces/ws"; asked "T4 a source whose registration is about another folder" "as its copy"
mv "$G/reg" "$G/good/.skyrift"
mkdir "$G/fakewt"; cp "$G/good-wt/.git" "$G/fakewt/.git"; tl "$G/fakewt"; asked "T5 a copied worktree link" "does not have $G/fakewt as its copy"
echo "gitdir: $G/good/.git/worktrees/none" >"$G/fakewt/.git"; tl "$G/fakewt"; asked "T5 a link to a worktree that does not exist" "is not a skyrift workspace or a linked git worktree"
echo "gitdir: $G/good/.git/modules/x" >"$G/fakewt/.git"; tl "$G/fakewt"; asked "T5 a submodule link" "is not a skyrift workspace or a linked git worktree"
mkdir "$G/mix"; cp "$G/good-wt/.git" "$G/mix/.git"; marker "$G/mix" "$G/good" id-good; tl "$G/mix"; asked "T5 marker and link, both copied" "as its copy"
[ "$(cksum <"$CFG")" = "$sum0" ] && ok "T6 .claude.json is only read" || bad "T6 written" "$(cat "$CFG")"
for how in broken cut empty string; do
  case $how in broken) echo '{"projects": nonsense' ;; cut) printf '%s\n{"x":' "$GOOD" ;; empty) : ;; string) printf '%s' "$GOOD" | jq '.projects[].hasTrustDialogAccepted = "true"' ;; esac >"$CFG"
  for w in good-workspaces/ws good-wt; do tl "$G/$w"; asked "T6 .claude.json $how, $w" "$G/good is not trusted in"; done
done
rm -f "$CFG"; tl "$G/good-wt"; asked "T6 no .claude.json" "is not trusted in"
mkdir "$G/cfg"; printf '%s\n' "$GOOD" >"$G/cfg/.claude.json"
CLAUDE_CONFIG_DIR="$G/cfg" tl "$G/good-wt"; answered "T6 the file in CLAUDE_CONFIG_DIR counts" default
printf '%s\n' "$GOOD" >"$CFG"
HERDR_STUB_TRUST_FRAME="$TMP/home.txt" HERDR_STUB_TRUST_YES="$HOMEY" tl "$G/good-wt"
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unknown" and .accepted_by == ""' >/dev/null && [ -z "$keys" ] && ok "exit 3, no key: T7 the wider question, by default as with the flag" || bad "T7 wider question" "rc=$RC keys=$keys out=$OUT"
tl_m=stuck tl "$G/good-wt"
[ $RC -eq 3 ] && printf '%s' "$OUT" | jq -e '.trust == "unconfirmed" and .accepted_by == ""' >/dev/null && [ "$keys" = "up down " ] && printf '%s' "$ERR" | grep -q 'trust (default): after 2 move' && ok "exit 3: T7 Yes never selected, by default: no enter" || bad "T7 stuck" "rc=$RC keys=$keys out=$OUT err=$ERR"

echo "--- --code-mode (1.11.4) -----------------------------------------------"
CM=CLAUDE_CODE_EXPERIMENTAL_CODE_MODE
env_of() { grep '^pane split' "$HERDR_STUB_LOG" | tail -1 | grep -oE -- "--env $CM=[^ ]*" | tr '\n' ' '; }
for m in on off none; do
  case $m in on) want="--env $CM=1 " ;; off) want="--env $CM=0 " ;; none) want="" ;; esac
  flag="--code-mode $m"; json=$m; row="live|--permission-mode bypassPermissions --model sonnet --effort high|$m"
  [ $m != none ] || { flag=""; json=""; row=${row%|none}; }
  T=lane-cm-$m; bd create $T --title "$T" --body-file "$TMP/brief.md"
  dw --name $T --todo $T --cwd "$RLANE" --no-gauge $flag -- --permission-mode bypassPermissions; I=$(started)
  [ $RC -eq 0 ] && [ "$(env_of)" = "$want" ] && printf '%s' "$OUT" | jq -e --arg m "$json" '.code_mode == $m' >/dev/null && ! start1 | grep -q 'code-mode' && ok "C1 ${flag:-no --code-mode}: pane env '$want', nothing in claude's args" || bad "C1 $m" "rc=$RC env=$(env_of) out=$OUT err=$ERR start=$(start1)"
  [ "$(awk -F'\t' -v u="$I" '$3 == u' "$SESS" | cut -f7- | tr '\t' '|')" = "$row" ] && ok "C1 $m: sessions.tsv ends in $row" || bad "C1 $m tsv" "$(awk -F'\t' -v u="$I" '$3 == u' "$SESS")"
  transcript "$I" $T
  dw --resume $T
  [ $RC -eq 0 ] && start1 | grep -q -- "--effort high --resume $I " && [ "$(env_of)" = "$want" ] && ok "C2 $m: --resume starts it with the same pane env" || bad "C2 $m" "rc=$RC env=$(env_of) err=$ERR start=$(start1)"
  dw --resume $T; [ $RC -eq 0 ] && [ "$(env_of)" = "$want" ] && ok "C2 $m: and the resume after that" || bad "C2 $m twice" "rc=$RC env=$(env_of) err=$ERR"
  now_is >"$TMP/before"; dw --resume $T --code-mode on
  [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'drop those flags' && ! grep -q '^pane split' "$HERDR_STUB_LOG" && now_is | cmp -s - "$TMP/before" && ok "C2 $m: --resume --code-mode is refused, nothing changed" || bad "C2 $m flag" "rc=$RC err=$ERR"
  P="{\"result\":{\"panes\":[{\"pane_id\":\"w1:p5\",\"label\":\"$T: $T\"}]}}"
  HERDR_STUB_PANES=$P HERDR_STUB_SESSION=$I HERDR_STUB_CWD=$RLANE HERDR_STUB_START=bad dw --relaunch $T --model sonnet --keep-tier x --no-gauge --no-accept-trust
  [ $RC -eq 1 ] && printf '%s' "$ERR" | grep -qF -- "--no-accept-trust${flag:+ $flag} -- " && ok "C3 $m: the re-dispatch of a failed --relaunch has both flags" || bad "C3 $m redo" "rc=$RC err=$ERR"
  HERDR_STUB_PANES=$P HERDR_STUB_SESSION=$I HERDR_STUB_CWD=$RLANE dw --relaunch $T --model sonnet --keep-tier x --no-gauge
  [ $RC -eq 0 ] && [ "$(started)" != "$I" ] && [ "$(env_of)" = "$want" ] && [ "$(awk -F'\t' -v u="$(started)" '$3 == u { print $9 }' "$SESS")" = "$json" ] && ok "C3 $m: --relaunch keeps it, on the new session's line too" || bad "C3 $m" "rc=$RC env=$(env_of) err=$ERR"
done
I=$(started)
HERDR_STUB_PANES=$P HERDR_STUB_SESSION=$I HERDR_STUB_CWD=$RLANE dw --relaunch $T --code-mode off --model sonnet --keep-tier x --no-gauge
[ $RC -eq 0 ] && [ "$(env_of)" = "--env $CM=0 " ] && ok "C3 --relaunch --code-mode changes it" || bad "C3 change" "rc=$RC env=$(env_of) err=$ERR"
I=$(started); HERDR_STUB_PANES=$P HERDR_STUB_CWD=$RLANE dw --relaunch $T --model sonnet --keep-tier x --no-gauge
[ $RC -eq 0 ] && [ "$(env_of)" = "--env $CM=0 " ] && ok "C3 herdr names no session: the last session: line on the todo has the mode" || bad "C3 no session" "rc=$RC env=$(env_of) err=$ERR"
for v in 1 On ""; do
  dw --name lane-a --todo lane-a --no-gauge --code-mode "$v" -- --permission-mode bypassPermissions
  [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -qF -- "--code-mode takes on or off, got '$v'" && [ ! -s "$HERDR_STUB_LOG" ] && ok "C4 --code-mode '$v': exit 2 before any herdr call" || bad "C4 '$v'" "rc=$RC err=$ERR"
done
# The wording is the one of Claude Code's docs, not a captured frame.
HERDR_STUB_WAIT_FAIL=1 HERDR_STUB_TALK="$(printf ' Code Mode is experimental\n ❯ 1. Yes, turn on Code Mode\n   2. No')" dw --name lane-a --todo lane-a --no-gauge --code-mode on -- --permission-mode bypassPermissions
printf '%s' "$OUT" | jq -e '.submit == "launch-arg-unconfirmed" and .trust == "none"' >/dev/null && printf '%s' "$ERR" | grep -q 'question whether to turn on Code Mode' && ! grep -q 'send-keys' "$HERDR_STUB_LOG" && ok "C5 the question of a first Code Mode session: named on stderr, no key" || bad "C5 question" "rc=$RC out=$OUT err=$ERR"

echo "--- a worktree link and its source name each other (review of 1.11.4) ---"
link() { printf 'gitdir: %s\n' "$2" >"$1/.git"; }   # DIR ADMIN-DIR
NOCOPY="is not a skyrift workspace or a linked git worktree"
mkdir "$G/other/sub"; git -C "$G/other" worktree add -q "$G/other-wt2" 2>/dev/null
jq --arg s "$G/other/sub" --arg w "$G/other-wt2" '.projects[$s] = {hasTrustDialogAccepted: true} | .projects[$w] = .projects[$s]' "$CFG" >"$G/cfg/.claude.json"
export CLAUDE_CONFIG_DIR="$G/cfg"
# A worktree deleted without a prune, and its folder made again by somebody else.
git -C "$G/good" worktree add -q "$G/stale" 2>/dev/null; rm -r "$G/stale"; mkdir "$G/stale"
link "$G/stale" "$G/good/.git/worktrees/gone"; tl "$G/stale"; asked "S1 an unpruned worktree path made again, the link names no worktree" "$NOCOPY"
link "$G/stale" "$G/good/.git/worktrees/../../../other/.git"; tl "$G/stale"; asked "S2 the same, the link leads to another repo" "$NOCOPY"
link "$G/good-wt" "$G/good/.git/worktrees/../../../other/.git"; tl "$G/good-wt"; asked "S3 a live worktree, its link rewritten to another repo" "$NOCOPY"
# git takes the whole file as the path, drops CR and LF at its end and stops at a NUL. Two
# links of the attacker's own, for the two readings: one to the admin folder, one to the other repo.
A="$G/att"; mkdir "$A"; ADM="$G/good/.git/worktrees/good-wt"; OTH="$G/other/.git"
ln -s "$ADM" "$A/l"; ln -s "$OTH" "$A/$(printf 'l\nx')"; printf 'gitdir: %s\nx\n' "$A/l" >"$G/good-wt/.git"
tl "$G/good-wt"; asked "A1 a second line in .git" "$NOCOPY"
ln -s "$ADM" "$A/$(printf 'c\r')"; ln -s "$OTH" "$A/c"; printf 'gitdir: %s\r\n' "$A/c" >"$G/good-wt/.git"
tl "$G/good-wt"; asked "A2 a CR at the end of the link" "$NOCOPY"
ln -s "$ADM" "$A/zz"; ln -s "$OTH" "$A/z"; printf 'gitdir: %s\000z\n' "$A/z" >"$G/good-wt/.git"
tl "$G/good-wt"; asked "A3 a NUL in the link" "$NOCOPY"
# Names that end in a newline, which $( ) drops: a repo and a workspaces folder of somebody
# else beside the trusted ones, and a worktree of the trusted repo itself.
NL=$(printf '\nx'); NL=${NL%x}; E="$G/good$NL"
git init -q "$E"; git -C "$E" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m a
git -C "$E" worktree add -q "$G/nl-wt" 2>/dev/null; ln -s "$E" "$A/e"
link "$G/nl-wt" ../att/e/.git/worktrees/nl-wt; echo ../../../../nl-wt/.git >"$E/.git/worktrees/nl-wt/gitdir"
tl "$G/nl-wt"; asked "N1 a worktree of the repo good<newline>" "$NOCOPY"
mkdir -p "$G/good-workspaces$NL/ws/.git"; marker "$G/good-workspaces$NL/ws" "$G/good" id-good
tl "$G/good-workspaces$NL/ws"; asked "N2 a workspace in good-workspaces<newline>" "$NOCOPY"
git -C "$G/good" worktree add -q --detach "$G/cut$NL" 2>/dev/null; mkdir "$G/cut"
link "$G/cut" "$(dirname "$(grep -l "$G/cut" "$G"/good/.git/worktrees/*/gitdir)")"
tl "$G/cut"; asked "N3 the folder cut, the trusted repo has a worktree cut<newline>" "$G/good does not have $G/cut as its copy"
link "$G/good-wt" "$G/good/.git/worktrees/good-wt"; tl "$G/good-wt"; answered "S3 the link put right again: answered" default
link "$G/other-wt" "$G/other/sub/.git/worktrees/other-wt"; tl "$G/other-wt"; asked "U1 a worktree of an untrusted repo, the link names a trusted subfolder of it" "$NOCOPY"
link "$G/other-wt" "$G/other-wt2/.git/worktrees/other-wt"; tl "$G/other-wt"; asked "U2 the same, the link names a trusted sibling worktree" "$NOCOPY"
link "$G/other-wt" "$G/good/.git/worktrees/other-wt"; GIT_DIR="$G/other/.git" tl "$G/other-wt"; asked "G1 GIT_DIR of the untrusted repo in the dispatcher's env" "$NOCOPY"
link "$G/other-wt" "$G/other/.git/worktrees/other-wt"
# worktree.useRelativePaths writes both files like this.
link "$G/good-wt" ../good/.git/worktrees/good-wt; echo ../../../../good-wt/.git >"$G/good/.git/worktrees/good-wt/gitdir"
tl "$G/good-wt"; answered "S0 a worktree with relative paths: answered" default
link "$G/good-wt" "$G/good/.git/worktrees/good-wt"; echo "$G/good-wt/.git" >"$G/good/.git/worktrees/good-wt/gitdir"
unset CLAUDE_CONFIG_DIR
H=$HOME; unset HOME; tl "$G/good-workspaces/ws"; export HOME="$H"; asked "H1 HOME and CLAUDE_CONFIG_DIR both unset" "is not trusted in"

echo "--- the lane folder is resolved once (review of 1.11.4) ----------------"
# split_in DIR: the pane was split in DIR; tsv has it too.
split_in() { grep '^pane split' "$HERDR_STUB_LOG" | tail -1 | grep -qF -- "--cwd $1 --env "; }
mkdir "$G/evil"; ln -s "$G/evil" "$G/lane"
printf '#!/bin/sh\n[ "$1 $2" != "agent wait" ] || ln -sfn "%s" "%s"\nexec "%s" "$@"\n' "$G/good-wt" "$G/lane" "$STUBBIN/herdr" >"$TMP/swap"; chmod +x "$TMP/swap"
HERDR_BIN_PATH="$TMP/swap" tl "$G/lane"; asked "E6 --cwd a symlink that leads to a real copy only after the start" "$G/evil $NOCOPY"
split_in "$G/evil" && [ "$(tsv "$(started)" 4)" = "$G/evil" ] && ok "E6 the start and sessions.tsv have the folder of the start" || bad "E6 folder" "row=$(tsv "$(started)" 4) log=$(grep '^pane split' "$HERDR_STUB_LOG")"
# No folder at the start: refused, also when a copy is there by the time of the check.
ln -s "$G/nowhere" "$G/dang"; sed "s#$G/lane#$G/dang#" "$TMP/swap" >"$TMP/swap2"; chmod +x "$TMP/swap2"
for d in dang none; do
  sh "$PLUGIN/scripts/board" get lane-a | cat - "$SESS" >"$TMP/before"
  HERDR_BIN_PATH="$TMP/swap2" tl "$G/$d"
  [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -qF "'$G/$d' is not a folder" && [ ! -s "$HERDR_STUB_LOG" ] && sh "$PLUGIN/scripts/board" get lane-a | cat - "$SESS" | cmp -s - "$TMP/before" && ok "D --cwd $d is no folder: exit 2, nothing split, nothing filed" || bad "D $d" "rc=$RC keys=$keys out=$OUT err=$ERR"
done
L="$TMP/rlink"; ln -s "$RLANE" "$L"; T=lane-link; bd create $T --title "$T" --body-file "$TMP/brief.md"
dw --name $T --todo $T --cwd "$L" --no-gauge -- --permission-mode bypassPermissions; I=$(started)
[ $RC -eq 0 ] && split_in "$RLANE" && [ "$(tsv "$I" 4)" = "$RLANE" ] && sh "$PLUGIN/scripts/board" get $T | grep -qxF "session: $I name=$T cwd=$RLANE" && ok "E7 --cwd through a symlink: split, sessions.tsv and todo have the folder itself" || bad "E7 symlink" "rc=$RC err=$ERR row=$(tsv "$I" 4) log=$(grep '^pane split' "$HERDR_STUB_LOG")"
# A lane from before: its note and its line have the symlink.
I=e8e8e8e8-0000-4000-8000-000000000000; bd comment $T "session: $I name=$T cwd=$L"; transcript "$I" $T
printf '%s\t%s\t%s\t%s\tw1:p5\t-\tparked\t--permission-mode bypassPermissions --model sonnet --effort high\toff\n' $T $T "$I" "$L" >>"$SESS"
dw --resume $T
[ $RC -eq 0 ] && start1 | grep -q -- "--effort high --resume $I " && split_in "$RLANE" && [ "$(env_of)" = "--env $CM=0 " ] && [ "$(tsv "$I" 7)" = live ] && [ "$(tsv "$I" 4)" = "$L" ] && ok "E8 --resume of a line with the symlink: comes back, in the folder itself" || bad "E8 old line" "rc=$RC err=$ERR start=$(start1) row=$(awk -F'\t' -v u="$I" '$3 == u' "$SESS")"
# An unlabelled pane is proven by its cwd: both sides may be written through a symlink.
NL='{"result":{"panes":[{"pane_id":"w1:p5"}]}}'
rl() { HERDR_STUB_PANES=$NL HERDR_STUB_CWD=$1 dw --relaunch $T --todo $T --cwd "$2" --model sonnet --keep-tier x --no-gauge; }
rl "$RLANE" "$L"; [ $RC -eq 0 ] && split_in "$RLANE" && ok "E9 --relaunch, unlabelled pane: --cwd is a symlink to the agent's folder" || bad "E9 link" "rc=$RC err=$ERR"
rl "$L" "$RLANE"; [ $RC -eq 0 ] && split_in "$RLANE" && ok "E9 the same the other way round" || bad "E9 reverse" "rc=$RC err=$ERR"
for d in "$G/evil" /nonexistent2; do
  rl /nonexistent "$d"; [ $RC -eq 2 ] && ! grep -qE '^pane (split|close)' "$HERDR_STUB_LOG" && ok "E9 $(basename "$d") is not the agent's folder: refused" || bad "E9 $d" "rc=$RC err=$ERR"
done

echo "--- a tab or newline in the agent args (review of 1.11.4) --------------"
for m in off none newline; do
  T=lane-tab-$m; bd create $T --title "$T" --body-file "$TMP/brief.md"
  case $m in none) flag=""; want=""; end="" ;; *) flag="--code-mode off"; want="--env $CM=0 "; end="|off" ;; esac
  case $m in newline) arg=$(printf 'a\non') ;; *) arg=$(printf 'a\ton') ;; esac
  dw --name $T --todo $T --cwd "$RLANE" --no-gauge $flag -- --permission-mode bypassPermissions --append-system-prompt "$arg"; I=$(started)
  [ "$(awk -F'\t' -v u="$I" '$3 == u' "$SESS" | cut -f7- | tr '\t' '|')" = "live|--permission-mode bypassPermissions --append-system-prompt a on --model sonnet --effort high$end" ] && ok "M3 $m: one row in sessions.tsv, with a space there" || bad "M3 $m tsv" "rc=$RC err=$ERR row=$(awk -F'\t' -v u="$I" '$3 == u' "$SESS")"
  transcript "$I" $T; dw --resume $T
  [ $RC -eq 0 ] && [ "$(env_of)" = "$want" ] && ok "M3 $m: --resume has the mode of the start" || bad "M3 $m resume" "rc=$RC env=$(env_of) err=$ERR"
done

echo
echo "dispatch-worker: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
