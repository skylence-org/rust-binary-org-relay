#!/bin/bash
# build-slot-lock.test.sh: scripts/build-slot's mkdir lock under contention,
# the dead-owner reclaim race (#23). A stub `cargo` on PATH records its argv;
# no real compile. The BUILD_SLOT_TEST_PAUSE_AFTER_READ / _AFTER_MOVE hooks
# widen build-slot's read->reclaim window so the interleaving is
# deterministic, not timing luck.
#
# Run: bash plugins/herdr-agent-org/tests/gate/build-slot-lock.test.sh
# BS_SH=dash (or bash) runs build-slot under that shell instead of sh.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
BS="$PLUGIN/scripts/build-slot"
BS_SH=${BS_SH:-sh}

TMP=$(mktemp -d)
PIDS=""
# Only the main shell cleans up: a first draft with `( ... ) &` jobs lost
# $TMP mid-suite under bash 3.2 (an EXIT trap firing in a subshell is the
# suspect, by reading), so background jobs are plain commands and the trap
# checks which shell it runs in.
MAINPID=$$
cleanup() { [ "$(sh -c 'echo $PPID')" = "$MAINPID" ] || return 0; for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup EXIT
export BUILD_SLOT_LOCK="$TMP/lock"
mkdir -p "$TMP/bin"
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
exit 0
EOF
chmod +x "$TMP/bin/cargo"
export PATH="$TMP/bin:$PATH" CARGO_LOG="$TMP/cargo.log"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
# A live holder: a lock dir whose pid file names a running process.
hold() { mkdir "$BUILD_SLOT_LOCK"; sleep 300 >/dev/null 2>&1 & HPID=$!; PIDS="$PIDS $HPID"; echo "$HPID" >"$BUILD_SLOT_LOCK/pid"; }
# The holder releases the NORMAL way: its EXIT trap removes the lock, it exits.
release() { rm -rf "$BUILD_SLOT_LOCK"; kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
runs() { grep -c '^cargo check' "$CARGO_LOG"; }

echo "--- build-slot reclaim race (#23) ----------------------------------------"
# 1. B reads holder H's pid, H releases normally, A takes the fresh slot, then
#    B sees H dead. B must not delete A's live lock, and must not run while A
#    holds it.
: >"$CARGO_LOG"
hold; H=$HPID
BUILD_SLOT_TEST_PAUSE_AFTER_READ=2 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b1.err" & B=$!
sleep 0.5
release "$H"
hold; A=$HPID
sleep 3
apid=$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null)
early=$(runs)
release "$A"
wait "$B"; RC=$?
if [ "$apid" = "$A" ] && [ "$early" = 0 ] && [ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ ! -e "$BUILD_SLOT_LOCK" ] && ! ls -d "$BUILD_SLOT_LOCK".reclaim.* >/dev/null 2>&1; then
  ok "a dead pid read before a normal release never deletes the next holder's fresh lock; the waiter runs only after that holder releases (#23)"
else
  bad "toctou" "A=$A lockpid=$apid early_runs=$early rc=$RC runs=$(runs) err=$(cat "$TMP/b1.err")"
fi

# 2. The race widened further: while B has the live lock moved aside, a third
#    caller C takes the slot. B cannot put A's lock back: it fails loudly
#    (exit 4) and never runs.
: >"$CARGO_LOG"
hold; H=$HPID
BUILD_SLOT_TEST_PAUSE_AFTER_READ=2 BUILD_SLOT_TEST_PAUSE_AFTER_MOVE=2 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b2.err" & B=$!
sleep 0.5
release "$H"
hold; A=$HPID
sleep 2.5
mkdir "$BUILD_SLOT_LOCK" 2>/dev/null; echo "c" >"$BUILD_SLOT_LOCK/pid"
wait "$B"; RC=$?
if [ $RC -eq 4 ] && [ "$(runs)" = 0 ] && grep -q 'reclaim race (#23)' "$TMP/b2.err" && grep -q 'NOT running' "$TMP/b2.err"; then
  ok "a live lock moved aside that cannot be put back: exit 4, loud, never runs (#23)"
else
  bad "restore fail" "rc=$RC runs=$(runs) err=$(cat "$TMP/b2.err")"
fi
kill "$A" 2>/dev/null; wait "$A" 2>/dev/null
rm -rf "$BUILD_SLOT_LOCK" "$BUILD_SLOT_LOCK".reclaim.*

# 3. A genuinely dead owner is still reclaimed at once, and no reclaim
#    leftover remains.
: >"$CARGO_LOG"
sh -c 'exit 0' & D=$!; wait "$D"
mkdir "$BUILD_SLOT_LOCK"; echo "$D" >"$BUILD_SLOT_LOCK/pid"
$BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b3.err"; RC=$?
[ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ ! -e "$BUILD_SLOT_LOCK" ] && ! ls -d "$BUILD_SLOT_LOCK".reclaim.* >/dev/null 2>&1 && ok "dead owner: reclaimed, the command runs, nothing left behind" || bad "dead owner" "rc=$RC runs=$(runs) err=$(cat "$TMP/b3.err")"

# 4. A lock older than BUILD_SLOT_STALE with no pid file is still reclaimed.
: >"$CARGO_LOG"
mkdir "$BUILD_SLOT_LOCK"; touch -t 202001010000 "$BUILD_SLOT_LOCK"
BUILD_SLOT_STALE=60 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b4.err"; RC=$?
[ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ ! -e "$BUILD_SLOT_LOCK" ] && ! ls -d "$BUILD_SLOT_LOCK".reclaim.* >/dev/null 2>&1 && ok "stale lock (no pid, past BUILD_SLOT_STALE): reclaimed, the command runs" || bad "stale" "rc=$RC runs=$(runs) err=$(cat "$TMP/b4.err")"

# 5. Two waiters on one normal release: exactly one holds the slot at a time
#    (each run records whether the other was inside).
: >"$CARGO_LOG"
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
if mkdir "$CARGO_LOG.inside" 2>/dev/null; then sleep 0.3; rmdir "$CARGO_LOG.inside"; echo "cargo $*" >>"$CARGO_LOG"; else echo "cargo OVERLAP" >>"$CARGO_LOG"; fi
EOF
hold; H=$HPID
$BS_SH "$BS" cargo check >/dev/null 2>/dev/null & W1=$!
$BS_SH "$BS" cargo check >/dev/null 2>/dev/null & W2=$!
sleep 1
release "$H"
wait "$W1"; r1=$?; wait "$W2"; r2=$?
[ "$r1$r2" = 00 ] && [ "$(runs)" = 2 ] && ! grep -q OVERLAP "$CARGO_LOG" && ok "two waiters, one normal release: both run, never at the same time" || bad "two waiters" "r1=$r1 r2=$r2 log=$(cat "$CARGO_LOG")"

# 6. A mkdir that does not exclude (ubuntu-26.04 CI: two waiters that woke
#    together both got exit 0 for the same path). Shim: mkdir succeeds
#    whenever the directory exists afterwards. The O_EXCL pid file still lets
#    exactly one waiter hold the slot at a time.
REALMKDIR=$(command -v mkdir)
mkdir -p "$TMP/laxbin"
cat >"$TMP/laxbin/mkdir" <<EOF
#!/bin/sh
for a; do last=\$a; done
"$REALMKDIR" "\$@" 2>/dev/null || [ -d "\$last" ]
EOF
chmod +x "$TMP/laxbin/mkdir"
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
if ( set -C; : >"$CARGO_LOG.inside" ) 2>/dev/null; then sleep 0.3; rm -f "$CARGO_LOG.inside"; echo "cargo $*" >>"$CARGO_LOG"; else echo "cargo OVERLAP" >>"$CARGO_LOG"; fi
EOF
: >"$CARGO_LOG"
hold; H=$HPID
PATH="$TMP/laxbin:$PATH" $BS_SH "$BS" cargo check >/dev/null 2>/dev/null & W1=$!
PATH="$TMP/laxbin:$PATH" $BS_SH "$BS" cargo check >/dev/null 2>/dev/null & W2=$!
sleep 1
release "$H"
wait "$W1"; r1=$?; wait "$W2"; r2=$?
[ "$r1$r2" = 00 ] && [ "$(runs)" = 2 ] && ! grep -q OVERLAP "$CARGO_LOG" && ok "a mkdir that does not exclude (ubuntu-26.04): the O_EXCL pid file still lets one waiter in at a time" || bad "lax mkdir" "r1=$r1 r2=$r2 log=$(cat "$CARGO_LOG")"

# 7. Owned-lock release (#24 m1): a holder whose lock was displaced and is now
#    another live caller's must not delete it on exit (the A/C/D cascade).
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
sleep 2
echo "cargo $*" >>"$CARGO_LOG"
EOF
: >"$CARGO_LOG"
rm -rf "$BUILD_SLOT_LOCK" "$BUILD_SLOT_LOCK".reclaim.*
$BS_SH "$BS" cargo check >/dev/null 2>/dev/null & A=$!
sleep 1
sleep 300 >/dev/null 2>&1 & C=$!; PIDS="$PIDS $C"
echo "$C" >"$BUILD_SLOT_LOCK/pid"   # C now owns the slot; A is displaced
wait "$A"; RC=$?
cpid=$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null)
[ $RC -eq 0 ] && [ -d "$BUILD_SLOT_LOCK" ] && [ "$cpid" = "$C" ] && ok "a displaced holder's exit leaves another live owner's lock in place (#24 m1)" || bad "owned release" "rc=$RC lockpid=$cpid want=$C"
kill "$C" 2>/dev/null; wait "$C" 2>/dev/null
rm -rf "$BUILD_SLOT_LOCK"
# the normal release still removes the holder's own lock
: >"$CARGO_LOG"
$BS_SH "$BS" cargo check >/dev/null 2>/dev/null; RC=$?
[ $RC -eq 0 ] && [ ! -e "$BUILD_SLOT_LOCK" ] && ok "a holder still removes its own lock on exit" || bad "own release" "rc=$RC"

# 8. Pid-less wedge (#24 m2): a pid-less dir nobody holds, older than the
#    grace, is reclaimed as dead and the call runs.
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
EOF
: >"$CARGO_LOG"
mkdir "$BUILD_SLOT_LOCK"
BUILD_SLOT_PIDLESS_GRACE=2 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b8.err"; RC=$?
[ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ ! -e "$BUILD_SLOT_LOCK" ] && ! ls -d "$BUILD_SLOT_LOCK".reclaim.* >/dev/null 2>&1 && ok "a pid-less lock older than BUILD_SLOT_PIDLESS_GRACE is reclaimed and the command runs (#24 m2)" || bad "pidless wedge" "rc=$RC runs=$(runs) err=$(cat "$TMP/b8.err")"

# 9. A fresh pid-less dir inside the grace is waited on, not reclaimed (its
#    owner may be between mkdir and the pid write).
: >"$CARGO_LOG"
mkdir "$BUILD_SLOT_LOCK"
BUILD_SLOT_PIDLESS_GRACE=300 $BS_SH "$BS" cargo check >/dev/null 2>/dev/null & B=$!
PIDS="$PIDS $B"
sleep 2
early=$(runs)
[ "$early" = 0 ] && [ -d "$BUILD_SLOT_LOCK" ] && [ ! -e "$BUILD_SLOT_LOCK/pid" ] && ok "a pid-less lock younger than the grace is waited on, not reclaimed (#24 m2)" || bad "pidless fresh" "runs=$early"
kill "$B" 2>/dev/null; wait "$B" 2>/dev/null
rm -rf "$BUILD_SLOT_LOCK"

# 10. #26 guard: the lock dir is removed, then replaced by a foreign lock, in
#     the window after the pid write. The displaced holder must exit 4, never
#     run, and never delete the foreign lock.
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
exit 0
EOF
: >"$CARGO_LOG"
rm -rf "$BUILD_SLOT_LOCK"
BUILD_SLOT_TEST_PAUSE_AFTER_PIDWRITE=2 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b10.err" & B=$!
sleep 0.8
rm -rf "$BUILD_SLOT_LOCK"
mkdir "$BUILD_SLOT_LOCK"; echo "foreign" >"$BUILD_SLOT_LOCK/pid"
wait "$B"; RC=$?
if [ $RC -eq 4 ] && [ "$(runs)" = 0 ] && [ "$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null)" = foreign ] && grep -q 'displaced' "$TMP/b10.err"; then
  ok "lock displaced after the pid write: exit 4, never runs, the foreign lock is left alone (#26)"
else
  bad "pid guard" "rc=$RC runs=$(runs) pid=$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null) err=$(cat "$TMP/b10.err")"
fi
rm -rf "$BUILD_SLOT_LOCK"

# 11. #26 INT/TERM release: a holder killed with TERM / INT releases its own
#     lock (stub cargo sleeps, so the signal lands while the holder runs).
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
sleep 2
EOF
for SIG in TERM INT; do
  : >"$CARGO_LOG"
  rm -rf "$BUILD_SLOT_LOCK"
  $BS_SH "$BS" cargo check >/dev/null 2>/dev/null & B=$!
  PIDS="$PIDS $B"
  sleep 0.8
  held=$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null)
  kill -$SIG "$B" 2>/dev/null
  wait "$B" 2>/dev/null
  if [ "$held" = "$B" ] && [ ! -e "$BUILD_SLOT_LOCK" ]; then
    ok "a holder killed with $SIG releases its own lock (#26)"
  else
    bad "$SIG release" "held=$held B=$B lock_left=$([ -e "$BUILD_SLOT_LOCK" ] && echo yes || echo no)"
  fi
done
rm -rf "$BUILD_SLOT_LOCK"

# 12. #26 put-back: a pid-less lock past the grace (`reclaim dead ""`) is moved
#     aside; a live pid appears in it during the move. It must be put back, not
#     deleted; the waiter holds off while that holder lives, then runs.
cat >"$TMP/bin/cargo" <<'EOF'
#!/bin/sh
echo "cargo $*" >>"$CARGO_LOG"
exit 0
EOF
: >"$CARGO_LOG"
rm -rf "$BUILD_SLOT_LOCK" "$BUILD_SLOT_LOCK".reclaim.*
mkdir "$BUILD_SLOT_LOCK"; touch -t 202001010000 "$BUILD_SLOT_LOCK"
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
BUILD_SLOT_TEST_PAUSE_AFTER_MOVE=2 $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b12.err" & B=$!
sleep 0.8
echo "$LIVE" >"$BUILD_SLOT_LOCK.reclaim.$B/pid"
sleep 3
back=$(cat "$BUILD_SLOT_LOCK/pid" 2>/dev/null)
early=$(runs)
rm -rf "$BUILD_SLOT_LOCK"; kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
wait "$B"; RC=$?
if [ "$back" = "$LIVE" ] && [ "$early" = 0 ] && [ $RC -eq 0 ] && [ "$(runs)" = 1 ]; then
  ok "reclaim dead \"\" of a lock that gained a live pid during the move: put back, waiter holds off, runs after release (#26)"
else
  bad "put back" "back=$back live=$LIVE early=$early rc=$RC runs=$(runs) err=$(cat "$TMP/b12.err")"
fi
echo "--- build-slot arrival order, holders of another user -------------------"
# 13. Three callers queue behind a holder two seconds apart. The holder
#     releases between the second caller's poll and the third's, so without a
#     queue the third (last to arrive, first to poll) runs first.
Q="$TMP/fifo"; mkdir "$Q"; : >"$CARGO_LOG"
mkdir "$Q/lock"; sleep 300 >/dev/null 2>&1 & FH=$!; PIDS="$PIDS $FH"; echo "$FH" >"$Q/lock/pid"
BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check --w1 >/dev/null 2>&1 & W1=$!
sleep 2
BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check --w2 >/dev/null 2>&1 & W2=$!
sleep 2
BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check --w3 >/dev/null 2>&1 & W3=$!
sleep 4
rm -rf "$Q/lock"; kill "$FH" 2>/dev/null; wait "$FH" 2>/dev/null
wait "$W1" "$W2" "$W3"
order=$(sed -n 's/^cargo check --//p' "$CARGO_LOG" | tr '\n' ' ')
if [ "$order" = "w1 w2 w3 " ] && [ -z "$(ls "$Q/lock.queue" 2>/dev/null)" ]; then
  ok "three callers behind a holder run in arrival order and leave no ticket"
else
  bad "arrival order" "order=$order queue=$(ls "$Q/lock.queue" 2>/dev/null | tr '\n' ' ')"
fi

# 14. A ticket nobody touches (its caller was killed) does not hold the queue.
Q="$TMP/stale"; mkdir -p "$Q/lock.queue"; : >"$CARGO_LOG"
: >"$Q/lock.queue/1000000000.1"; touch -t 200001010000 "$Q/lock.queue/1000000000.1"
s=$SECONDS
BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b14.err"; RC=$?
if [ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ $((SECONDS - s)) -lt 4 ] && [ ! -e "$Q/lock.queue/1000000000.1" ]; then
  ok "a stale ticket is skipped and removed, the caller runs at once"
else
  bad "stale ticket" "rc=$RC runs=$(runs) secs=$((SECONDS - s)) err=$(cat "$TMP/b14.err")"
fi

# 15. A fresh earlier ticket is waited for, until it goes stale.
Q="$TMP/fresh"; mkdir -p "$Q/lock.queue"; : >"$CARGO_LOG"; : >"$Q/lock.queue/1000000000.1"
BUILD_SLOT_TICKET_TTL=3 BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b15.err" & W=$!
sleep 2; early=$(runs)
wait "$W"; RC=$?
if [ "$early" = 0 ] && [ $RC -eq 0 ] && [ "$(runs)" = 1 ]; then
  ok "a caller waits behind a fresh earlier ticket and runs once that ticket is stale"
else
  bad "fresh ticket" "early=$early rc=$RC runs=$(runs) err=$(cat "$TMP/b15.err")"
fi

# 16. No writable queue dir: no ordering, the lock works as before.
: >"$CARGO_LOG"
BUILD_SLOT_QUEUE=/dev/null/queue BUILD_SLOT_LOCK="$TMP/noq" $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b16.err"; RC=$?
if [ $RC -eq 0 ] && [ "$(runs)" = 1 ] && [ ! -e "$TMP/noq" ]; then
  ok "without a queue dir the caller still takes and releases the slot"
else
  bad "no queue" "rc=$RC runs=$(runs) err=$(cat "$TMP/b16.err")"
fi

# 17. A holder this user may not signal is alive, not dead: pid 1 stands in for
#     a build of another user (kill -0 on it fails with EPERM unless root).
Q="$TMP/foreign"; mkdir -p "$Q/lock"; echo 1 >"$Q/lock/pid"; : >"$CARGO_LOG"
BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b17.err" & W=$!
sleep 2
held=$(cat "$Q/lock/pid" 2>/dev/null); early=$(runs)
rm -rf "$Q/lock"; wait "$W"; RC=$?
if [ "$held" = 1 ] && [ "$early" = 0 ] && [ $RC -eq 0 ] && [ "$(runs)" = 1 ]; then
  ok "a live holder of another user keeps the slot until it releases"
else
  bad "foreign holder" "held=$held early=$early rc=$RC runs=$(runs) err=$(cat "$TMP/b17.err")"
fi

# 18. A dead lock this user cannot move (sticky /tmp, lock dir of another user;
#     a read-only parent dir stands in) is waited on, not spun on: mv is tried
#     once per poll. As root the parent dir does not bind and the reclaim works.
Q="$TMP/ro"; mkdir -p "$Q/d/lock"; : >"$CARGO_LOG"; : >"$Q/mv.log"
sleep 0 & DP=$!; wait "$DP"; echo "$DP" >"$Q/d/lock/pid"
printf '#!/bin/sh\necho mv >>"$MV_LOG"\nexec /bin/mv "$@"\n' >"$TMP/bin/mv"; chmod +x "$TMP/bin/mv"
chmod 555 "$Q/d"
MV_LOG="$Q/mv.log" BUILD_SLOT_QUEUE="$Q/queue" BUILD_SLOT_LOCK="$Q/d/lock" $BS_SH "$BS" cargo check >/dev/null 2>"$TMP/b18.err" & W=$!
sleep 3
moves=$(grep -c mv "$Q/mv.log")
chmod 755 "$Q/d"; rm -rf "$Q/d/lock"; wait "$W"; RC=$?
rm -f "$TMP/bin/mv"
if [ "$moves" -le 2 ] && [ $RC -eq 0 ] && [ "$(runs)" = 1 ] && { [ "$(id -u)" = 0 ] || grep -q 'cannot reclaim' "$TMP/b18.err"; }; then
  ok "a dead lock that cannot be moved is polled, not spun on, and says who can clear it"
else
  bad "no spin" "moves=$moves rc=$RC runs=$(runs) err=$(cat "$TMP/b18.err")"
fi
# 19. Three callers arrive together at a lock whose holder died. Only the first
#     in the queue reclaims it; all three run, one at a time, none exits 4.
Q="$TMP/dead"; mkdir -p "$Q/lock"; : >"$Q/over.log"; : >"$Q/ran.log"
sleep 0 & DP=$!; wait "$DP"; echo "$DP" >"$Q/lock/pid"
JOB='mkdir "$Q/busy" 2>/dev/null || echo overlap >>"$Q/over.log"; echo ran >>"$Q/ran.log"; sleep 1; rmdir "$Q/busy"'
Q="$Q" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" sh -c "$JOB" >/dev/null 2>"$TMP/b19a.err" & D1=$!
Q="$Q" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" sh -c "$JOB" >/dev/null 2>"$TMP/b19b.err" & D2=$!
Q="$Q" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" sh -c "$JOB" >/dev/null 2>"$TMP/b19c.err" & D3=$!
wait "$D1"; r1=$?; wait "$D2"; r2=$?; wait "$D3"; r3=$?
if [ "$r1$r2$r3" = 000 ] && [ "$(grep -c ran "$Q/ran.log")" = 3 ] && [ ! -s "$Q/over.log" ] && [ ! -e "$Q/lock" ] && ! ls -d "$Q/lock".reclaim.* >/dev/null 2>&1; then
  ok "three callers at a dead lock: one reclaims, all run one at a time"
else
  bad "dead lock, three callers" "rc=$r1$r2$r3 ran=$(grep -c ran "$Q/ran.log") overlap=$(grep -c overlap "$Q/over.log") err=$(cat "$TMP/b19a.err" "$TMP/b19b.err" "$TMP/b19c.err")"
fi
echo
echo "build-slot lock: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
