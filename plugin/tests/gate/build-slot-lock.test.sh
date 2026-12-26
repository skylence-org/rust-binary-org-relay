#!/bin/bash
# build-slot-lock.test.sh: scripts/build-slot's mkdir lock under contention,
# the dead-owner reclaim race (#23). A stub `cargo` on PATH records its argv;
# no real compile. The BUILD_SLOT_TEST_PAUSE_AFTER_READ / _AFTER_MOVE hooks
# widen build-slot's read->reclaim window so the interleaving is
# deterministic, not timing luck.
#
# Run: bash plugins/herdr-agent-org/tests/gate/build-slot-lock.test.sh
# BS_SH=dash (or bash) runs build-slot under that shell instead of sh.
# BS_OLD=<path> is the older build-slot that queues beside a --quick call (66).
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
export BUILD_SLOT_LOCK="$TMP/lock" BUILD_SLOT_MARKERS="$TMP/markers"
unset GITHUB_ACTIONS   # CI sets it; the cases about a GitHub job (37 on) set it themselves
mkdir -p "$TMP/bin" "$BUILD_SLOT_MARKERS"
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
echo "--- build-slot dead lock that only a later caller can clear (#48) -------"
# A caller of another user cannot move a dead lock out of sticky /tmp. An mv
# that fails, on that caller's own PATH, stands in for the second account.
mkdir -p "$TMP/nomv" "$TMP/okmv" "$TMP/count"
printf '#!/bin/sh\necho "$PPID" >>"$Q/nomv.log"\nexit 1\n' >"$TMP/nomv/mv"
printf '#!/bin/sh\necho "$PPID" >>"$Q/okmv.log"\nexec /bin/mv "$@"\n' >"$TMP/okmv/mv"
printf '#!/bin/sh\necho "$PPID" >>"$Q/pass.log"\nexec %s "$@"\n' "$(command -v touch)" >"$TMP/count/touch"
chmod +x "$TMP/nomv/mv" "$TMP/okmv/mv" "$TMP/count/touch"
BLOCKED="$TMP/nomv:$TMP/count:$PATH"; ABLE="$TMP/okmv:$TMP/count:$PATH"
NOTE='mkdir "$Q/busy" 2>/dev/null || echo overlap >>"$Q/over.log"; echo "$ME" >>"$Q/ran.log"; sleep "${HOLD:-1}"; rmdir "$Q/busy"'
# A lock whose holder is dead (or $2), in its own dir $Q.
scene() {
  Q="$TMP/$1"; mkdir -p "$Q/lock"
  if [ $# -gt 1 ]; then DP=$2; else sleep 0 & DP=$!; wait "$DP"; fi
  echo "$DP" >"$Q/lock/pid"
  for f in over ran nomv okmv pass; do : >"$Q/$f.log"; done
}
# TTL above the 5 s poll: below it a waiting caller's own ticket goes stale.
call() { # NAME PATH [build-slot options]; the pid lands in CPID
  me=$1 path=$2; shift 2
  Q="$Q" ME="$me" PATH="$path" BUILD_SLOT_TICKET_TTL="${TTL:-8}" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" "$@" sh -c "$NOTE" >/dev/null 2>"$Q/$me.err" & CPID=$!
  PIDS="$PIDS $CPID"
  sleep 1.1   # tickets are named by the second
}
# Seconds until the dead lock is gone or replaced, at most $1.
cleared() { s=$SECONDS; while [ "$(cat "$Q/lock/pid" 2>/dev/null)" = "$DP" ] && [ $((SECONDS - s)) -lt "$1" ]; do sleep 0.2; done; SECS=$((SECONDS - s)); [ "$(cat "$Q/lock/pid" 2>/dev/null)" != "$DP" ]; }
ran() { tr '\n' ' ' <"$Q/ran.log"; }
left() { ls -d "$Q/lock" "$Q/lock".reclaim.* "$Q/lock".claim.* "$Q/lock.queue"/* 2>/dev/null | tr '\n' ' '; }

# 20. The first caller cannot move the dead lock, the second can. The second
#     clears it within the ticket TTL plus two polls and both run.
scene blocked1
call first "$BLOCKED"; P1=$CPID
call second "$ABLE"; P2=$CPID
cleared 18; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"   # red: let them go
wait "$P1"; r1=$?; wait "$P2"; r2=$?
if [ "$c$r1$r2" = 000 ] && [ "$(ran)" = "first second " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ] && grep -q 'cannot reclaim' "$Q/first.err"; then
  ok "a dead lock the first caller cannot move is cleared by the second; both run, in arrival order (#48)"
else
  bad "blocked first caller" "cleared=$c after $SECS s rc=$r1$r2 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log") left=$(left) err=$(cat "$Q/first.err" "$Q/second.err")"
fi

# 21. Three callers that cannot move it, then two that can: the bound is the
#     same, nobody exits 4, and arrival order holds once the lock is gone.
scene blocked3
call b1 "$BLOCKED"; P1=$CPID; call b2 "$BLOCKED"; P2=$CPID; call b3 "$BLOCKED"; P3=$CPID
call a1 "$ABLE"; P4=$CPID; call a2 "$ABLE"; P5=$CPID
cleared 18; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"
rcs=""; for p in $P1 $P2 $P3 $P4 $P5; do wait "$p"; rcs="$rcs$?"; done
if [ "$c$rcs" = 000000 ] && [ "$(ran)" = "b1 b2 b3 a1 a2 " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "three blocked callers ahead of two that can clear the lock: same bound, arrival order, one at a time (#48)"
else
  bad "three blocked callers" "cleared=$c after $SECS s rc=$rcs ran=$(ran) overlap=$(grep -c overlap "$Q/over.log") left=$(left)"
fi

# 22. Nobody can clear it: the blocked callers poll, they do not spin. Each
#     pass of the loop touches the ticket once.
scene blockedonly
call b1 "$BLOCKED"; P1=$CPID; call b2 "$BLOCKED"; P2=$CPID
sleep 11
n1=$(grep -c "^$P1\$" "$Q/pass.log"); n2=$(grep -c "^$P2\$" "$Q/pass.log"); m=$(grep -c . "$Q/nomv.log")
early=$(ran); rm -rf "$Q/lock"
wait "$P1"; r1=$?; wait "$P2"; r2=$?
if [ "$n1" -ge 2 ] && [ "$n1" -le 6 ] && [ "$n2" -ge 2 ] && [ "$n2" -le 6 ] && [ "$m" -ge 2 ] && [ "$m" -le 8 ] && [ -z "$early" ] && [ "$r1$r2" = 00 ] && [ "$(ran)" = "b1 b2 " ] && [ ! -s "$Q/over.log" ]; then
  ok "blocked callers sleep between polls and run in arrival order once the lock is removed (#48)"
else
  bad "blocked, no spin" "passes=$n1,$n2 mv=$m early=$early rc=$r1$r2 ran=$(ran)"
fi

# 23. A LIVE lock of another user (pid 1) is never moved, by a caller that
#     could move it or one that could not, first in the queue or behind.
scene live 1
call a1 "$ABLE"; P1=$CPID; call b1 "$BLOCKED"; P2=$CPID; call a2 "$ABLE"; P3=$CPID
sleep 9
held=$(cat "$Q/lock/pid" 2>/dev/null); moves=$(cat "$Q/nomv.log" "$Q/okmv.log" | grep -c .); passes=$(grep -c . "$Q/pass.log"); early=$(ran)
rm -rf "$Q/lock"
wait "$P1"; r1=$?; wait "$P2"; r2=$?; wait "$P3"; r3=$?
if [ "$held" = 1 ] && [ "$moves" = 0 ] && [ "$passes" -le 15 ] && [ -z "$early" ] && [ "$r1$r2$r3" = 000 ] && [ "$(ran)" = "a1 b1 a2 " ] && [ ! -s "$Q/over.log" ]; then
  ok "a live lock is never moved aside or spun on, by the first caller or a queued one (#48)"
else
  bad "live lock" "held=$held moves=$moves passes=$passes early=$early rc=$r1$r2$r3 ran=$(ran)"
fi

# 24. A caller killed between judging a dead lock and moving it leaves its
#     claim behind. The next caller waits for that claim to age, then clears
#     the lock and the claim.
scene killed
Q="$Q" BUILD_SLOT_TEST_PAUSE_AFTER_READ=4 BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" true >/dev/null 2>&1 & K=$!
sleep 1
claimed=$(ls -d "$Q/lock".claim.* 2>/dev/null | grep -c .)
kill -9 "$K"; wait "$K" 2>/dev/null
Q="$Q" ME=next BUILD_SLOT_TICKET_TTL=3 BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" sh -c "$NOTE" >/dev/null 2>"$Q/next.err" & N=$!
PIDS="$PIDS $N"
cleared 15; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"
wait "$N"; RC=$?
if [ "$claimed$c" = 10 ] && [ $RC -eq 0 ] && [ "$(ran)" = "next " ] && [ -z "$(left)" ]; then
  ok "a caller killed while it reclaims does not block the next one (#48)"
else
  bad "killed reclaimer" "claimed=$claimed cleared=$c rc=$RC ran=$(ran) left=$(left) err=$(cat "$Q/next.err")"
fi

# 25. The first caller judged the lock dead and is slow to move it. A queued
#     caller that could move it too keeps off: one mv, by the first (#23).
scene slow
export BUILD_SLOT_TEST_PAUSE_AFTER_READ=8
TTL=20
call slow "$ABLE"; P1=$CPID
unset BUILD_SLOT_TEST_PAUSE_AFTER_READ
call next "$ABLE"; P2=$CPID
unset TTL
wait "$P1"; r1=$?; wait "$P2"; r2=$?
if [ "$(cat "$Q/okmv.log")" = "$P1" ] && [ "$r1$r2" = 00 ] && [ "$(ran)" = "slow next " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "two callers that can clear a dead lock never both move it (#23, #48)"
else
  bad "slow reclaimer" "mv by=$(tr '\n' ' ' <"$Q/okmv.log")want=$P1 rc=$r1$r2 ran=$(ran) left=$(left)"
fi

# 26. A caller was killed holding the claim. "late" judges that claim aged, but
#     its rm lands only after "held" removed the claim, took a fresh one and
#     read the dead pid. "late" then clears the lock and builds. "held" lost
#     its claim, so it must not move the live lock of "late" aside: "third"
#     would take the slot and two builds would run.
scene ageout
mkdir -p "$TMP/slowrm"
# Both stubs wait for the event, not for a time: with fixed sleeps the margin
# was under 1 s, and on a busy box "held" cleared the lock itself (#50).
printf '#!/bin/sh\nn=0\ncase "$*" in *.claim.*) mkdir "$Q/rmonce" 2>/dev/null && until [ -d "$Q/psonce" ] || [ $n -ge 150 ]; do sleep 0.2; n=$((n + 1)); done ;; esac\nexec /bin/rm "$@"\n' >"$TMP/slowrm/rm"
chmod +x "$TMP/slowrm/rm"
# "held" stops, once, after it took the fresh claim and read the pid, until
# "late" holds the slot.
mkdir -p "$TMP/slowps"
printf '#!/bin/sh\nn=0\n[ -n "$(find "$Q"/lock.claim.* -mtime -1 2>/dev/null)" ] && mkdir "$Q/psonce" 2>/dev/null && until [ -s "$Q/ran.log" ] || [ $n -ge 150 ]; do sleep 0.2; n=$((n + 1)); done\nexec %s "$@"\n' "$(command -v ps)" >"$TMP/slowps/ps"
chmod +x "$TMP/slowps/ps"
: >"$Q/lock.claim.$(id -u)"; touch -t 200001010000 "$Q/lock.claim.$(id -u)"
export HOLD=14
call late "$TMP/slowrm:$ABLE"; P1=$CPID
unset HOLD
export BUILD_SLOT_TEST_PAUSE_AFTER_MOVE=7
call held "$TMP/slowps:$ABLE"; P2=$CPID
unset BUILD_SLOT_TEST_PAUSE_AFTER_MOVE
# "third" comes only now: earlier, it could take the fresh claim itself.
n=0; until [ -d "$Q/psonce" ] || [ $n -ge 150 ]; do sleep 0.2; n=$((n + 1)); done
call third "$ABLE"; P3=$CPID
cleared 40; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"
wait "$P1"; r1=$?; wait "$P2"; r2=$?; wait "$P3"; r3=$?
if [ "$(cat "$Q/okmv.log")" = "$P1" ] && [ "$c$r1$r2$r3" = 0000 ] && [ -d "$Q/psonce" ] && [ "$(sort "$Q/ran.log" | tr '\n' ' ')" = "held late third " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "a caller whose claim was removed does not move the lock: no two builds at once (#48)"
else
  bad "claim removed under its holder" "mv by=$(tr '\n' ' ' <"$Q/okmv.log")want=$P1 cleared=$c rc=$r1$r2$r3 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log") left=$(left) err=$(cat "$Q/late.err" "$Q/held.err" "$Q/third.err")"
fi

# 27. A ps that fails to run says nothing about the holder: callers keep off a
#     live lock. Once that holder is dead, a caller with a working ps clears it.
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene nops "$LIVE"
mkdir -p "$TMP/nops"; printf '#!/bin/sh\nexit 1\n' >"$TMP/nops/ps"; chmod +x "$TMP/nops/ps"
call x1 "$TMP/nops:$ABLE"; P1=$CPID; call x2 "$TMP/nops:$ABLE"; P2=$CPID
sleep 6
held=$(cat "$Q/lock/pid" 2>/dev/null); moves=$(grep -c . "$Q/okmv.log"); early=$(ran)
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
call y "$ABLE"; P3=$CPID
cleared 18; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"
wait "$P1"; r1=$?; wait "$P2"; r2=$?; wait "$P3"; r3=$?
if [ "$held" = "$LIVE" ] && [ "$moves" = 0 ] && [ -z "$early" ] && [ "$c$r1$r2$r3" = 0000 ] && [ "$(cat "$Q/okmv.log")" = "$P3" ] && [ "$(ran)" = "x1 x2 y " ] && [ ! -s "$Q/over.log" ]; then
  ok "a ps that fails does not make a live holder dead; a working ps still clears a dead lock (#48)"
else
  bad "failing ps" "held=$held want=$LIVE moves=$moves early=$early cleared=$c rc=$r1$r2$r3 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log")"
fi

# 28. A caller that lost its claim to another one neither moves the lock nor
#     removes the claim that is there now, also when a TERM ends it right then
#     (#50). Once that claim is gone a caller goes on.
scene lost
export BUILD_SLOT_TEST_PAUSE_AFTER_READ=2
call slow "$ABLE"; P1=$CPID
unset BUILD_SLOT_TEST_PAUSE_AFTER_READ
rm -f "$Q/lock.claim.$(id -u)"; echo 1 >"$Q/lock.claim.$(id -u)"
sleep 2.5
kept=$(cat "$Q/lock.claim.$(id -u)" 2>/dev/null); moves=$(grep -c . "$Q/okmv.log"); early=$(ran)
rm -f "$Q/lock.claim.$(id -u)"
wait "$P1"; r1=$?
if [ "$kept" = 1 ] && [ "$moves" = 0 ] && [ -z "$early" ] && [ "$r1" = 0 ] && [ "$(ran)" = "slow " ] && [ -z "$(left)" ]; then
  ok "a caller that lost its claim leaves the lock and the new claim alone, then goes on (#48)"
else
  bad "lost claim" "kept=$kept moves=$moves early=$early rc=$r1 ran=$(ran) left=$(left)"
fi
scene lostterm
export BUILD_SLOT_TEST_PAUSE_AFTER_READ=3
call slow "$ABLE"; P1=$CPID
unset BUILD_SLOT_TEST_PAUSE_AFTER_READ
owner=$(cat "$Q/lock.claim.$(id -u)" 2>/dev/null)
rm -f "$Q/lock.claim.$(id -u)"; echo 1 >"$Q/lock.claim.$(id -u)"
kill -TERM "$P1"; wait "$P1"; r1=$?
kept=$(cat "$Q/lock.claim.$(id -u)" 2>/dev/null)
if [ "$owner" = "$P1" ] && [ "$r1" = 143 ] && [ "$kept" = 1 ] && [ -z "$(ran)" ]; then
  ok "a caller that lost its claim and gets a TERM leaves the new claim alone (#50)"
else
  bad "lost claim, TERM" "owner=$owner want=$P1 rc=$r1 kept=$kept ran=$(ran)"
fi

echo "--- build-slot --priority (marketplace #21) ------------------------------"
# 29/30. A priority caller takes the slot before every normal caller that
#     waits; priority callers keep their own arrival order. Its ticket holds
#     the reason while it waits, a normal ticket is empty.
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene prio "$LIVE"
call a "$ABLE"; P1=$CPID; call b "$ABLE"; P2=$CPID; call c "$ABLE" --priority release-0.7.1; P3=$CPID
held=$(cat "$Q/lock.queue"/0*."$P3" 2>/dev/null); normal=$(ls "$Q/lock.queue"/[1-9]*."$P1" "$Q/lock.queue"/[1-9]*."$P2" 2>/dev/null | grep -c .); filled=$(for f in "$Q/lock.queue"/[1-9]*; do [ ! -s "$f" ] || echo "$f"; done)
said=$(cat "$Q/c.err")
rm -rf "$Q/lock"; kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
wait "$P1"; r1=$?; wait "$P2"; r2=$?; wait "$P3"; r3=$?
if [ "$r1$r2$r3" = 000 ] && [ "$(ran)" = "c a b " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "a priority caller runs before the normal callers that arrived first; no overlap, no ticket left"
else
  bad "priority order" "rc=$r1$r2$r3 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log") left=$(left) err=$(cat "$Q/c.err")"
fi
if [ "$held" = release-0.7.1 ] && [ "$normal" = 2 ] && [ -z "$filled" ] && printf '%s' "$said" | grep -q 'priority.*release-0\.7\.1'; then
  ok "a priority ticket holds its reason and the call says it; normal tickets are empty"
else
  bad "priority ticket" "held=$held normal=$normal filled=$filled said=$said"
fi

sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene prio2 "$LIVE"
call a "$ABLE"; P1=$CPID; call c1 "$ABLE" --priority first; P2=$CPID; call c2 "$ABLE" --priority second; P3=$CPID
rm -rf "$Q/lock"; kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
wait "$P1"; r1=$?; wait "$P2"; r2=$?; wait "$P3"; r3=$?
if [ "$r1$r2$r3" = 000 ] && [ "$(ran)" = "c1 c2 a " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "two priority callers run in their own arrival order, then the normal one"
else
  bad "two priority callers" "rc=$r1$r2$r3 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log") left=$(left)"
fi

# 31. A ps that fails once, on each caller's first call, says nothing about the
#     holder either: callers keep off a live lock (#50).
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene psfail1 "$LIVE"
mkdir -p "$TMP/psfail1"
printf '#!/bin/sh\nmkdir "$Q/ps.$ME" 2>/dev/null && exit 1\nexec %s "$@"\n' "$(command -v ps)" >"$TMP/psfail1/ps"
chmod +x "$TMP/psfail1/ps"
call x1 "$TMP/psfail1:$ABLE"; P1=$CPID; call x2 "$TMP/psfail1:$ABLE"; P2=$CPID
sleep 7
held=$(cat "$Q/lock/pid" 2>/dev/null); moves=$(grep -c . "$Q/okmv.log"); early=$(ran); failed=$(ls -d "$Q"/ps.* 2>/dev/null | grep -c .)
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
rm -rf "$Q/lock"
wait "$P1"; r1=$?; wait "$P2"; r2=$?
if [ "$held" = "$LIVE" ] && [ "$moves" = 0 ] && [ -z "$early" ] && [ "$failed" = 2 ] && [ "$r1$r2" = 00 ] && [ "$(ran)" = "x1 x2 " ] && [ ! -s "$Q/over.log" ]; then
  ok "a ps that fails once does not make a live holder dead (#50)"
else
  bad "ps fails once" "held=$held want=$LIVE moves=$moves early=$early failed=$failed rc=$r1$r2 ran=$(ran) overlap=$(grep -c overlap "$Q/over.log")"
fi

# 32. The lock is replaced between the two stat calls that read its age. On
#     Linux the second one then prints a filesystem report and exits 1. That
#     report is no age: dash died on it with exit 2 and the command never ran
#     (case 26 on CI, 2026-12-23; #50).
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene restat "$LIVE"
mkdir -p "$TMP/restat"
printf '#!/bin/sh\nfor f in "$@"; do :; done\n[ "$f" = "$Q/lock" ] || exec %s "$@"\necho "$1" >>"$Q/stat.log"\n[ "$1" = -f ] && printf "  File: \\"lock\\"\\n    ID: 1 Namelen: 255\\n"\nexit 1\n' "$(command -v stat)" >"$TMP/restat/stat"
chmod +x "$TMP/restat/stat"
call x "$TMP/restat:$ABLE"; P1=$CPID
sleep 1
held=$(cat "$Q/lock/pid" 2>/dev/null); early=$(ran)
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
rm -rf "$Q/lock"
wait "$P1"; r1=$?
if [ "$held" = "$LIVE" ] && [ -z "$early" ] && grep -q -- -f "$Q/stat.log" && [ "$r1" = 0 ] && [ "$(ran)" = "x " ] && ! grep -q 'File:' "$Q/x.err"; then
  ok "a lock replaced while its age is read: the caller waits on and then runs (#50)"
else
  bad "lock replaced during stat" "held=$held want=$LIVE early=$early rc=$r1 ran=$(ran) err=$(cat "$Q/x.err")"
fi

# 33. Cygwin's ps, the one of Git Bash, has no -o. Its `ps -e` can put a status
#     letter before the PID, and every line here names the holder's pid in the
#     columns after it: only the PID column counts. A dead lock is cleared (#50).
mkdir -p "$TMP/cygps"
cat >"$TMP/cygps/ps" <<EOF
#!/bin/sh
[ "\$1" = -e ] || { echo "ps: unknown option -- o" >&2; exit 1; }
echo asked >>"\$Q/pse.log"
echo "      PID    PPID    PGID     WINPID   TTY         UID    STIME COMMAND"
$(command -v ps) -A -o pid= | awk -v h="\$(cat "\$Q/lock/pid" 2>/dev/null)" '{ printf "S %7d %7d %7d %10d  ?  197609 12:00:00 /usr/bin/sh\n", \$1, h, h, h }'
EOF
chmod +x "$TMP/cygps/ps"
scene cygdead
call x "$TMP/cygps:$ABLE"; P1=$CPID
cleared 8; c=$?
[ $c -eq 0 ] || rm -rf "$Q/lock"
wait "$P1"; r1=$?
if [ "$c$r1" = 00 ] && [ -s "$Q/pse.log" ] && [ "$(ran)" = "x " ] && [ -z "$(left)" ]; then
  ok "a ps without -o: a dead lock is cleared (#50)"
else
  bad "ps without -o, dead holder" "cleared=$c rc=$r1 ran=$(ran) left=$(left) err=$(cat "$Q/x.err")"
fi

# 34. The same ps, live holder: it keeps its lock (#50).
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene cyglive "$LIVE"
call x "$TMP/cygps:$ABLE"; P1=$CPID
sleep 2
held=$(cat "$Q/lock/pid" 2>/dev/null); moves=$(grep -c . "$Q/okmv.log"); early=$(ran)
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
rm -rf "$Q/lock"
wait "$P1"; r1=$?
if [ "$held" = "$LIVE" ] && [ "$moves" = 0 ] && [ -z "$early" ] && [ -s "$Q/pse.log" ] && [ "$r1" = 0 ] && [ "$(ran)" = "x " ]; then
  ok "a ps without -o: a live holder keeps its lock (#50)"
else
  bad "ps without -o, live holder" "held=$held want=$LIVE moves=$moves early=$early asked=$(grep -c . "$Q/pse.log" 2>/dev/null) rc=$r1 ran=$(ran)"
fi

# 35. Case 32 for the lock that reclaim moved aside: the age of a stale one is
#     read again there. A report instead of an age means "not stale": the lock
#     goes back, and the next pass clears it (3 moves in all) (#50).
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene restataside "$LIVE"
touch -t 200001010000 "$Q/lock"
mkdir -p "$TMP/restataside"
cat >"$TMP/restataside/stat" <<EOF
#!/bin/sh
for f in "\$@"; do :; done
case "\$f" in *.reclaim.*)
  if [ ! -d "\$Q/once" ]; then
    [ "\$1" = -f ] && { mkdir "\$Q/once"; printf '  File: "lock"\n    ID: 1 Namelen: 255\n'; }
    exit 1
  fi ;;
esac
exec $(command -v stat) "\$@"
EOF
chmod +x "$TMP/restataside/stat"
call x "$TMP/restataside:$ABLE"; P1=$CPID
wait "$P1"; r1=$?
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
if [ -d "$Q/once" ] && [ "$r1" = 0 ] && [ "$(grep -c . "$Q/okmv.log")" = 3 ] && [ "$(ran)" = "x " ] && [ -z "$(left)" ]; then
  ok "a report instead of the age of the moved-aside lock: it goes back and the caller still runs (#50)"
else
  bad "stat of the moved-aside lock" "rc=$r1 moves=$(grep -c . "$Q/okmv.log") ran=$(ran) left=$(left) err=$(cat "$Q/x.err")"
fi
# 36. A `ps -e` that dies halfway: its table has this shell and not the holder,
#     and it exits 1. That is no verdict: the live holder keeps its lock (#50).
mkdir -p "$TMP/cutps"
cat >"$TMP/cutps/ps" <<EOF
#!/bin/sh
[ "\$1" = -e ] || exit 1
echo asked >>"\$Q/pse.log"
$(command -v ps) -A -o pid= | awk -v h="\$(cat "\$Q/lock/pid" 2>/dev/null)" '\$1 != h { printf "%7d ??  0:00.00 sh\n", \$1 }'
exit 1
EOF
chmod +x "$TMP/cutps/ps"
sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"
scene cutlive "$LIVE"
call x "$TMP/cutps:$ABLE"; P1=$CPID
sleep 2
held=$(cat "$Q/lock/pid" 2>/dev/null); moves=$(grep -c . "$Q/okmv.log"); early=$(ran)
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
rm -rf "$Q/lock"
wait "$P1"; r1=$?
if [ "$held" = "$LIVE" ] && [ "$moves" = 0 ] && [ -z "$early" ] && [ -s "$Q/pse.log" ] && [ "$r1" = 0 ] && [ "$(ran)" = "x " ]; then
  ok "a ps -e that is cut off halfway does not make a live holder dead (#50)"
else
  bad "ps -e cut off" "held=$held want=$LIVE moves=$moves early=$early asked=$(grep -c . "$Q/pse.log" 2>/dev/null) rc=$r1 ran=$(ran)"
fi
echo "--- build-slot whose GitHub job is gone (marketplace #21) ----------------"
# The shell of a workflow step. It runs from a file, as the Actions runner does
# it: `bash -c` would exec its last command and be build-slot itself.
cat >"$TMP/step.sh" <<'EOF'
$BS_SH "$BS" "$@"
echo $? >"$Q/$ME.rc"
EOF
# Wait for an event, at most $1 seconds.
within() { end=$((SECONDS + $1)); shift; until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 0.2; done; }
gone() { ! kill -0 "$1" 2>/dev/null; }
passes() { [ "$(grep -c "^$1$" "$Q/pass.log")" -ge "$2" ]; }   # polls of build-slot $1
arrived() { # build-slot of step $SPID has a ticket or holds the slot
  CPID=$(pgrep -P "$SPID" | head -1)
  [ -n "$CPID" ] && { ls "$Q/lock.queue"/*."$CPID" >/dev/null 2>&1 || [ "$(cat "$Q/lock/pid" 2>/dev/null)" = "$CPID" ]; }
}
# A step that calls build-slot. Its shell lands in SPID, build-slot in CPID.
step() { # NAME PATH build-slot arguments
  me=$1 path=$2; shift 2
  Q="$Q" ME="$me" BS="$BS" BS_SH="$BS_SH" PATH="$path" BUILD_SLOT_LOCK="$Q/lock" bash "$TMP/step.sh" "$@" >/dev/null 2>"$Q/$me.err" & SPID=$!
  PIDS="$PIDS $SPID"
  within 10 arrived; PIDS="$PIDS $CPID"
}
# What a cancel leaves behind: the shell is gone, build-slot is not.
drop() { kill -9 "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; }
holder() { sleep 300 >/dev/null 2>&1 & LIVE=$!; PIDS="$PIDS $LIVE"; }
free() { rm -rf "$Q/lock"; kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null; }

# 37. The job is cancelled while its build-slot is first in the queue: that one
#     leaves within two polls and the caller behind it gets the slot.
holder; scene orphan "$LIVE"
GITHUB_ACTIONS=true step gone "$ABLE" sh -c "$NOTE"; P1=$CPID
call next "$ABLE"; P2=$CPID
drop
within 15 gone "$P1"; c=$?
tickets=$(ls "$Q/lock.queue" | grep -c "\.$P1$"); held=$(cat "$Q/lock/pid" 2>/dev/null)
kill "$P1" 2>/dev/null
free; wait "$P2"; r2=$?
if [ "$c" = 0 ] && [ "$tickets" = 0 ] && [ "$held" = "$LIVE" ] && [ "$r2" = 0 ] && [ "$(ran)" = "next " ] && [ -z "$(left)" ] && [ "$(grep -c 'GitHub job' "$Q/gone.err")" = 1 ]; then
  ok "a waiter whose GitHub job is gone leaves the queue, runs nothing, and the next caller gets the slot"
else
  bad "orphaned waiter" "left_in_time=$c tickets=$tickets held=$held want=$LIVE rc=$r2 ran=$(ran) left=$(left) err=$(cat "$Q/gone.err")"
fi

# 38. Its exit code is 5 and the lane's one --worker-check is not spent. Nobody
#     can wait for a real orphan, so here ps says that the parent changed.
mkdir -p "$TMP/goneps"
cat >"$TMP/goneps/ps" <<EOF
#!/bin/sh
case "\$*" in *ppid=*) [ ! -e "\$Q/jobgone" ] || { $(command -v ps) "\$@" | awk -v w="\$(cat "\$Q/jobgone")" '\$1 == w { \$2 = 1 } { print }'; exit 0; } ;; esac
exec $(command -v ps) "\$@"
EOF
chmod +x "$TMP/goneps/ps"
holder; scene orphanrc "$LIVE"; : >"$CARGO_LOG"
Q="$Q" GITHUB_ACTIONS=true BUILD_SLOT_MARKERS="$Q" PATH="$TMP/goneps:$ABLE" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" --worker-check --lane l21 cargo check >/dev/null 2>"$Q/w.err" & W=$!
PIDS="$PIDS $W"
within 10 passes "$W" 1
echo "$W" >"$Q/jobgone"
within 15 gone "$W" || kill "$W" 2>/dev/null
wait "$W"; r1=$?
held=$(cat "$Q/lock/pid" 2>/dev/null)
free
if [ "$r1" = 5 ] && [ "$(runs)" = 0 ] && [ "$held" = "$LIVE" ] && ! ls "$Q"/skylence-build-worker-* >/dev/null 2>&1 && [ -z "$(left)" ]; then
  ok "it exits 5, leaves the holder's lock alone and spends no --worker-check"
else
  bad "orphan exit code" "rc=$r1 runs=$(runs) held=$held want=$LIVE markers=$(ls "$Q" | grep -c skylence-build-worker) left=$(left) err=$(cat "$Q/w.err")"
fi

# 39. Outside a job a parent that is gone means nothing: waiters are started
#     detached on purpose. It keeps its ticket, waits, and runs.
holder; scene detached "$LIVE"
step free "$ABLE" sh -c "$NOTE"; P1=$CPID
drop
n=$(grep -c "^$P1$" "$Q/pass.log")
within 25 passes "$P1" $((n + 2)); c=$?
tickets=$(ls "$Q/lock.queue" | grep -c "\.$P1$"); early=$(ran)
free
within 25 gone "$P1"; d=$?
if [ "$c$d" = 00 ] && [ "$tickets" = 1 ] && [ -z "$early" ] && [ "$(ran)" = "free " ] && [ -z "$(left)" ]; then
  ok "outside a GitHub job a waiter without its parent keeps its place and runs"
else
  bad "detached waiter" "polled=$c ended=$d tickets=$tickets early=$early ran=$(ran) left=$(left) err=$(cat "$Q/free.err")"
fi

# 40. In a job that is still there: waits and runs as always.
holder; scene injob "$LIVE"
GITHUB_ACTIONS=true step job "$ABLE" sh -c "$NOTE"; P1=$CPID
within 25 passes "$P1" 3; c=$?
early=$(ran)
free; wait "$SPID"
if [ "$c" = 0 ] && [ -z "$early" ] && [ "$(cat "$Q/job.rc" 2>/dev/null)" = 0 ] && [ "$(ran)" = "job " ] && [ -z "$(left)" ]; then
  ok "in a GitHub job that is still there a waiter waits and runs"
else
  bad "live job" "polled=$c early=$early rc=$(cat "$Q/job.rc" 2>/dev/null) ran=$(ran) left=$(left) err=$(cat "$Q/job.err")"
fi

# 41. No usable answer to "who is my parent" is no verdict: a ps that fails
#     (also one that prints this shell with another parent first), prints
#     nothing or rubbish, leaves this shell out, or prints no parent pid.
mkdir -p "$TMP/oddps"
cat >"$TMP/oddps/ps" <<EOF
#!/bin/sh
case "\$*" in *ppid=*) ;; *) exec $(command -v ps) "\$@" ;; esac
echo asked >>"\$Q/asked.log"
me=\$(ls "\$Q/lock.queue" | sed 's/.*\.//')
case \$((\$(grep -c . "\$Q/asked.log") % 6)) in
  0) echo "\$me 1 sh"; exit 1 ;;
  1) exit 1 ;;
  2) ;;
  3) echo rubbish ;;
  4) $(command -v ps) "\$@" | awk -v me="\$me" '\$1 != me' ;;
  5) echo "\$me x sh" ;;
esac
EOF
chmod +x "$TMP/oddps/ps"
asked() { [ "$(grep -c . "$Q/asked.log")" -ge "$1" ]; }
holder; scene oddps "$LIVE"; : >"$Q/asked.log"
GITHUB_ACTIONS=true call x "$TMP/oddps:$ABLE"; P1=$CPID
within 40 asked 7; c=$?   # the first one comes before the ticket
early=$(ran)
free; wait "$P1"; r1=$?
if [ "$c$r1" = 00 ] && [ -z "$early" ] && [ "$(ran)" = "x " ] && [ -z "$(left)" ]; then
  ok "a ps without a usable answer about the parent: the waiter waits on and runs"
else
  bad "odd ps" "asked=$(grep -c . "$Q/asked.log") early=$early rc=$r1 ran=$(ran) left=$(left) err=$(cat "$Q/x.err")"
fi

# 42. The job goes away after the last poll, right before the lock is taken.
scene lastmoment; rm -rf "$Q/lock"
GITHUB_ACTIONS=true BUILD_SLOT_TEST_PAUSE_BEFORE_LOCK=4 step late "$ABLE" sh -c "$NOTE"; P1=$CPID
within 10 passes "$P1" 1
drop
within 20 gone "$P1"; c=$?
if [ "$c" = 0 ] && [ -z "$(ran)" ] && [ -z "$(left)" ] && [ "$(grep -c 'GitHub job' "$Q/late.err")" = 1 ]; then
  ok "a job that goes away right before the lock is taken: nothing runs, no lock is left"
else
  bad "gone before the lock" "ended=$c ran=$(ran) left=$(left) err=$(cat "$Q/late.err")"
fi

# 43. A build that holds the slot is not touched when its job goes away.
scene building; rm -rf "$Q/lock"
# "started" is written under the lock, a ticket alone is not yet a build.
GITHUB_ACTIONS=true step b "$ABLE" sh -c 'echo started >>"$Q/ran.log"; until [ -e "$Q/go" ]; do sleep 0.2; done; echo built >>"$Q/ran.log"'; P1=$CPID
within 10 grep -q started "$Q/ran.log"
drop
[ "$(cat "$Q/lock/pid" 2>/dev/null)" = "$P1" ]; h=$?
: >"$Q/go"
within 20 gone "$P1"; c=$?
if [ "$c$h" = 00 ] && [ "$(ran)" = "started built " ] && [ -z "$(left)" ]; then
  ok "a build that holds the slot runs to its end when its job goes away"
else
  bad "running build" "ended=$c holds=$h ran=$(ran) left=$(left) err=$(cat "$Q/b.err")"
fi

# 44. The orphan is not the head of the queue: it leaves all the same. Only the
#     check on every pass can see it, the one before the lock is for the head.
holder; scene orphan2nd "$LIVE"
call head "$ABLE"; P1=$CPID
GITHUB_ACTIONS=true step gone "$ABLE" sh -c "$NOTE"; P2=$CPID
within 10 passes "$P2" 1
drop
within 15 gone "$P2"; c=$?
tickets=$(ls "$Q/lock.queue" | sed 's/.*\.//' | tr '\n' ' ')
kill "$P2" 2>/dev/null
free; wait "$P1"; r1=$?
if [ "$c" = 0 ] && [ "$tickets" = "$P1 " ] && [ "$r1" = 0 ] && [ "$(ran)" = "head " ] && [ -z "$(left)" ]; then
  ok "an orphan that is second in the queue leaves it too"
else
  bad "orphan, second" "left_in_time=$c tickets=$tickets want=$P1 rc=$r1 ran=$(ran) left=$(left) err=$(cat "$Q/gone.err")"
fi

echo "--- build-slot below the shell of the step (marketplace #21) -------------"
# A runner in small: service > Runner.Worker > step shell > what the step starts
# (a script, make, a subshell) > build-slot. A symlink gives bash the name that
# ps shows. Every shell here runs from a file and has a line after its command,
# so that none of them execs into its child.
J="$TMP/job"; mkdir -p "$J"
ln -s "$(command -v bash)" "$J/Runner.Worker"
cat >"$J/service.sh" <<'EOF'
"$WORKER" "$J/worker.sh" &
wait
EOF
cat >"$J/worker.sh" <<'EOF'
echo $$ >"$Q/worker.pid"
bash -e "$J/$SHAPE.sh"
until [ -e "$Q/end" ]; do sleep 0.2; done
EOF
cat >"$J/rel.sh" <<'EOF'
$BS_SH "$BS" sh -c "$NOTE"
echo $? >"$Q/rc"
EOF
printf 'rel:\n\t@$$BS_SH "$$BS" sh -c "$$NOTE"; echo $$? >"$$Q/rc"\n' >"$J/Makefile"
cat >"$J/script.sh" <<'EOF'
echo $$ >"$Q/step.pid"
bash "$J/rel.sh"
true
EOF
cat >"$J/make.sh" <<'EOF'
echo $$ >"$Q/step.pid"
make -s -f "$J/Makefile"
true
EOF
cat >"$J/subshell.sh" <<'EOF'
echo $$ >"$Q/step.pid"
( rc=0; $BS_SH "$BS" sh -c "$NOTE" || rc=$?; echo "$rc" >"$Q/rc" )   # the shell has -e
true
EOF
queued() { ls "$Q/lock.queue"/* >/dev/null 2>&1; }
finished() { [ -s "$Q/rc" ]; }
# Starts all of it for one waiter. build-slot lands in CPID, the service in SVC.
job() { # SHAPE PATH WORKER
  Q="$Q" ME=job BS="$BS" BS_SH="$BS_SH" NOTE="$NOTE" J="$J" SHAPE="$1" WORKER="$3" PATH="$2" BUILD_SLOT_LOCK="$Q/lock" GITHUB_ACTIONS=true bash "$J/service.sh" >/dev/null 2>"$Q/job.err" & SVC=$!
  PIDS="$PIDS $SVC"
  within 10 queued
  CPID=$(ls "$Q/lock.queue"); CPID=${CPID##*.}
  PIDS="$PIDS $CPID $(cat "$Q/worker.pid") $(cat "$Q/step.pid")"
  within 10 passes "$CPID" 1
}
endjob() { : >"$Q/end"; within 10 gone "$(cat "$Q/worker.pid")"; wait "$SVC" 2>/dev/null; }

# 45-48. The shell of the step is killed, and what it had started lives on:
#     build-slot leaves within two polls with exit 5 and the next caller gets
#     the slot. The same when the runner's job process goes and the step stays.
for how in "script step" "make step" "subshell step" "script worker"; do
  set -- $how
  holder; scene "$1-$2" "$LIVE"
  job "$1" "$ABLE" "$J/Runner.Worker"; P1=$CPID
  call next "$ABLE"; P2=$CPID
  kill -9 "$(cat "$Q/$2.pid")"
  within 15 gone "$P1"; c=$?
  tickets=$(ls "$Q/lock.queue" | grep -c "\.$P1$"); held=$(cat "$Q/lock/pid" 2>/dev/null)
  kill "$P1" 2>/dev/null
  within 5 finished
  free; wait "$P2"; r2=$?
  endjob
  if [ "$c" = 0 ] && [ "$tickets" = 0 ] && [ "$held" = "$LIVE" ] && [ "$(cat "$Q/rc")" = 5 ] && [ "$r2" = 0 ] && [ "$(ran)" = "next " ] && [ -z "$(left)" ] && [ "$(grep -c 'GitHub job' "$Q/job.err")" = 1 ]; then
    ok "build-slot in a $1, the $2 is killed: exit 5, nothing ran, the next caller gets the slot"
  else
    bad "$1, $2 killed" "left_in_time=$c tickets=$tickets held=$held want=$LIVE rc=$(cat "$Q/rc"),$r2 ran=$(ran) left=$(left) err=$(cat "$Q/job.err")"
  fi
done

# 49-51. The same three with everything alive: they wait and run.
for shape in script make subshell; do
  holder; scene "$shape-alive" "$LIVE"
  job "$shape" "$ABLE" "$J/Runner.Worker"; P1=$CPID
  within 25 passes "$P1" 3; c=$?
  early=$(ran)
  free; within 25 finished
  endjob
  if [ "$c" = 0 ] && [ -z "$early" ] && [ "$(cat "$Q/rc")" = 0 ] && [ "$(ran)" = "job " ] && [ -z "$(left)" ]; then
    ok "build-slot in a $shape and the whole job lives: it waits and runs"
  else
    bad "$shape, alive" "polled=$c early=$early rc=$(cat "$Q/rc") ran=$(ran) left=$(left) err=$(cat "$Q/job.err")"
  fi
done

# 52, 53. What must not end a waiter: the process above Runner.Worker goes away;
#     or there is no Runner.Worker, and the parent's parent goes away. CI runs
#     this suite below a real one, so for the second case ps hides that name.
mkdir -p "$TMP/norunner"
cat >"$TMP/norunner/ps" <<EOF
#!/bin/sh
all=\$($(command -v ps) "\$@") || exit 1
printf '%s\n' "\$all" | grep -v Runner.Worker
EOF
chmod +x "$TMP/norunner/ps"
for how in service step; do
  holder; scene "$how-gone" "$LIVE"
  if [ "$how" = service ]; then
    what="the process above Runner.Worker goes away"
    job script "$ABLE" "$J/Runner.Worker"
    kill -9 "$SVC"; wait "$SVC" 2>/dev/null
  else
    what="no Runner.Worker, the parent's parent goes away"
    job script "$TMP/norunner:$ABLE" "$(command -v bash)"
    kill -9 "$(cat "$Q/step.pid")"
  fi
  P1=$CPID; n=$(grep -c "^$P1$" "$Q/pass.log")
  within 25 passes "$P1" $((n + 2)); c=$?
  tickets=$(ls "$Q/lock.queue" | grep -c "\.$P1$"); early=$(ran)
  free; within 25 finished
  endjob
  if [ "$c" = 0 ] && [ "$tickets" = 1 ] && [ -z "$early" ] && [ "$(cat "$Q/rc")" = 0 ] && [ "$(ran)" = "job " ] && [ -z "$(left)" ]; then
    ok "$what: the waiter stays and runs"
  else
    bad "$what" "polled=$c tickets=$tickets early=$early rc=$(cat "$Q/rc") ran=$(ran) left=$(left) err=$(cat "$Q/job.err")"
  fi
done

# 54. ps leaves out a process of the job that is alive (seen from its second
#     answer on): no verdict, the waiter stays.
mkdir -p "$TMP/skipps"
cat >"$TMP/skipps/ps" <<EOF
#!/bin/sh
case "\$*" in *ppid=*) echo asked >>"\$Q/asked.log"; [ "\$(grep -c . "\$Q/asked.log")" = 1 ] || { $(command -v ps) "\$@" | awk -v s="\$(cat "\$Q/step.pid")" '\$1 != s'; exit 0; } ;; esac
exec $(command -v ps) "\$@"
EOF
chmod +x "$TMP/skipps/ps"
holder; scene skipped "$LIVE"
job script "$TMP/skipps:$ABLE" "$J/Runner.Worker"; P1=$CPID
within 25 passes "$P1" 3; c=$?
early=$(ran)
free; within 25 finished
endjob
if [ "$c" = 0 ] && [ -z "$early" ] && [ "$(cat "$Q/rc")" = 0 ] && [ "$(ran)" = "job " ] && [ -z "$(left)" ]; then
  ok "ps leaves out a live process of the job: the waiter stays and runs"
else
  bad "missing row" "polled=$c early=$early rc=$(cat "$Q/rc") ran=$(ran) left=$(left) err=$(cat "$Q/job.err")"
fi

# 55, 56. The parent is watched all the same when another process on the box has a
#     name that is not UTF-8 (the awk of macOS stops there in a UTF-8 locale), and
#     when the awk that looks for Runner.Worker prints nothing.
mkdir -p "$TMP/rawps" "$TMP/noawk"
printf '#!/bin/sh\n%s "$@"\ncase "$*" in *ppid=*) printf "99999999 1 \\377\\376\\n" ;; esac\n' "$(command -v ps)" >"$TMP/rawps/ps"
printf '#!/bin/sh\ncase "$*" in *own=*) exit 2 ;; esac\nexec %s "$@"\n' "$(command -v awk)" >"$TMP/noawk/awk"
chmod +x "$TMP/rawps/ps" "$TMP/noawk/awk"
for how in rawps noawk; do
  holder; scene "$how" "$LIVE"
  LC_ALL=en_US.UTF-8 GITHUB_ACTIONS=true step gone "$TMP/$how:$ABLE" sh -c "$NOTE"; P1=$CPID
  within 10 passes "$P1" 1
  drop
  within 15 gone "$P1"; c=$?
  kill "$P1" 2>/dev/null; free
  if [ "$c" = 0 ] && [ -z "$(ran)" ] && [ "$(grep -c 'GitHub job' "$Q/gone.err")" = 1 ]; then
    ok "$how: a waiter whose job is gone still leaves"
  else
    bad "$how" "left_in_time=$c ran=$(ran) err=$(cat "$Q/gone.err")"
  fi
done

echo "--- an old lock whose holder is alive (PR 55 review) ---------------------"
# 57-61. The lock is a day old, far past BUILD_SLOT_STALE. What ps says about the
#     age of the holder decides: as old as the lock, or no answer, and it keeps
#     the lock; clearly younger, and the pid was used again: cleared.
mkdir -p "$TMP/etime"
printf '#!/bin/sh\ncase "$*" in *etime=*) cat "$Q/etime"; [ -s "$Q/etime" ]; exit ;; esac\nexec %s "$@"\n' "$(command -v ps)" >"$TMP/etime/ps"
chmod +x "$TMP/etime/ps"
for how in "1-02:03:04 kept" "23:59:30 kept" "none kept" "05:00 cleared" "20:10:00 cleared"; do
  set -- $how
  holder; scene "old-$1" "$LIVE"
  [ "$1" = none ] && : >"$Q/etime" || echo "  $1" >"$Q/etime"
  perl -e '$t = time - 86400; utime $t, $t, @ARGV' "$Q/lock"
  call x "$TMP/etime:$ABLE"; P1=$CPID
  if [ "$2" = kept ]; then sleep 7; else within 20 gone "$P1"; fi
  moves=$(grep -c . "$Q/okmv.log"); early=$(ran)
  free; wait "$P1"; r1=$?
  want="0 "; [ "$2" = kept ] || want="1 x "
  if [ "$moves $early" = "$want" ] && [ "$r1" = 0 ] && [ "$(ran)" = "x " ] && [ -z "$(left)" ]; then
    ok "a lock of a day, live holder, etime $1: $2"
  else
    bad "old lock, etime $1" "want=$2 moves=$moves early=$early rc=$r1 ran=$(ran) left=$(left) err=$(cat "$Q/x.err")"
  fi
done
# 62, 63. The waiter names the pid and age of the holder, its program and first
#     argument without directories, and nothing after them; it says so again only
#     while the lock is older than BUILD_SLOT_STALE (every 4 s here, not 600).
for how in "old 1440" "young 0"; do
  set -- $how
  holder; scene "say-$1" "$LIVE"
  echo "  1-02:03:04 /home/nobody/bin/sleep /home/nobody/tree/job.sh --root=/home/nobody" >"$Q/etime"
  [ "$1" = young ] || perl -e '$t = time - 86400; utime $t, $t, @ARGV' "$Q/lock"
  BUILD_SLOT_TEST_REPEAT=4 call x "$TMP/etime:$ABLE"; P1=$CPID
  sleep 12
  n=$(grep -c "waiting for $Q/lock, $2 min old (held by pid $LIVE, running for 1-02:03:04: sleep job.sh)$" "$Q/x.err")
  free; wait "$P1"; r1=$?
  if [ "$r1" = 0 ] && { [ "$1$n" = young1 ] || { [ "$1" = old ] && [ "$n" -ge 2 ]; }; }; then
    ok "the waiting line names the holder, lock $1: said $n time(s)"
  else
    bad "waiting line, $1" "n=$n rc=$r1 err=$(cat "$Q/x.err")"
  fi
done
echo "--- --quick: short work goes ahead, for a bounded time -------------------"
# At most $1 seconds for process $2, then it is killed (137).
ends() { within "$1" gone "$2" || kill -9 "$2" 2>/dev/null; wait "$2" 2>/dev/null; }
# A command that is killed after $1 seconds (142).
limit() { perl -e 'alarm shift; exec @ARGV; exit 127' "$@"; }
# 64. A quick call goes before a normal one that came earlier, a priority call
#     before both, and two quick calls keep their own order. The ticket holds the
#     word quick, and both waiting lines say that the call is quick.
holder; scene quick "$LIVE"
call n1 "$ABLE"; P1=$CPID
call q1 "$ABLE" --quick; P2=$CPID; word=$(cat "$Q/lock.queue"/*."$P2" 2>/dev/null)
call q2 "$ABLE" --quick; P3=$CPID
call p1 "$ABLE" --priority release-1; P4=$CPID
sleep 4   # q1 was first until p1 came, q2 never was
free; ends 60 "$P1"; r1=$?; ends 60 "$P2"; r2=$?; ends 60 "$P3"; r3=$?; ends 60 "$P4"; r4=$?
if [ "$r1$r2$r3$r4" = 0000 ] && [ "$(ran)" = "p1 q1 q2 n1 " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "priority before quick, quick before an earlier normal call, two quick calls in arrival order"
else
  bad "quick order" "rc=$r1$r2$r3$r4 ran=$(ran) overlap=$(grep -c . "$Q/over.log") left=$(left) err=$(cat "$Q/q1.err")"
fi
if [ "$word" = quick ] && grep -q '^build-slot: quick call, waiting for ' "$Q/q1.err" && grep -q '^build-slot: quick call, queued behind ' "$Q/q2.err" && ! grep -q 'quick call' "$Q/n1.err" "$Q/p1.err"; then
  ok "the ticket and the waiting lines of a quick call say quick, those of the others do not"
else
  bad "quick, said" "ticket=$word q1=$(cat "$Q/q1.err") q2=$(cat "$Q/q2.err") n1=$(cat "$Q/n1.err")"
fi

# 65. A normal call that has waited longer than the window is not overtaken, one
#     that came later is.
holder; scene window "$LIVE"
call old "$ABLE"; P1=$CPID
sleep 4
call young "$ABLE"; P2=$CPID
BUILD_SLOT_QUICK_HEAD=3 call q "$ABLE" --quick; P3=$CPID
free; ends 60 "$P1"; ends 60 "$P2"; ends 60 "$P3"
if [ "$(ran)" = "old q young " ] && [ -z "$(left)" ]; then
  ok "a quick call does not pass a normal one that has waited longer than BUILD_SLOT_QUICK_HEAD"
else
  bad "quick window" "ran=$(ran) left=$(left) err=$(cat "$Q/q.err")"
fi

# 66. Copies from before --quick wait in the same queue: same order, no overlap.
#     BS_OLD names such a copy; otherwise it is 1.11.1 from git, or, in a checkout
#     without that commit, this script itself.
OLD="$TMP/build-slot-old"; what="1.11.1"
if [ -n "${BS_OLD:-}" ]; then cp "$BS_OLD" "$OLD"; what=$BS_OLD
elif ! git -C "$HERE" show d097e2d:plugin/scripts/build-slot >"$OLD" 2>/dev/null; then cp "$BS" "$OLD"; what="this script, 1.11.1 is not in this checkout"; fi
holder; scene mixed "$LIVE"
BS="$OLD" call o1 "$ABLE"; P1=$CPID
call q1 "$ABLE" --quick; P2=$CPID
BS="$OLD" call o2 "$ABLE"; P3=$CPID
call n1 "$ABLE"; P4=$CPID
free; ends 60 "$P1"; r1=$?; ends 60 "$P2"; r2=$?; ends 60 "$P3"; r3=$?; ends 60 "$P4"; r4=$?
if [ "$r1$r2$r3$r4" = 0000 ] && [ "$(ran)" = "q1 o1 o2 n1 " ] && [ ! -s "$Q/over.log" ] && [ -z "$(left)" ]; then
  ok "older copies of build-slot in the queue give a quick call the same place ($what)"
else
  bad "mixed versions ($what)" "rc=$r1$r2$r3$r4 ran=$(ran) overlap=$(grep -c . "$Q/over.log") left=$(left) err=$(cat "$Q/o1.err")"
fi

# 67, 68. The cap. Nothing runs beside the command, so a long one is reported when
#     it ends, and build-slot has given the lock back by then: this date notes
#     what it sees once the command is done. The directory has a backslash and an
#     n in its name, which must not become two lines in the log.
QLOG="$BUILD_SLOT_MARKERS/skylence-build-quick.$(id -u).log"
QDIR="$TMP/end/"'my\ntree'
mkdir -p "$QDIR"
printf '#!/bin/sh\nif [ -e "$Q/done" ]; then [ -e "$Q/lock" ] && echo held || echo free; fi >>"$Q/date.log"\nexec %s "$@"\n' "$(command -v date)" >"$TMP/end/date"
printf '#!/bin/sh\necho x >"$Q/started"; n=0; until [ -e "$Q/go" ] || [ $n -ge 100 ]; do n=$((n + 1)); sleep 0.2; done\n: >"$Q/done"; exit 7\n' >"$TMP/end/job.sh"
chmod +x "$TMP/end/date" "$TMP/end/job.sh"
quick() { # CAP: a quick job.sh with a directory and an argument, in CPID
  rm -f "$QLOG"
  ( cd "$QDIR" && Q="$Q" PATH="$TMP/end:$PATH" BUILD_SLOT_QUICK_CAP="$1" BUILD_SLOT_LOCK="$Q/lock" exec $BS_SH "$BS" --quick "$TMP/end/job.sh" /home/nobody/part --token=x ) >/dev/null 2>"$Q/q.err" & CPID=$!
  PIDS="$PIDS $CPID"
  within 10 test -s "$Q/started"
}
scene cap; rm -rf "$Q/lock"
quick 1
sleep 3
beside=$(pgrep -P "$CPID" | grep -c .); early=$(cat "$Q/q.err" "$QLOG" 2>/dev/null)
: >"$Q/go"; ends 20 "$CPID"; r1=$?
if [ "$r1" = 7 ] && [ "$beside" = 1 ] && [ -z "$early" ] && [ -z "$(left)" ]; then
  ok "a quick command past the cap runs to its end with nothing beside it, its exit code is kept"
else
  bad "cap" "rc=$r1 children=$beside early=$early left=$(left)"
fi
if [ "$(grep -c . "$Q/q.err")" = 1 ] && grep -qE '^build-slot: this --quick command ran [0-9]+ s, more than 1 s' "$Q/q.err" && ! grep -q 'nobody\|token\|tree' "$Q/q.err" && [ "$(sort -u "$Q/date.log" 2>/dev/null)" = free ]; then
  ok "then one line on stderr, after the lock is given back"
else
  bad "cap, said" "err=$(cat "$Q/q.err") lock=$(tr '\n' ' ' <"$Q/date.log")"
fi
if [ "$(grep -c . "$QLOG" 2>/dev/null)" = 1 ] && grep -qE "^20[0-9-]+T[0-9:]+Z [0-9]+s pid $CPID my\\\\ntree job\.sh part$" "$QLOG"; then
  ok "and one in the log of this user: time, seconds, pid, directory name, program and first argument"
else
  bad "misclassified log" "log=$(cat "$QLOG" 2>/dev/null)"
fi
scene short; rm -rf "$Q/lock"
quick 60
: >"$Q/go"; ends 20 "$CPID"; r1=$?
if [ "$r1" = 7 ] && [ ! -s "$Q/q.err" ] && [ ! -e "$QLOG" ] && [ -z "$(left)" ]; then
  ok "a quick command below the cap: nothing said, nothing logged"
else
  bad "below the cap" "rc=$r1 err=$(cat "$Q/q.err") log=$(cat "$QLOG" 2>/dev/null) left=$(left)"
fi

# 69. A command that ends at once, 50 times: none hangs, each gives the lock back.
#     This hung with a second process beside the command (PR 62 review, C1).
for shell in dash sh; do
  command -v "$shell" >/dev/null || continue
  for c in nosuchcmd-x true; do
    scene "atonce-$shell-$c"; rm -rf "$Q/lock"
    want=0; [ "$c" = true ] || want=127
    n=0; why=""
    while [ $n -lt 50 ] && [ -z "$why" ]; do
      n=$((n + 1))
      BUILD_SLOT_LOCK="$Q/lock" limit 10 "$shell" "$BS" --quick "$c" >/dev/null 2>&1; r1=$?
      [ "$r1" = "$want" ] && [ -z "$(left)" ] || why="run $n: rc=$r1 left=$(left)"
    done
    [ -z "$why" ] && ok "$shell, --quick $c: 50 runs end with $want and leave no lock" || bad "$shell, --quick $c" "$why"
  done
done

# 70. TERM just after the lock is taken. A date that takes a second while the lock
#     exists makes room for it, if there is a date between lock and command.
mkdir -p "$TMP/slowdate"
printf '#!/bin/sh\n[ ! -e "$Q/lock/pid" ] || sleep 1\nexec %s "$@"\n' "$(command -v date)" >"$TMP/slowdate/date"
chmod +x "$TMP/slowdate/date"
scene early; rm -rf "$Q/lock"
Q="$Q" PATH="$TMP/slowdate:$PATH" BUILD_SLOT_LOCK="$Q/lock" $BS_SH "$BS" --quick sh -c '[ -e "$Q/lock/pid" ] && echo with >>"$Q/ran.log" || echo without >>"$Q/ran.log"; sleep 1' >/dev/null 2>"$Q/q.err" & W=$!
PIDS="$PIDS $W"
within 10 test -s "$Q/lock/pid"; sleep 0.3
kill -TERM "$W" 2>/dev/null; ends 20 "$W"
if [ "$(ran)" = "with " ] && [ -z "$(left)" ]; then
  ok "TERM just after the lock is taken: the command does not run without the lock"
else
  bad "early TERM" "ran=$(ran) left=$(left) err=$(cat "$Q/q.err")"
fi

# 71. Something else than a file at the name of the log: /tmp is shared. Nothing
#     is written through it, nothing hangs, and stderr says so.
for kind in fifo symlink dangling; do
  scene "log-$kind"; rm -rf "$Q/lock"; rm -f "$QLOG"; echo keep >"$Q/victim"
  case $kind in fifo) mkfifo "$QLOG" ;; symlink) ln -s "$Q/victim" "$QLOG" ;; dangling) ln -s "$Q/nothing" "$QLOG" ;; esac
  BUILD_SLOT_QUICK_CAP=0 BUILD_SLOT_LOCK="$Q/lock" limit 20 $BS_SH "$BS" --quick sh -c 'sleep 2; exit 7' >/dev/null 2>"$Q/q.err"; r1=$?
  if [ "$r1" = 7 ] && [ "$(cat "$Q/victim")" = keep ] && [ ! -e "$Q/nothing" ] && [ "$(grep -c 'cannot log' "$Q/q.err")" = 1 ] && [ -z "$(left)" ]; then
    ok "the log is a $kind: not written, said so, exit code kept"
  else
    bad "log is a $kind" "rc=$r1 victim=$(cat "$Q/victim") made=$(ls "$Q/nothing" 2>/dev/null) left=$(left) err=$(cat "$Q/q.err")"
  fi
  rm -f "$QLOG"
done

# 72. Nobody reads stderr any more: the exit code is still the command's, and the
#     line that could not be written turns up neither on stdout nor in the log.
scene deaf; rm -rf "$Q/lock"
{ BUILD_SLOT_QUICK_CAP=0 BUILD_SLOT_LOCK="$Q/lock" limit 20 $BS_SH "$BS" --quick sh -c 'sleep 2; exit 7' 2>&1 >"$Q/out"; echo $? >"$Q/rc"; } | true
if [ "$(cat "$Q/rc")" = 7 ] && [ ! -s "$Q/out" ] && [ "$(grep -c . "$QLOG" 2>/dev/null)" = 1 ] && ! grep -q build-slot: "$QLOG" && [ -z "$(left)" ]; then
  ok "stderr is closed at the other end: exit code kept, still logged"
else
  bad "closed stderr" "rc=$(cat "$Q/rc") out=$(cat "$Q/out") log=$(cat "$QLOG" 2>/dev/null) left=$(left)"
fi
echo
echo "build-slot lock: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
