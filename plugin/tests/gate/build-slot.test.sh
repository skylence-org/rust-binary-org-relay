#!/bin/bash
# build-slot.test.sh: scripts/build-slot's lock and the --worker-check mode of
# the L7 amendment proposal (0.1.11). A stub `cargo` on PATH records its argv;
# no real compile, no network.
#
# Run: bash plugins/herdr-agent-org/tests/gate/build-slot.test.sh
# BS_SH=dash (or bash) runs build-slot under that shell instead of sh.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
BS="$PLUGIN/scripts/build-slot"
BS_SH=${BS_SH:-sh}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export BUILD_SLOT_LOCK="$TMP/lock" BUILD_SLOT_MARKERS="$TMP/markers"
mkdir -p "$BUILD_SLOT_MARKERS" "$TMP/bin"
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
[ -d "$BUILD_SLOT_LOCK" ] && echo "lock-held" >>"$CARGO_LOG"
exit "${CARGO_RC:-0}"
EOF
chmod +x "$TMP/bin/cargo"
export PATH="$TMP/bin:$PATH" CARGO_LOG="$TMP/cargo.log"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
bs() { : >"$CARGO_LOG"; OUT=$($BS_SH "$BS" "$@" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err"); }

echo "--- build-slot (gate path unchanged) ------------------------------------"
bs cargo clippy --all-targets -- -D warnings
[ $RC -eq 0 ] && grep -q '^cargo clippy --all-targets -- -D warnings$' "$CARGO_LOG" && grep -q lock-held "$CARGO_LOG" && [ ! -e "$BUILD_SLOT_LOCK" ] && ok "gate run: command ran under the lock, lock released" || bad "gate run" "rc=$RC err=$ERR log=$(cat "$CARGO_LOG")"
CARGO_RC=7 bs cargo test
[ $RC -eq 7 ] && ok "gate run: the command's exit code is build-slot's" || bad "gate rc" "rc=$RC"
bs cargo nextest run
[ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && ok "nextest still refused" || bad "nextest" "rc=$RC"

echo "--- --worker-check (L7 amendment proposal) ------------------------------"
bs --worker-check --lane i55-x cargo check --all-targets
[ $RC -eq 0 ] && grep -q '^cargo check --all-targets$' "$CARGO_LOG" && grep -q lock-held "$CARGO_LOG" && [ -s "$BUILD_SLOT_MARKERS/skylence-build-worker-i55-x-r1" ] && ok "cargo check: ran under the shared lock, round-1 marker written" || bad "worker check" "rc=$RC err=$ERR"
bs --worker-check --lane i55-x cargo clippy --all-targets -- -D warnings
[ $RC -eq 3 ] && [ ! -s "$CARGO_LOG" ] && printf '%s' "$ERR" | grep -q 'already ran its one' && ok "second check, same lane and round: refused (exit 3), nothing ran" || bad "once" "rc=$RC err=$ERR"
bs --worker-check --lane i55-x --round 2 cargo clippy --all-targets -- -D warnings
[ $RC -eq 0 ] && grep -q '^cargo clippy' "$CARGO_LOG" && ok "a bounce round (--round 2) gets its own one check" || bad "round 2" "rc=$RC err=$ERR"
# #37: --bounce N is dispatch-worker's N, so a first bounce is accepted after the original pass.
bs --worker-check --lane i59-b cargo check --all-targets; r0=$RC
bs --worker-check --lane i59-b --bounce 1 cargo check --all-targets
[ $r0 -eq 0 ] && [ $RC -eq 0 ] && grep -q '^cargo check' "$CARGO_LOG" && [ -s "$BUILD_SLOT_MARKERS/skylence-build-worker-i59-b-r2" ] && ok "--bounce 1 after the original check: accepted, spends the round-2 marker" || bad "bounce 1" "r0=$r0 rc=$RC err=$ERR"
bs --worker-check --lane i59-b --bounce 1 cargo check --all-targets
[ $RC -eq 3 ] && [ ! -s "$CARGO_LOG" ] && ok "--bounce 1 a second time: refused (exit 3), nothing ran" || bad "bounce twice" "rc=$RC err=$ERR"
bs --worker-check --lane i60-b --round 2 cargo check; r0=$RC
bs --worker-check --lane i60-b --bounce 1 cargo check
[ $r0 -eq 0 ] && [ $RC -eq 3 ] && [ ! -s "$CARGO_LOG" ] && ok "--bounce 1 after --round 2: the same marker, refused (exit 3)" || bad "bounce is round+1" "r0=$r0 rc=$RC err=$ERR"
bs --worker-check --lane i61-b --bounce 4 cargo check
[ $RC -eq 0 ] && [ -s "$BUILD_SLOT_MARKERS/skylence-build-worker-i61-b-r5" ] && ok "--bounce 4 (the escalation): accepted" || bad "bounce 4" "rc=$RC err=$ERR"
for order in "--bounce 1 --round 2" "--round 2 --bounce 1"; do
  # shellcheck disable=SC2086
  bs --worker-check --lane i62-b $order cargo check
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && printf '%s' "$ERR" | grep -q -- '--bounce.*--round' && ok "$order: refused (exit 2)" || bad "$order" "rc=$RC err=$ERR"
done
for n in 0 5 x ""; do
  bs --worker-check --lane i62-b --bounce "$n" cargo check
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && printf '%s' "$ERR" | grep -q -- '--bounce takes' && ok "--bounce '$n': refused (exit 2)" || bad "bounce '$n'" "rc=$RC err=$ERR"
done
bs --worker-check --lane i62-b --round "" cargo check
[ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && ok "an empty --round is still refused, not read as round 1" || bad "empty round" "rc=$RC err=$ERR"
for cmd in "cargo test" "cargo build" "cargo run" "cargo check --all-targets test" "make check"; do
  # shellcheck disable=SC2086
  bs --worker-check --lane i56-y $cmd
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && [ ! -e "$BUILD_SLOT_MARKERS/skylence-build-worker-i56-y-r1" ] && ok "refused (exit 2, no marker spent): $cmd" || bad "refuse $cmd" "rc=$RC err=$ERR"
done
bs --worker-check cargo check
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--lane' && ok "--worker-check without --lane: refused" || bad "no lane" "rc=$RC err=$ERR"
mkdir "$BUILD_SLOT_LOCK"; sleep 300 & held=$!; echo "$held" >"$BUILD_SLOT_LOCK/pid"
( $BS_SH "$BS" --worker-check --lane i57-z cargo check >/dev/null 2>"$TMP/wait.err" ) & w=$!
sleep 1
waiting=0; grep -q 'waiting for' "$TMP/wait.err" && waiting=1
nomark=0; [ ! -e "$BUILD_SLOT_MARKERS/skylence-build-worker-i57-z-r1" ] && nomark=1
kill "$held" 2>/dev/null; wait "$held" 2>/dev/null
wait "$w"; RC=$?
[ "$waiting" = 1 ] && [ "$nomark" = 1 ] && [ $RC -eq 0 ] && [ -e "$BUILD_SLOT_MARKERS/skylence-build-worker-i57-z-r1" ] && ok "a held slot: the worker check waits on the same lock, spends its marker only once it holds it" || bad "serialize" "waiting=$waiting nomark=$nomark rc=$RC err=$(cat "$TMP/wait.err")"
# Review M4: two checks for the same lane and round queue on a held slot
# together; only the first to hold the lock runs, the other is refused. The
# holder releases the NORMAL way (its EXIT trap removes the lock dir, emulated
# here) and stays alive: a SIGKILLed holder sends both waiters through the
# dead-owner reclaim, a pre-existing race where one can rm -rf the other's
# fresh lock (CI ubuntu and macos, 2026-11-30), filed separately.
: >"$CARGO_LOG"
mkdir "$BUILD_SLOT_LOCK"; sleep 300 & held=$!; echo "$held" >"$BUILD_SLOT_LOCK/pid"
( $BS_SH "$BS" --worker-check --lane i58-c cargo check >/dev/null 2>"$TMP/c1.err" ) & c1=$!
( $BS_SH "$BS" --worker-check --lane i58-c cargo check >/dev/null 2>"$TMP/c2.err" ) & c2=$!
sleep 1
rm -rf "$BUILD_SLOT_LOCK"; sleep 1; kill "$held" 2>/dev/null; wait "$held" 2>/dev/null
wait "$c1"; r1=$?; wait "$c2"; r2=$?
runs=$(grep -c '^cargo check' "$CARGO_LOG")
{ [ "$r1$r2" = 03 ] || [ "$r1$r2" = 30 ]; } && [ "$runs" = 1 ] && grep -q 'while this call waited' "$TMP/c1.err" "$TMP/c2.err" && ok "two concurrent checks, same lane and round: one runs, the other is refused after the wait (exit 3)" || bad "concurrent" "r1=$r1 r2=$r2 runs=$runs err=$(cat "$TMP/c1.err" "$TMP/c2.err")"

# --help is an option, not a command to queue for the slot with.
out=$($BS_SH "$BS" --help 2>&1); RC=$?
[ $RC -eq 0 ] && printf '%s' "$out" | grep -q '^usage: build-slot.*--quick' && [ ! -e "$BUILD_SLOT_LOCK" ] && ok "--help prints the usage and takes no slot" || bad "help" "rc=$RC out=$out"

# --priority (marketplace #21): a reason is required and nothing is queued when
# it is missing or wrong; a lane check is never a priority build.
export BUILD_SLOT_QUEUE="$TMP/argq"
refused() { # LABEL ARGS...
  label=$1; shift; bs "$@"
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && [ ! -e "$BUILD_SLOT_QUEUE" ] && printf '%s' "$ERR" | grep -q '^build-slot: --priority' && ok "refused (exit 2, nothing queued): $label" || bad "refuse $label" "rc=$RC err=$ERR"
}
refused "no value" --priority
refused "empty value" --priority '' cargo check
refused "a space" --priority 'a b' cargo check
refused "a path" --priority ../x cargo check
refused "a second line" --priority $'a\n../x' cargo check
refused "--priority before --worker-check" --priority x --worker-check --lane i59-p cargo check
refused "--priority after --worker-check" --worker-check --lane i59-p --priority x cargo check
# --quick goes with neither of them.
notquick() { # ARGS...
  bs "$@"
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && [ ! -e "$BUILD_SLOT_QUEUE" ] && [ ! -e "$BUILD_SLOT_MARKERS/skylence-build-worker-i60-q-r1" ] && printf '%s' "$ERR" | grep -q '^build-slot: --quick is not for' && ok "refused (exit 2, nothing queued): $*" || bad "refuse $*" "rc=$RC err=$ERR"
}
notquick --quick --priority x cargo check
notquick --priority x --quick cargo check
notquick --quick --worker-check --lane i60-q cargo check
notquick --worker-check --lane i60-q --quick cargo check
# The two settings of --quick are numbers of seconds.
notnumber() { # NAME VALUE
  export "$1=$2"; bs --quick cargo check; unset "$1"
  [ $RC -eq 2 ] && [ ! -s "$CARGO_LOG" ] && [ ! -e "$BUILD_SLOT_QUEUE" ] && printf '%s' "$ERR" | grep -q "^build-slot: $1 " && ok "refused (exit 2, nothing queued): $1='$2'" || bad "refuse $1=$2" "rc=$RC err=$ERR"
}
for v in abc 1h -1 '1 2' 0900 86401 99999999999999999999; do notnumber BUILD_SLOT_QUICK_HEAD "$v"; done
for v in abc 1h -1 099; do notnumber BUILD_SLOT_QUICK_CAP "$v"; done
unset BUILD_SLOT_QUEUE
BUILD_SLOT_QUICK_HEAD=86400 BUILD_SLOT_QUICK_CAP=0 bs --quick cargo check
[ $RC -eq 0 ] && grep -q '^cargo check$' "$CARGO_LOG" && ok "BUILD_SLOT_QUICK_HEAD=86400 and BUILD_SLOT_QUICK_CAP=0 are accepted" || bad "limits" "rc=$RC err=$ERR"
CARGO_RC=7 bs --quick cargo check
[ $RC -eq 7 ] && grep -q '^cargo check$' "$CARGO_LOG" && grep -q lock-held "$CARGO_LOG" && [ ! -e "$BUILD_SLOT_LOCK" ] && [ -z "$ERR" ] && ok "--quick: the command runs under the lock, its exit code is build-slot's" || bad "quick run" "rc=$RC err=$ERR"
bs --priority release-0.7.1 cargo build --release
[ $RC -eq 0 ] && grep -q '^cargo build --release$' "$CARGO_LOG" && grep -q lock-held "$CARGO_LOG" && printf '%s' "$ERR" | grep -q 'priority.*release-0\.7\.1' && ok "--priority with a reason: the command runs under the lock, one line says why" || bad "priority run" "rc=$RC err=$ERR"
echo
echo "build-slot: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
