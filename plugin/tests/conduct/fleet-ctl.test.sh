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
# and wait answer agent_not_found at once. After `pane run` STUB_LIST_FAIL makes
# `agent list` fail, STUB_EXITS drops the agent once it was waited for, and
# STUB_RENAME_FAIL refuses the rename as herdr does. STUB_FIRST_LIST spoils only
# the first `agent list`: fail exits 1, error answers without a list, empty prints
# nothing. STUB_CREATE makes `workspace create` fail, or answer without a pane id
# (nopane); STUB_RUN_FAIL makes `pane run` fail.
# STUB_TRUST puts the folder-trust dialog up, in the real frame of
# frame-trust-no.txt, which draws only the selected row: no / yes is the
# preselected row, never redraws on every read, deaf ignores enter. Any move key
# goes to the other row, enter on Yes starts the agent, enter on No ends it. It is
# drawn from pane read STUB_DIALOG_AT on (default 1); until then the agent's
# status is unknown, as measured on herdr 0.9.5. STUB_FRAME is another frame with
# No selected, STUB_YES its row that trusts. STUB_NEXT is the frame of a dialog that
# comes up once the first one was accepted. STUB_TALK: the started agent's own text
# names the dialog.
cat >"$TMP/bin/herdr" <<'EOF'
#!/bin/sh
{ for a in "$@"; do printf '[%s]' "$a"; done; echo; } >>"$STUB_LOG"
listed() {
  [ "$(awk '/^\[pane\]\[run\]/ { r = 1 } r && /^\[agent\]\[list\]/ { n++ } END { print n + 0 }' "$STUB_LOG")" -ge "${STUB_LISTED_AT:-1}" ]
}
not_found() { echo '{"error":{"code":"agent_not_found","message":"agent target not found"}}'; exit 1; }
# What the pane shows: starting, yes | no (the selected row), started, or gone.
screen() {
  awk -v t="${STUB_TRUST:-}" -v at="${STUB_DIALOG_AT:-1}" '
    BEGIN { s = t == "" ? "started" : t == "yes" ? "yes" : "no" }
    /^\[(pane|agent)\]\[send-keys\]/ && (s == "yes" || s == "no") {
      if (/\[enter\]$/) { if (t != "deaf") s = s == "yes" ? "started" : "gone" }
      else s = s == "yes" ? "no" : "yes"
    }
    /^\[pane\]\[read\]/ { reads++ }
    END { if (t != "" && reads + 0 < at + 0) s = "starting"; print s }' "$STUB_LOG"
}
ran() { grep -q '^\[pane\]\[run\]' "$STUB_LOG"; }
case "$1 $2" in
  "agent list")
    if [ -n "${STUB_FIRST_LIST:-}" ] && [ "$(grep -c '^\[agent\]\[list\]' "$STUB_LOG")" = 1 ]; then
      case $STUB_FIRST_LIST in fail) echo 'herdr socket not reachable' >&2; exit 1 ;; error) echo '{"error":{"code":"internal"}}' ;; esac
      exit 0
    fi
    if ran && [ -n "${STUB_LIST_FAIL:-}" ]; then echo 'herdr socket not reachable' >&2; exit 1; fi
    if ran && { [ "$(screen)" = gone ] || { [ -n "${STUB_EXITS:-}" ] && grep -q '^settled' "$STUB_LOG"; }; }; then echo '{"result":{"agents":[]}}'; exit 0; fi
    case $(screen) in started) st=working; [ -z "${STUB_NEXT:-}" ] || st=blocked ;; starting) st=unknown ;; *) st=blocked ;; esac
    ! grep -q '^settled' "$STUB_LOG" || st=idle
    if listed; then echo '{"result":{"agents":[{"name":null,"pane_id":"w9:p1","agent_status":"'$st'"}]}}'; else cat "$STUB_AGENTS"; fi ;;
  "agent rename")
    listed || not_found
    [ -z "${STUB_RENAME_FAIL:-}" ] || { echo '{"error":{"code":"agent_name_taken","message":"agent name is already in use"}}'; exit 1; }
    echo "renamed $3 $4" >>"$STUB_LOG" ;;
  "pane read")
    case $(screen) in
      no) cat "$STUB_FRAME" ;;
      yes) sed -e 's/^   Yes, .*/   No, exit/' -e "s/❯ No, exit/❯ ${STUB_YES:-Yes, I trust this folder}/" "$STUB_FRAME" ;;
      started) [ -z "${STUB_NEXT:-}" ] || cat "$STUB_NEXT"
        [ -z "${STUB_TALK:-}" ] || echo 'todo i19: spawn presses enter on "Yes, I trust this folder"' ;;
    esac
    [ "${STUB_TRUST:-}" != never ] || grep -c . "$STUB_LOG" ;;
  "workspace create")
    case ${STUB_CREATE:-} in
      fail) echo '{"error":{"code":"internal","message":"no workspace today"}}'; exit 1 ;;
      nopane) echo '{"result":{"workspace":{"workspace_id":"w9"}}}' ;;
      *) echo '{"result":{"root_pane":{"pane_id":"w9:p1"},"workspace":{"workspace_id":"w9"}}}' ;;
    esac ;;
  "pane run") [ -z "${STUB_RUN_FAIL:-}" ] || { echo '{"error":{"code":"pane_not_found","message":"pane is gone"}}'; exit 1; } ;;
  "agent wait")
    listed || not_found
    target=$3
    shift 3
    settle=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --until ]; then
        case $2 in
          idle|blocked|done) settle=1 ;;
          working|unknown) ;;
          *) echo "invalid agent status: $2 (expected idle, working, blocked, done, or unknown)" >&2; exit 2 ;;
        esac
      fi
      shift
    done
    [ "$target" != "${STUB_MISSING_AGENT:-}" ] || exit 1
    [ -n "$settle" ] || { [ "$(screen)" = started ]; exit; }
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

# spawn [VAR=x ...]: one spawn of org $ORG at the temp repo, with $ARGS.
ORG=demo; ARGS=""
spawn() {
  rm -f "$LOG"
  OUT=$(env HOME="$TMP/home" PATH="$TMP/bin:$PATH" HERDR_ENV=1 HERDR_BIN_PATH="$TMP/bin/herdr" \
    STUB_LOG="$LOG" STUB_AGENTS="$TMP/agents" STUB_FRAME="$HERE/../jev/fixtures/frame-trust-no.txt" "$@" \
    sh "$FLEET" spawn --repo "$TMP/repo" --org "$ORG" $ARGS 2>&1)
  RC=$?
}
field() { printf '%s' "$OUT" | jq -r "$1" 2>/dev/null; }
sent() { grep -F '[pane][run]' "$LOG"; }
keys() { grep -F '[send-keys]' "$LOG" | sed 's/.*\[\(.*\)\]$/\1/' | tr '\n' ' '; }
closed() { grep -qE '^\[(pane|workspace)\]\[close\]' "$LOG"; }
# failed TEXT: spawn exited 1, printed no JSON, named the pane and TEXT, and left the pane open.
failed() { [ "$RC" -eq 1 ] && ! printf '%s' "$OUT" | grep -q '^{' && printf '%s' "$OUT" | grep -q 'w9:p1' && printf '%s' "$OUT" | grep -qF "$1" && ! closed; }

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
failed 'lists no agent in pane w9:p1' && [ "$(grep -cF '[agent][list]' "$LOG")" -le 100 ] && ! grep -qF '[agent][rename]' "$LOG" \
  && ok "an agent that never shows up: the wait is bounded, exit 1, stderr says so" || bad "never listed" "rc=$RC out=$OUT"

spawn STUB_LIST_FAIL=1
failed 'could not be read' && ! printf '%s' "$OUT" | grep -q 'lists no agent' && [ "$(grep -cF '[agent][list]' "$LOG")" -le 100 ] \
  && ok "an agent list that cannot be read: exit 1, and stderr does not call it no agent" || bad "unreadable list" "rc=$RC out=$OUT"

spawn STUB_EXITS=1
failed 'lists no agent in pane w9:p1' \
  && ok "an agent that exits before it has settled: exit 1" || bad "exits" "rc=$RC out=$OUT"

# Folder-trust dialog (claudecode-jev-marketplace#19).
spawn STUB_TRUST=no
[ "$RC" -eq 0 ] && [ "$(keys)" = "down enter " ] && [ "$(field .name)" = orch-demo ] && grep -qxF 'settled orch-demo' "$LOG" \
  && ok "trust dialog, No preselected: down, then enter on Yes" || bad "trust no" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TRUST=no STUB_LISTED_AT=3
[ "$RC" -eq 0 ] && [ "$(keys)" = "down enter " ] && grep -qxF 'renamed w9:p1 orch-demo' "$LOG" \
  && ok "trust dialog up before herdr lists the agent: same keys" || bad "trust before listing" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TRUST=yes STUB_DIALOG_AT=3
[ "$RC" -eq 0 ] && [ "$(keys)" = "enter " ] && [ "$(field .name)" = orch-demo ] \
  && ok "trust dialog, Yes preselected and drawn late: enter only" || bad "trust yes" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TRUST=never
failed 'enter was NOT sent' && [ -z "$(keys)" ] \
  && ok "trust dialog that never settles: no key at all, exit 1" || bad "trust never" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TRUST=deaf
failed 'still up after enter' && [ "$(keys)" = "down enter " ] \
  && ok "trust dialog that stays up after enter: exit 1, no second enter" || bad "trust deaf" "rc=$RC keys=$(keys) out=$OUT"
# The dialog of Claude Code 2.1.358 (rust-binary-org-relay#57); the frames are described in dispatch.test.sh.
FX="$HERE/../jev/fixtures"
for pair in "frame-trust-folder-358-short:Yes, I trust this folder" "frame-trust-repo-358:Yes, I trust this repository"; do
  fx=${pair%%:*}
  spawn STUB_TRUST=no STUB_FRAME="$FX/$fx.txt" STUB_YES="${pair#*:}"
  [ "$RC" -eq 0 ] && [ "$(keys)" = "down enter " ] && [ "$(field .name)" = orch-demo ] \
    && ok "$fx, No preselected: down, then enter on Yes" || bad "$fx, no" "rc=$RC keys=$(keys) out=$OUT"
  spawn STUB_TRUST=yes STUB_FRAME="$FX/$fx.txt" STUB_YES="${pair#*:}"
  [ "$RC" -eq 0 ] && [ "$(keys)" = "enter " ] \
    && ok "$fx, Yes preselected: enter only" || bad "$fx, yes" "rc=$RC keys=$(keys) out=$OUT"
done
# Built from strings of the binary, not captured (dispatch.test.sh).
sed -e 's/Trust this repository?/Trust this repository and your home folder?/' -e 's/Yes, I trust this repository/& and my home folder/' "$FX/frame-trust-repo-358.txt" >"$TMP/home.txt"
spawn STUB_TRUST=no STUB_FRAME="$TMP/home.txt"
failed 'does not know: "Trust this repository and your home folder?"' && [ -z "$(keys)" ] \
  && ok "a trust dialog spawn does not know: no key, exit 1, the title is quoted" || bad "unknown dialog" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TRUST=yes STUB_FRAME="$FX/frame-trust-repo-358.txt" STUB_YES='Yes, I trust this repository' STUB_NEXT="$TMP/home.txt"
failed 'does not know: "Trust this repository and your home folder?"' && [ "$(keys)" = "enter " ] \
  && ok "an unknown trust dialog after an accepted one: no further key, exit 1, the title is quoted" || bad "unknown after accepted" "rc=$RC keys=$(keys) out=$OUT"
spawn STUB_TALK=1
[ "$RC" -eq 0 ] && [ -z "$(keys)" ] && [ "$(field .name)" = orch-demo ] \
  && ok "a settled conductor whose text names the dialog: no key, no failure" || bad "trust talk" "rc=$RC keys=$(keys) out=$OUT"

# Names (claudecode-jev-marketplace#19): herdr takes [a-z][a-z0-9_-]{0,31}.
ORG=binary-lsp-typescript-server
spawn
[ "$RC" -eq 2 ] && printf '%s' "$OUT" | grep -q 'orch-binary-lsp-typescript-server.*33 characters.*--name' && ! grep -qE '^\[(workspace|pane)\]' "$LOG" 2>/dev/null \
  && ok "a 33-character name: exit 2, names --name, nothing created" || bad "long name" "rc=$RC out=$OUT log=$(cat "$LOG" 2>&1)"
ARGS="--name orch-lsp-typescript-server"
spawn
[ "$RC" -eq 0 ] && [ "$(field .name)" = orch-lsp-typescript-server ] && [ "$(field .org)" = "$ORG" ] && grep -qxF 'renamed w9:p1 orch-lsp-typescript-server' "$LOG" \
  && [ "$(sent)" = "[pane][run][w9:p1][conduct $ORG --orient]" ] \
  && ok "--name names the agent, the org keeps its own" || bad "--name" "rc=$RC out=$OUT log=$(cat "$LOG" 2>&1)"
ORG=orchestrates-32-chars-exact; ARGS=""
spawn
[ "$RC" -eq 0 ] && [ "$(field .name)" = "orch-$ORG" ] && [ "$(printf '%s' "orch-$ORG" | wc -c | tr -d ' ')" = 32 ] \
  && ok "a 32-character name fits" || bad "32 characters" "rc=$RC out=$OUT"
ORG=demo; ARGS="--name Demo.x"
spawn
[ "$RC" -eq 2 ] && printf '%s' "$OUT" | grep -q "refuses the agent name 'Demo.x'" && ! grep -qE '^\[(workspace|pane)\]' "$LOG" 2>/dev/null \
  && ok "--name goes by the same rule: exit 2, nothing created" || bad "bad --name" "rc=$RC out=$OUT"
ARGS="--name lead-x"
spawn
[ "$RC" -eq 2 ] && printf '%s' "$OUT" | grep -q "'lead-x' does not start with orch.*later spawn" && [ ! -e "$LOG" ] \
  && ok "a --name that does not start with orch: exit 2, says why, herdr is not called" || bad "--name prefix" "rc=$RC out=$OUT log=$(cat "$LOG" 2>&1)"
ARGS=""
spawn STUB_RENAME_FAIL=1
failed 'agent name is already in use' && ! grep -q '^settled' "$LOG" \
  && ok "a rename that fails: exit 1 with herdr's reason" || bad "rename fails" "rc=$RC out=$OUT"
spawn STUB_CREATE=fail
[ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'did not create a workspace.*no workspace today' && ! grep -q '^\[pane\]' "$LOG" \
  && ok "a workspace create that fails: exit 1 with herdr's reason, nothing is typed" || bad "create fails" "rc=$RC out=$OUT"
spawn STUB_CREATE=nopane
[ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'no pane id.*"workspace_id":"w9"' && ! grep -q '^\[pane\]' "$LOG" \
  && ok "a workspace create without a pane id: exit 1, shows the answer, nothing is typed" || bad "create without pane" "rc=$RC out=$OUT"
spawn STUB_RUN_FAIL=1
failed 'pane is gone' && ! grep -qF '[agent][rename]' "$LOG" \
  && ok "a pane run that fails: exit 1 with herdr's reason" || bad "pane run fails" "rc=$RC out=$OUT"

printf '{"result":{"agents":[{"cwd":"%s","name":"orch-old","pane_id":"w1:p1","workspace_id":"w1"}]}}\n' "$TMP/repo" >"$TMP/agents"
spawn
[ "$RC" -eq 0 ] && [ "$(field .already_running)" = true ] && [ "$(field .name)" = orch-old ] && [ "$(field .pane_id)" = w1:p1 ] \
  && ok "a running orch-* agent at that cwd is reported" || bad "already running" "rc=$RC out=$OUT"
[ "$(cat "$LOG")" = '[agent][list]' ] && ok "and nothing is created" || bad "created anyway" "$(cat "$LOG")"
for how in fail error empty; do
  spawn STUB_FIRST_LIST=$how
  [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'agent list could not be read.*Nothing was created' && [ "$(cat "$LOG")" = '[agent][list]' ] \
    && ok "the first agent list cannot be read ($how) while a conductor runs there: exit 1, nothing is created" || bad "first list, $how" "rc=$RC out=$OUT log=$(cat "$LOG")"
done
sed -i.bak 's/orch-old/orch-x/' "$TMP/agents"; ARGS="--name orch-x"
spawn
[ "$RC" -eq 0 ] && [ "$(field .already_running)" = true ] && [ "$(field .name)" = orch-x ] && [ "$(cat "$LOG")" = '[agent][list]' ] \
  && ok "a running agent with the --name name is found too, nothing is created" || bad "already running, --name" "rc=$RC out=$OUT"

# Called through a chain of symlinks, two of them relative: pane-lib.sh is next
# to the script, not next to the link.
mkdir -p "$TMP/links" "$TMP/far"
ln -s "$(cd "$HERE/../../scripts" && pwd)/fleet-ctl" "$TMP/links/abs"
ln -s abs "$TMP/links/same"; ln -s ../links/same "$TMP/far/fleet-ctl"
ARGS=""; REAL=$FLEET; FLEET="$TMP/far/fleet-ctl"
spawn
FLEET=$REAL
[ "$RC" -eq 0 ] && [ "$(field .already_running)" = true ] \
  && ok "called through symlinks, relative ones included, spawn works" || bad "symlink" "rc=$RC out=$OUT"
# A link target can go through a directory symlink and then "..", which the
# kernel resolves from where that symlink points. "last": such a path is the
# script itself. "loop": it is one more link, a relative one.
mkdir -p "$TMP/deep/sub" "$TMP/deep/hop"
ln -s "$(cd "$HERE/.." && pwd)" "$TMP/links/tests"; ln -s tests/../scripts/fleet-ctl "$TMP/links/last"
ln -s "$TMP/links/abs" "$TMP/deep/hop/abs"; ln -s abs "$TMP/deep/hop/fleet-ctl"
ln -s "$TMP/deep/sub" "$TMP/links/sub"; ln -s sub/../hop/fleet-ctl "$TMP/links/loop"
for l in last loop; do
  FLEET="$TMP/links/$l"
  spawn
  FLEET=$REAL
  [ "$RC" -eq 0 ] && [ "$(field .already_running)" = true ] \
    && ok "called through a directory symlink and .. ($l), spawn works" || bad "directory symlink, $l" "rc=$RC out=$OUT"
done

echo "fleet-ctl: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
