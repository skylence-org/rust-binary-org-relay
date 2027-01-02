#!/bin/sh
# conduct.test.sh: the conductor's injected launch defaults (1.9.0). A fake
# `claude` first on PATH records its argv and the advisor env var, so no real
# session starts and no tokens are spent.
#
# Run: sh plugin/tests/conduct/conduct.test.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
CONDUCT="$HERE/../../scripts/conduct"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$CONDUCT_TEST_OUT"
printf 'advisor_off=%s\n' "${CLAUDE_CODE_DISABLE_ADVISOR_TOOL:-}" >>"$CONDUCT_TEST_OUT"
printf 'acw=%s\n' "${CLAUDE_CODE_AUTO_COMPACT_WINDOW-unset}" >>"$CONDUCT_TEST_OUT"
printf 'cm=%s\n' "${CLAUDE_CODE_EXPERIMENTAL_CODE_MODE-unset}" >>"$CONDUCT_TEST_OUT"
# The argv itself, one bracketed element per argument, so a split prompt shows.
for a in "$@"; do printf '[%s]\n' "$a"; done >>"$CONDUCT_TEST_OUT"
EOF
chmod +x "$TMP/bin/claude"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }

# Run conduct with a clean env: only the vars the test names reach it.
run() {
  env -i HOME="$TMP/home" PATH="$TMP/bin:/usr/bin:/bin" CONDUCT_TEST_OUT="$TMP/out" "$@" sh "$CONDUCT" testorg 2>/dev/null
  ARGS=$(sed -n 1p "$TMP/out"); ENVL=$(sed -n 2p "$TMP/out"); ACW=$(sed -n 3p "$TMP/out"); CM=$(sed -n 4p "$TMP/out")
}
runargs() {
  env -i HOME="$TMP/home" PATH="$TMP/bin:/usr/bin:/bin" CONDUCT_TEST_OUT="$TMP/out" sh "$CONDUCT" testorg "$@" 2>/dev/null
  ARGS=$(sed -n 1p "$TMP/out"); ENVL=$(sed -n 2p "$TMP/out"); ACW=$(sed -n 3p "$TMP/out"); CM=$(sed -n 4p "$TMP/out")
}

run
[ "$ARGS" = "--autocompact 300k --effort high --model opus" ] && ok "bare conduct: --model opus --effort high --autocompact 300k" || bad "defaults" "args=$ARGS"
[ "$ENVL" = "advisor_off=1" ] && ok "bare conduct: advisor tool off in the env" || bad "advisor off" "$ENVL"
printf '%s' "$ARGS" | grep -q opusplan && bad "opusplan" "args=$ARGS" || ok "no opusplan"

runargs --model fable --effort=xhigh --autocompact 500k --resume
[ "$ARGS" = "--model fable --effort=xhigh --autocompact 500k --resume" ] && ok "explicit --model/--effort/--autocompact win, nothing injected twice" || bad "explicit" "args=$ARGS"

runargs --advisor fable
[ "$ARGS" = "--autocompact 300k --effort high --model opus --advisor fable" ] && [ "$ENVL" = "advisor_off=" ] && ok "explicit --advisor: kept, env var not set" || bad "explicit advisor" "args=$ARGS env=$ENVL"

run CONDUCT_ADVISOR=fable
[ "$ARGS" = "--advisor fable --autocompact 300k --effort high --model opus" ] && [ "$ENVL" = "advisor_off=" ] && ok "CONDUCT_ADVISOR=fable: advisor injected, env var not set" || bad "env advisor" "args=$ARGS env=$ENVL"

run CONDUCT_EFFORT= CONDUCT_AUTOCOMPACT=
[ "$ARGS" = "--model opus" ] && ok "empty CONDUCT_EFFORT / CONDUCT_AUTOCOMPACT: no injection" || bad "suppress" "args=$ARGS"

run ORGCLAUDE_MODEL=sonnet
[ "$ARGS" = "--autocompact 300k --effort high --model sonnet" ] && ok "ORGCLAUDE_MODEL fallback honored" || bad "fallback" "args=$ARGS"

# The injected window also rides CLAUDE_CODE_AUTO_COMPACT_WINDOW: a mod (the
# status-bar HUD) can read the env but never the launch flag.
run
[ "$ACW" = "acw=300k" ] && ok "bare conduct: CLAUDE_CODE_AUTO_COMPACT_WINDOW=300k beside --autocompact 300k" || bad "acw default" "$ACW"
run CONDUCT_AUTOCOMPACT=600k
[ "$ARGS" = "--autocompact 600k --effort high --model opus" ] && [ "$ACW" = "acw=600k" ] && ok "CONDUCT_AUTOCOMPACT=600k: flag and env agree" || bad "acw override" "args=$ARGS $ACW"
runargs --autocompact 500k
[ "$ACW" = "acw=unset" ] && ok "explicit --autocompact: env var not set" || bad "acw explicit" "$ACW"
run CONDUCT_AUTOCOMPACT=
[ "$ACW" = "acw=unset" ] && ok "empty CONDUCT_AUTOCOMPACT: env var not set" || bad "acw suppress" "$ACW"

# Code Mode off for the conductor (1.9.2): Remote Control refuses a Code Mode
# session, and the operator drives the conductor remotely. Workers keep the
# box default (their panes never see this env).
run
[ "$CM" = "cm=0" ] && ok "bare conduct: CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0" || bad "code mode off" "$CM"
run CONDUCT_CODE_MODE=1
[ "$CM" = "cm=1" ] && ok "CONDUCT_CODE_MODE=1: Code Mode on" || bad "code mode on" "$CM"
run CONDUCT_CODE_MODE=
[ "$CM" = "cm=unset" ] && ok "empty CONDUCT_CODE_MODE: the box setting decides" || bad "code mode suppress" "$CM"

# --orient (#34): conduct owns the canonical pointer, so fleet-ctl types plain
# words through `herdr pane run`, which drops quotes.
POINTER="You are this org's conductor. Invoke the herdr-agent-org:herdr-orchestrator skill FIRST, before any org action - it is your role contract - then run ORIENT."
argv() { sed -n '5,$p' "$TMP/out" | tr '\n' ' '; }

runargs --orient
[ "$(argv)" = "[--autocompact] [300k] [--effort] [high] [--model] [opus] [$POINTER] " ] && ok "--orient: the whole pointer is ONE argument, after the injected flags" || bad "orient" "argv=$(argv)"
runargs --orient --model fable
[ "$(argv)" = "[--autocompact] [300k] [--effort] [high] [$POINTER] [--model] [fable] " ] && ok "--orient --model fable: the explicit model wins" || bad "orient model" "argv=$(argv)"
runargs --model fable --orient
[ "$(argv)" = "[--autocompact] [300k] [--effort] [high] [$POINTER] [--model] [fable] " ] && ok "--orient works after other args and never reaches claude" || bad "orient last" "argv=$(argv)"
run
[ "$(argv)" = "[--autocompact] [300k] [--effort] [high] [--model] [opus] " ] && ok "no --orient: no prompt" || bad "no orient" "argv=$(argv)"

for flag in --resume --resume=abc -r --continue -c; do
  rm -f "$TMP/out"
  msg=$(env -i HOME="$TMP/home" PATH="$TMP/bin:/usr/bin:/bin" CONDUCT_TEST_OUT="$TMP/out" sh "$CONDUCT" testorg --orient "$flag" 2>&1); rc=$?
  [ "$rc" -eq 2 ] && [ ! -e "$TMP/out" ] && [ "$(printf '%s\n' "$msg" | wc -l | tr -d ' ')" = 1 ] \
    && ok "--orient $flag: exit 2, one line, claude not started" || bad "orient $flag" "rc=$rc msg=$msg"
done

echo "conduct: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
