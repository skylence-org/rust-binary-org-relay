#!/bin/sh
# lane-sweep.test.sh: scripts/lane-sweep over throwaway boards, a throwaway home, a made-up
# process list and a throwaway stand-in for /private/tmp. It never touches the real ones:
# LANE_SWEEP_TEST_ROOT, _HOME, _PS and _LSOF move all of them, and the first check is that
# the script sees them moved. No herdr, no key, no network, no launchctl.
#
# Run: sh plugin/tests/clean/lane-sweep.test.sh
# lane-sweep runs under the shell this suite was started with; LS_SH names another one.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
SWEEP="$PLUGIN/scripts/lane-sweep"
if [ -z "${LS_SH:-}" ]; then
  LS_SH=$(ps -o comm= -p $$ 2>/dev/null); LS_SH=${LS_SH##*/}
  case "$LS_SH" in dash|bash) ;; *) LS_SH=sh ;; esac
fi
TMP=$(mktemp -d) || exit 1
T=$(cd "$TMP" && pwd -P)
case "$T" in ""|/|/private/tmp/*) echo "FAIL temp root '$T' is under the real /private/tmp: set TMPDIR to another place"; exit 1 ;; esac
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT
unset CDPATH HERDR_ORG_ROOT LANE_SWEEP_STDOUT_IS_LOG
HOME="$T/home"; LANE_SWEEP_TEST_ROOT="$T/sys"; LANE_SWEEP_TEST_HOME="$T/home"; LANE_SWEEP_TEST_PS="$T/ps"; LANE_SWEEP_TEST_LSOF="$T/lsof"
export HOME LANE_SWEEP_TEST_ROOT LANE_SWEEP_TEST_HOME LANE_SWEEP_TEST_PS LANE_SWEEP_TEST_LSOF
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
ME=$(id -u)
PT="$T/sys/private/tmp"; SC="$PT/claude-$ME/s"; ORG="$HOME/.herdr-org"; CL="$HOME/.claude"
mkdir -p "$SC" "$ORG/one/todos" "$ORG/one/pads" "$ORG/two/todos" "$CL/sessions" "$CL/projects/p" "$HOME/.skylence" "$T/bin"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }
sweep() { OUT=$($LS_SH "$SWEEP" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
said() { printf '%s\n%s\n' "$OUT" "$ERR" | grep -qF -- "$1"; }
yes() { d=$1; shift; if "$@"; then ok "$d"; else bad "$d" "rc=$RC out=$OUT err=$ERR"; fi; }

# Nothing runs before this: the roots are the temp ones.
: >"$T/ps"; : >"$T/lsof"
sweep --roots
if [ "$OUT" = "tmp=$PT
home=$HOME
ps=$T/ps
lsof=$T/lsof
uid=$ME" ]; then ok "the script sees the temp roots ($LS_SH)"; else echo "FAIL the script does not see the temp roots, nothing was run: $OUT $ERR"; exit 1; fi
OUT=$(unset LANE_SWEEP_TEST_PS; $LS_SH "$SWEEP" --roots 2>&1); RC=$?; ERR=""
yes "three of the four: exit 2" [ "$RC" = 2 ]

# --- what the cases are made of ----------------------------------------------------
old() { find "$@" -exec touch -h -t 202001010000 {} +; }
todo() { printf -- '---\nid: %s\ntitle: t\nstatus: %s\n---\n\n%s\n' "$2" "$3" "${4:-}" >"$ORG/$1/todos/$2.md"; }   # BOARD SLUG STATUS [TEXT]
proc() { printf 'c %s %s Sun Dec 27 10:19:00 2026 %s\na %s 1 %s %s\n' "$1" "$ME" "$2" "$1" "$ME" "$2 ${3:-}" >>"$T/ps"; }   # PID COMMAND [ARGUMENTS]
works() { printf 'p%s\nR1\nfcwd\nn%s\n' "$1" "$2" >>"$T/lsof"; }   # PID DIR
opens() { printf 'p%s\nR1\nfcwd\nn/\nf1\nn%s\nf2\nn/dev/null\nf3\nn*:80\n' "$1" "$2" >>"$T/lsof"; }   # PID FILE
U=00000000-0000-4000-8000-0000000000
session() { printf '{"pid":%s,"sessionId":"%s","cwd":"/x","procStart":"%s","bridgeSessionId":"session_1"}\n' "$1" "$2" "${3:-Sun Dec 27 10:19:00 2026}" >"$CL/sessions/$1.json"; }   # PID ID [START]
script() { printf '{"text":"Scratchpad: /private/tmp/claude-%s/s/%s/scratchpad"}\n' "$ME" "$2" >"$CL/projects/p/$1.jsonl"; }   # ID NUMBER
parked() { printf 'l\tl\t%s\t/x\tw1:p1\t2026-12-25T19:12:16Z\t%s\t--model x\n' "$1" "${2:-parked}" >>"$ORG/one/sessions.tsv"; }   # ID [STATE]
# A clean start: one running claude (number 100), a todo that is complete, one that is
# not, and one path of each class that goes: A1 and B1.
A1="$SC/900"; B1="$PT/done-lane_log"
fresh() {
  chmod -R u+rwx "$PT" "$ORG" "$CL" "$HOME/.skylence" 2>/dev/null
  rm -rf "$PT" "$ORG/one" "$ORG/two" "$ORG/sweep.log" "$CL" "$HOME/.skylence"
  mkdir -p "$SC" "$ORG/one/todos" "$ORG/one/pads" "$ORG/two/todos" "$CL/sessions" "$CL/projects/p" "$HOME/.skylence"
  echo "c 1 0 Sun Dec 20 10:00:00 2026 /sbin/launchd" >"$T/ps"
  : >"$T/lsof"; works 70 /; works 71 /x
  proc 70 /bin/zsh; proc 71 claude; session 71 "${U}71"; script "${U}71" 100
  todo one done-lane complete; todo two open-lane in_progress
  mkdir -p "$A1/scratchpad"; echo x >"$A1/scratchpad/f"; a 100; echo x >"$B1"; old "$PT"
}
gone() { ! { [ -e "$1" ] || [ -L "$1" ]; }; }
# kept DESC PATH REASON: --delete leaves PATH and says why; A1 and B1 go all the same.
kept() {
  sweep --delete
  if [ "$RC" = 0 ] && ! gone "$2" && printf '%s\n' "$OUT" | grep -F -- "kept: $2: " | grep -qF -- "$3" && gone "$A1" && gone "$B1"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
# skipped DESC REASON: nothing of class A goes, and the run says so; B1 goes.
skipped() {
  sweep --delete
  if [ "$RC" = 0 ] && [ -f "$A1/scratchpad/f" ] && [ -d "$SC/100" ] && printf '%s\n' "$OUT" | grep '^class A is skipped' | grep -qF -- "$2" && gone "$B1"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
# goes DESC PATH...: --delete takes them.
goes() {
  d=$1; shift; sweep --delete; g_no=""
  for p in "$@"; do gone "$p" || g_no="$g_no $p"; done
  if [ "$RC" = 0 ] && [ -z "$g_no" ]; then ok "$d"; else bad "$d" "still there:$g_no rc=$RC out=$OUT err=$ERR"; fi
}
a() { mkdir -p "$SC/$1/scratchpad"; echo x >"$SC/$1/scratchpad/f"; }   # another scratch dir, not aged yet
b() { B2="$PT/done-lane-$1"; mkdir -p "$B2"; echo x >"$B2/f"; }   # another path of class B, not aged yet

# stays DESC PATH: --delete leaves PATH, which is of no class; A1 and B1 go.
stays() { sweep --delete; if [ "$RC" = 0 ] && ! gone "$2" && gone "$A1" && gone "$B1"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi; }
ago() { perl -e '$t = time - $ARGV[0] * 60; utime $t, $t, $ARGV[1]' "$1" "$2"; }   # MINUTES FILE
# A parked session, the file of the paused agents, a program that stands in for another one.
P="${U}81"
paused() { printf '{"result":{"agents":[{"agent_session":{"kind":"id","value":"%s"}}]}}\n' "$1" >"$CL/herdr-paused-agents.json"; }
# nothing DESC REASON: a run in which nothing goes, and that says so.
nothing() { sweep --delete; if [ "$RC" = 0 ] && [ -d "$A1" ] && [ -f "$B1" ] && said "$2"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi; }
REAL=$PATH; LS=$(command -v ls)
stub() { printf '#!/bin/sh\n%s\n' "$2" >"$T/bin/$1"; chmod +x "$T/bin/$1"; }
# B2 with a git tree R in it, whose only commit is pushed.
repo() { b "$1"; R="$B2/deep/repo"; mkdir -p "$R"; git init -q -b main "$R"; echo a >"$R/a"; echo o >"$R/.gitignore"; git -C "$R" add a .gitignore; git -C "$R" commit -q -m x; git -C "$R" update-ref refs/remotes/origin/main HEAD; }
mkdir "$T/target"; echo t >"$T/target/f"   # what links point to

echo "--- a list run -----------------------------------------------------------------"
fresh
git init -q -b main "$PT/done-lane.git-src"; echo a >"$PT/done-lane.git-src/a"; git -C "$PT/done-lane.git-src" add a; git -C "$PT/done-lane.git-src" commit -q -m x
git -C "$PT/done-lane.git-src" update-ref refs/remotes/origin/main HEAD
mkdir -p "$PT/other-stuff" "$PT/other_more"; echo x >"$PT/other-stuff/f"; mkdir "$PT/unrelated-young"; echo y >"$PT/unrelated-young/f"
ln -s "$T/home" "$PT/done-lane_link"; old "$PT" "$HOME"; touch "$PT/unrelated-young/f"
tree() { find "$T/sys" "$HOME" -exec ls -ldn {} + | sort; find "$T/sys" "$HOME" -type f -exec cksum {} + | sort; }
before=$(tree); sweep; after=$(tree)
[ "$before" = "$after" ] && ok "it changes nothing on disk: the same tree, dates and bytes" || bad "list changes the disk" "$(printf '%s\n%s\n' "$before" "$after" | sort | uniq -u)"
{ [ "$RC" = 0 ] && said "  A  $A1" && said "  B  $B1" && said "would delete 3 path(s)"; } && ok "it names both classes with a size, exit 0" || bad "list" "rc=$RC $OUT $ERR"
printf '%s\n' "$OUT" | grep -qE ' 2 x  other\.\.\.$' && ok "what is old and in no class is reported in groups" || bad "report" "$OUT"
said unrelated && bad "report young" "$OUT" || ok "what is young is not reported"
i=0; while [ "$i" -lt 12 ]; do i=$((i + 1)); mkdir "$PT/g$i"; dd if=/dev/zero of="$PT/g$i/f" bs=1024 count=$((i * 8)) 2>/dev/null; done; old "$PT"/g*; sweep
[ "$(printf '%s\n' "$OUT" | grep -c ' x  .*\.\.\.$')" = 10 ] && printf '%s\n' "$OUT" | grep ' x  ' | head -1 | grep -q ' g12\.\.\.$' && ok "ten groups, the biggest first" || bad "ten groups" "$OUT"

echo "--- a delete run ---------------------------------------------------------------"
fresh; mkdir -p "$PT/done-lane" "$PT/done-lane.d/ro" "$PT/nothing-of-ours"; echo x >"$PT/done-lane.d/ro/f"; ln -s "$T/target" "$PT/done-lane.d/link"; old "$PT"; chmod 555 "$PT/done-lane.d/ro"
goes "both classes go, a read-only dir too" "$A1" "$B1" "$PT/done-lane" "$PT/done-lane.d"
{ [ -d "$PT/nothing-of-ours" ] && [ -f "$T/target/f" ]; } && ok "nothing else goes, and the target of a link stays" || bad "too much" "$OUT"
[ "$(grep -c ' deleted .* class [AB]$' "$ORG/sweep.log")" = 4 ] && grep -qE "^20[0-9-]+T[0-9:]+Z deleted [0-9.]+ [KMG]B $A1 class A\$" "$ORG/sweep.log" && ok "one line per deletion in the log: time, size, path, class" || bad "log lines" "$(cat "$ORG/sweep.log")"
[ "$(tail -1 "$ORG/sweep.log" | grep -c ' run: deleted 4 path(s), ')" = 1 ] && ok "and one line for the run" || bad "log run" "$(cat "$ORG/sweep.log")"
sweep --delete; { [ "$RC" = 0 ] && [ "$(wc -l <"$ORG/sweep.log" | tr -d ' ')" = 6 ] && tail -1 "$ORG/sweep.log" | grep -q ' run: deleted 0 path(s), '; } && ok "a run with nothing to delete has its line too" || bad "log empty run" "$(cat "$ORG/sweep.log")"
fresh; LANE_SWEEP_STDOUT_IS_LOG=1 $LS_SH "$SWEEP" --delete >"$ORG/sweep.log" 2>&1; [ "$(grep -c "deleted .* $A1 class A" "$ORG/sweep.log")" = 1 ] && ok "from the LaunchAgent each line is in the log once" || bad "nightly log" "$(cat "$ORG/sweep.log")"
fresh; mkdir "$ORG/sweep.log"; sweep --delete; { [ "$RC" = 2 ] && [ -d "$A1" ] && [ -f "$B1" ]; } && ok "no log, no delete: exit 2" || bad "no log" "rc=$RC $OUT $ERR"; rmdir "$ORG/sweep.log"
if [ "$ME" = 0 ]; then ok "SKIP a delete that fails: root deletes everything"; else
  fresh; chmod 555 "$PT"; sweep --delete; chmod 755 "$PT"
  { [ "$RC" = 1 ] && [ -f "$B1" ] && gone "$A1" && said "NOT deleted: $B1" && said "not deleted 1"; } && ok "a delete that fails: said, exit 1" || bad "failed delete" "rc=$RC $OUT $ERR"
fi

echo "--- the classes ----------------------------------------------------------------"
fresh; mkdir -p "$SC/12ab" "$SC/-5" "$PT/claude-$ME/-Users-x"; old "$PT"; stays "A: only digits" "$SC/12ab"
{ [ -d "$SC/-5" ] && [ -d "$PT/claude-$ME/-Users-x" ]; } && ok "A: nothing else of a Claude dir" || bad "claude dir" "$OUT"
fresh; mkdir "$PT/done-lanes" "$PT/x-done-lane"; old "$PT"; stays "B: the slug has to end there" "$PT/done-lanes"
[ -d "$PT/x-done-lane" ] && ok "B: the slug has to stand at the start" || bad "slug start" "$OUT"
fresh; todo one ab-cd complete; mkdir "$PT/ab-cd_x"; old "$PT"; stays "B: a slug of 5 characters does not count" "$PT/ab-cd_x"
fresh; todo one ab-cde complete; mkdir "$PT/ab-cde_x"; old "$PT"; goes "B: one of 6 does" "$PT/ab-cde_x"
fresh; for s in coverage memory messages; do todo one "$s" complete; done; mkdir "$PT/coverage" "$PT/memory-notes"; echo x >"$PT/messages.db"; old "$PT"; stays "B: a slug that is one plain word does not count" "$PT/coverage"
{ [ -d "$PT/memory-notes" ] && [ -f "$PT/messages.db" ]; } && ok "nor when more stands behind it" || bad "plain word" "$OUT"
for s in pending in_progress blocked verified; do fresh; todo one other-lane "$s"; mkdir "$PT/other-lane_x"; old "$PT"; stays "B: a todo that is $s does not count" "$PT/other-lane_x"; done
fresh; todo two done-lane-b in_progress; b b_log; old "$PT"; kept "B: a longer slug that is not complete keeps its own" "$B2" "the todo done-lane-b is not complete"
fresh; todo one twice-lane complete; todo two twice-lane pending; mkdir "$PT/twice-lane"; old "$PT"; kept "B: complete on one board, open on another" "$PT/twice-lane" "the todo twice-lane is not complete"
fresh; todo one body-lane in_progress "status: complete"; mkdir "$PT/body-lane"; old "$PT"; stays "B: a status in the text does not count" "$PT/body-lane"
fresh; todo one real-lane complete; mv "$ORG/one/todos/real-lane.md" "$ORG/one/todos/copy-lane.md"; mkdir "$PT/copy-lane"; old "$PT"; stays "B: a file with another id is no complete todo" "$PT/copy-lane"

echo "--- guard 1: age ---------------------------------------------------------------"
fresh; b deep; mkdir -p "$B2/a/b"; echo x >"$B2/a/b/f"; old "$PT"; ago 60 "$B2/a/b/f"; kept "a young file deep in an old dir" "$B2" "newer than 2 days"
fresh; mkdir "$SC/901"; echo x >"$SC/901/f"; old "$PT"; ago 60 "$SC/901/f"; kept "the same in class A" "$SC/901" "newer than 2 days"
fresh; b edge; old "$PT"; ago 2870 "$B2/f"; kept "ten minutes under 2 days" "$B2" "newer than 2 days"
fresh; b edge; old "$PT"; ago 2890 "$B2/f"; goes "ten minutes over 2 days" "$B2"
fresh; b five; old "$PT"; ago 5760 "$B2/f"; sweep --days 5 --delete; { [ -d "$B2" ] && gone "$B1"; } && ok "--days 5 keeps what is 4 days old" || bad "days 5" "rc=$RC $OUT $ERR"
if [ "$ME" = 0 ]; then ok "SKIP unreadable part: root reads everything"; else
  fresh; b dark; mkdir "$B2/in"; echo x >"$B2/in/f"; old "$PT"; chmod 000 "$B2/in"; kept "a part that cannot be read" "$B2" "a part of it cannot be read"
fi

echo "--- guard 2: running sessions ---------------------------------------------------"
fresh; kept "a scratch dir that a running session names" "$SC/100" "a running or parked session names it"
fresh; mkdir -p "$CL/projects/p/${U}71/subagents"; a 101; echo "see /tmp/claude-$ME/s/101/x" >"$CL/projects/p/${U}71/subagents/a.jsonl"; old "$PT"; kept "one that its subagent names" "$SC/101" "session names it"
fresh; session 99 "${U}99"; script "${U}99" 102; a 102; old "$PT"; goes "a session file whose pid is dead protects nothing" "$SC/102"
fresh; session 99 "${U}99"; script "${U}99" 102; proc 99 /usr/bin/vim; sed -i.bak '/^c 99/s/10:19:00/11:11:11/' "$T/ps"; a 102; old "$PT"; goes "nor one whose pid another program has now" "$SC/102"
fresh; session 99 "${U}99"; script "${U}99" 102; proc 99 /opt/renamed; a 102; old "$PT"; kept "a claude by another name, with the start of its file" "$SC/102" "session names it"
fresh; proc 99 /usr/local/bin/claude; skipped "a running claude without a session file" "the running claude 99 has no session file that fits"
fresh; proc 99 claude; session 99 "${U}99" "Sat Dec 26 01:00:00 2026"; script "${U}99" 102; skipped "one whose file is of an earlier process" "the running claude 99"
fresh; proc 99 claude; echo '{"pid":99' >"$CL/sessions/99.json"; skipped "one whose file has no id" "the running claude 99"
fresh; proc 99 "/x y/share/claude/versions/2.1.358"; skipped "a claude started by its version" "the running claude 99"
fresh; proc 99 "claude --resume x"; skipped "a claude with arguments in its name" "the running claude 99"
fresh; proc 99 node; echo "a 99 1 $ME node /opt/bin/claude --x" >>"$T/ps"; skipped "a claude that runs in node" "the running claude 99"
fresh; proc 99 node "/x/@anthropic-ai/claude-agent-sdk/cli.js"; skipped "one of the agent sdk" "the running claude 99"
fresh; proc 99 node; echo "a 99 1 $ME node server.js" >>"$T/ps"; goes "another node program does not count" "$A1"
fresh; echo "c 99 $((ME + 1)) Sun Dec 27 10:19:00 2026 claude" >>"$T/ps"; goes "nor the claude of another user" "$A1"
fresh; proc 99 claude; session 99 "${U}99"; skipped "a running session without a transcript" "the running session ${U}99 has no transcript"
fresh; proc 99 claude; session 99 "${U}99"; echo '{}' >"$CL/projects/p/${U}99.jsonl"; skipped "a transcript that names no scratch dir" "names no scratch dir"
if [ "$ME" = 0 ]; then ok "SKIP unreadable transcripts: root reads everything"; else
  fresh; chmod 000 "$CL/projects/p/${U}71.jsonl"; skipped "a transcript that cannot be read" "cannot be read"
  fresh; mkdir "$CL/projects/q"; chmod 000 "$CL/projects/q"; skipped "a project dir that cannot be read" "$CL/projects/q cannot be read"
  fresh; chmod 000 "$CL/sessions/71.json"; skipped "a session file that cannot be read" "the running claude 71"
fi

fresh; mkdir -p "$SC/107/scratchpad"; old "$PT"; kept "a scratch dir without a file, as a resumed session has it" "$SC/107" "there is no file in it"

echo "--- guard 3: parked sessions ----------------------------------------------------"
fresh; parked "$P"; script "$P" 103; a 103; old "$PT"; kept "a scratch dir that a parked session names" "$SC/103" "session names it"
fresh; parked "$P" closed; script "$P" 103; a 103; old "$PT"; goes "a closed one protects nothing" "$SC/103"
fresh; parked "$P"; parked "${U}82"; goes "a parked session whose transcript is gone does not hold up class A" "$A1"
yes "the run counts them in one line" said "parked sessions without a transcript, they protect nothing: 2"
fresh; parked "no-id"; skipped "a parked row without an id" "has the id 'no-id'"
fresh; echo "half a line" >"$ORG/one/sessions.tsv"; skipped "a sessions.tsv that is broken" "sessions.tsv has a line that is no session"
fresh; paused "$P"; script "$P" 104; a 104; old "$PT"; kept "a scratch dir of a paused agent" "$SC/104" "session names it"
fresh; printf '{"result":{"agents":[{"agent_session":{"value":"%s"}},' "$P" >"$CL/herdr-paused-agents.json"; skipped "a paused file that is cut off" "is no whole JSON"
fresh; paused ""; skipped "a paused file with a session without an id" "has sessions without an id"
fresh; echo '{"result":{"agents":[]}}' >"$CL/herdr-paused-agents.json"; goes "a paused file without agents" "$A1"
if [ "$ME" = 0 ]; then ok "SKIP unreadable lists: root reads everything"; else
  fresh; parked "$P"; chmod 000 "$ORG/one/sessions.tsv"; skipped "a sessions.tsv that cannot be read" "sessions.tsv cannot be read"
  fresh; paused "$P"; chmod 000 "$CL/herdr-paused-agents.json"; skipped "a paused file that cannot be read" "herdr-paused-agents.json cannot be read"
  fresh; parked "$P"; script "$P" 103; chmod 000 "$CL/projects/p/$P.jsonl"; skipped "the transcript of a parked session that cannot be read" "the transcript of the parked session $P cannot be read"
fi

echo "--- guard 4: named somewhere ------------------------------------------------------"
fresh; b note; todo two open-lane in_progress "see $B2/f"; old "$PT"; kept "an open todo names something in it" "$B2" "named by two/todos/open-lane.md"
fresh; b note; todo two open-lane in_progress "see /tmp/done-lane-note."; old "$PT"; kept "an open todo names it by /tmp" "$B2" "named by two/todos/open-lane.md"
fresh; b note; todo two open-lane in_progress "rm /private/tmp/done-lane-n*"; old "$PT"; kept "an open todo names it by a pattern" "$B2" "named by the pattern /tmp/done-lane-n*"
fresh; a 105; todo two open-lane in_progress "log in /private/tmp/claude-$ME/s/105/scratchpad"; old "$PT"; kept "class A: an open todo names it" "$SC/105" "named by two/todos/open-lane.md"
fresh; b note; mkdir "$ORG/one/pads/sub"; echo "keep $B2" >"$ORG/one/pads/sub/p.md"; old "$PT"; kept "a pad names it" "$B2" "named by one/pads/sub/p.md"
fresh; b note; printf 'SQLite\000\001x\000see %s\000\002' "$B2" >"$HOME/.skylence/skylore.db"; old "$PT"; kept "the skylore database names it" "$B2" "named by skylore.db"
fresh; b note; printf 'x\000see %s\000' "$B2" >"$HOME/.skylence/skylore.db-wal"; old "$PT"; kept "its write-ahead log names it" "$B2" "named by skylore.db-wal"
fresh; b note; todo one said-lane complete "see $B2"; todo two open-lane in_progress "see $B2-more and $PT/done-lane-notes"; old "$PT"; goes "a complete todo, or a longer name, does not keep it" "$B2"
if [ "$ME" = 0 ]; then ok "SKIP unreadable names: root reads everything"; else
  fresh; echo x >"$HOME/.skylence/skylore.db"; chmod 000 "$HOME/.skylence/skylore.db"; nothing "a database that cannot be read keeps everything" "skylore.db cannot be read"
  fresh; chmod 000 "$ORG/two/todos/open-lane.md"; nothing "so does a todo" "nothing may go: a todo cannot be read"
  fresh; echo x >"$ORG/one/pads/p.md"; chmod 000 "$ORG/one/pads/p.md"; nothing "and a pad" "cannot be read"
  fresh; chmod 000 "$ORG/two"; nothing "and a board" "nothing may go: $ORG/two cannot be read"
fi

echo "--- guard 5: the path ---------------------------------------------------------------"
fresh; ln -s "$T/target" "$PT/done-lane_link"; old "$PT"; kept "a link" "$PT/done-lane_link" "is a link"
fresh; ln -s "$T/target" "$SC/106"; old "$PT"; kept "a link in class A" "$SC/106" "is a link"
fresh; b fifo; mkfifo "$B2/p"; old "$PT"; kept "a pipe in it" "$B2" "is a socket, a pipe or a device"
fresh; b sock; ( cd "$B2" && perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => "s", Listen => 1) or die' ); old "$PT"; kept "a socket in it" "$B2" "is a socket, a pipe or a device"
fresh; todo one skylence-build complete; todo one lima-lane complete; todo one com.a-lane complete; todo one skycastle-lane complete; mkdir "$PT/skylence-build.lock" "$PT/lima-lane" "$PT/com.a-lane" "$PT/skycastle-lane"; old "$PT"; kept "a name that all lanes share" "$PT/skylence-build.lock" "all lanes share it"
{ [ -d "$PT/lima-lane" ] && [ -d "$PT/com.a-lane" ] && [ -d "$PT/skycastle-lane" ] && [ "$(printf '%s\n' "$OUT" | grep -c 'its name is not one of ours')" = 3 ]; } && ok "names of other programs" || bad "other programs" "$OUT"
fresh; b holds; mv "$ORG/two" "$B2/board"; ln -s "$B2/board" "$ORG/two"; old "$PT"; kept "a board lies in it" "$B2" "a board lies in it"; rm "$ORG/two"
fresh; b vol; mkdir "$B2/m"; old "$PT"; stub mount "echo 'disk on $B2/m (apfs)'"; PATH="$T/bin:$REAL"; kept "a volume mounted in it" "$B2" "a volume is mounted there"; PATH=$REAL; rm "$T/bin/mount"
# A file of another user takes root to make, so here the caller is somebody else.
other() { echo "a 97 1 $((ME + 1)) sh" >>"$T/ps"; }   # the caller needs a process
fresh; other; stub id "echo $((ME + 1))"; PATH="$T/bin:$REAL"; sweep --delete; { [ -f "$B1" ] && said "kept: $B1: $B1 belongs to another user"; } && ok "a path of another user" || bad "other user" "rc=$RC $OUT $ERR"
stub ls "case \"\$1\" in -ldn) $LS \"\$@\" | sed 's/ $ME / $((ME + 1)) /' ;; *) exec $LS \"\$@\" ;; esac"
fresh; other; b theirs; old "$PT"; sweep --delete; { [ -d "$B2" ] && said "kept: $B2: $B2 belongs to another user"; } && ok "a file of another user in it" || bad "other user inside" "rc=$RC $OUT $ERR"
PATH=$REAL; rm "$T/bin/id"
stub ls "case \"\$1 \$3\" in '-ldn $SC') echo 'drwxr-xr-x 3 $((ME + 1)) 0 96 Jan 1 2020 s' ;; *) exec $LS \"\$@\" ;; esac"
fresh; PATH="$T/bin:$REAL"; sweep --delete; PATH=$REAL; { [ -d "$A1" ] && gone "$B1" && said "kept: $A1: $SC belongs to another user"; } && ok "a folder of another user above it" || bad "other user above" "rc=$RC $OUT $ERR"
rm "$T/bin/ls"

fresh; repo git; echo ignored >"$R/o"; old "$PT"; goes "a git tree with everything pushed" "$B2"
fresh; repo git; echo b >>"$R/a"; old "$PT"; kept "a change that is not committed" "$B2" "has work that is not committed"
fresh; repo git; echo b >"$R/new"; old "$PT"; kept "a file that git does not know" "$B2" "has work that is not committed"
fresh; repo git; git -C "$R" commit -q --allow-empty -m y; old "$PT"; kept "a commit that is not pushed" "$B2" "has work that is not pushed"
fresh; repo git; git -C "$R" checkout -q -b side; git -C "$R" commit -q --allow-empty -m y; git -C "$R" checkout -q main; old "$PT"; kept "one on another branch" "$B2" "has work that is not pushed"
fresh; repo git; git -C "$R" checkout -q --detach; git -C "$R" commit -q --allow-empty -m y; old "$PT"; kept "one on no branch" "$B2" "has work that is not pushed"
fresh; repo git; git -C "$R" commit -q --allow-empty -m y; git -C "$R" reset -q --hard HEAD~1; old "$PT"; kept "a commit that only the reflog has" "$B2" "has work that is not pushed"
fresh; repo git; echo b >>"$R/a"; git -C "$R" stash -q; old "$PT"; kept "a stash" "$B2" "has work that is not pushed"
fresh; repo git; git clone -q --bare "$R" "$B2/bare"; rm -rf "$R"; old "$PT"; kept "a bare repo" "$B2" "has work that is not pushed"
fresh; repo git; echo "ref: broken" >"$R/.git/HEAD"; old "$PT"; kept "a git tree that git cannot read" "$B2" "git cannot read"
fresh; repo git; git -C "$R" worktree add -q --detach "$T/wt" 2>/dev/null; old "$PT"; kept "a git tree with a worktree elsewhere" "$B2" "has a worktree elsewhere"; rm -rf "$T/wt"
fresh; git init -q "$PT/done-lane-empty"; old "$PT"; goes "a git tree without a commit or a file" "$PT/done-lane-empty"

echo "--- guard 7: running processes -------------------------------------------------------"
fresh; a 108; proc 98 sh "$SC/108/scratchpad/poll.sh"; old "$PT"; kept "class A: a job runs out of it" "$SC/108" "a running process has it in its arguments"
fresh; b job; proc 98 python3 "serve.py /tmp/done-lane-job"; old "$PT"; kept "class B: a job has it in its arguments" "$B2" "a running process has it in its arguments"
fresh; a 108; works 98 "$SC/108/scratchpad"; old "$PT"; kept "class A: a job works in it" "$SC/108" "a running process has it open or works in it"
fresh; b job; works 98 "$B2"; old "$PT"; kept "class B: a job works in it" "$B2" "a running process has it open or works in it"
fresh; a 108; opens 98 "$SC/108/scratchpad/f"; old "$PT"; kept "class A: a job has only a file in it open" "$SC/108" "a running process has it open or works in it"
fresh; b job; opens 98 "$B2/f"; old "$PT"; kept "class B: the same" "$B2" "a running process has it open or works in it"
fresh; b job; rm -rf "$B2"; echo x >"$B2"; opens 98 "$B2"; old "$PT"; kept "class B: the open file itself" "$B2" "a running process has it open or works in it"
# The variables of this suite go past the lsof call, so here it is itself, with a process
# that works in / and has one file open.
if [ "$(uname -s)" = Darwin ]; then
  sed -n '/^open_files()/,/^}/p' "$SWEEP" >"$T/fn"
  ( cd / && exec sleep 60 >"$T/target/held" ) & J=$!
  while [ ! -e "$T/target/held" ]; do sleep 0.1; done
  OUT=$(LSOF_F=""; . "$T/fn"; open_files); RC=$?; ERR=""; kill "$J"; wait "$J" 2>/dev/null
  if [ "$RC" = 0 ] && printf '%s\n' "$OUT" | grep -qxF "n$T/target/held"; then ok "lsof names an open file"; else bad "lsof" "rc=$RC, $(printf '%s\n' "$OUT" | wc -l) lines"; fi
else ok "SKIP the real lsof call: macOS only"; fi
fresh; b job; proc 98 sh "$B2-more/x"; works 98 "$B2-more"; echo "a 97 1 $((ME + 1)) sh $B2" >>"$T/ps"; old "$PT"; goes "a longer name, or a job of another user, does not keep it" "$B2"
fresh; b job; old "$PT"
OUT=$(sh -c 'printf "a %s 1 %s sh %s\na 96 %s %s find %s\n" $$ "$1" "$2" $$ "$1" "$2" >>"$3/ps"; printf "p%s\nR1\nfcwd\nn%s\np96\nR%s\nfcwd\nn%s\n" $$ "$2" $$ "$2" >>"$3/lsof"; exec "$4" "$5" --delete' x "$ME" "$B2" "$T" "$LS_SH" "$SWEEP" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
{ [ "$RC" = 0 ] && gone "$B2"; } && ok "lane-sweep and what it started do not count" || bad "own processes" "rc=$RC $OUT $ERR"
fresh; mv "$T/ps" "$T/ps2"; nothing "no process list: nothing goes" "nothing may go: the process list cannot be read"
fresh; : >"$T/ps"; nothing "an empty process list" "nothing may go: the process list has no process of this user"
fresh; mv "$T/lsof" "$T/lsof2"; nothing "no list of open files" "nothing may go: what the running processes have open cannot be read"
fresh; : >"$T/lsof"; nothing "an empty one" "nothing may go: the list of open files is empty"

echo "--- guard 6: all of it again before each delete -------------------------------------"
# late DESC REASON CMD: CMD runs while the sizes are measured, after the first check of B2
# or A2. The path stays, and the exit code says so.
stub du 'case "${HOOK:+$*}" in *" $HOOK_AT") sh -c "$HOOK" ;; esac; exec '"$(command -v du)"' "$@"'
late() {
  OUT=$(HOOK=$4 HOOK_AT=$2 PATH="$T/bin:$PATH" $LS_SH "$SWEEP" --delete 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
  if [ "$RC" = 1 ] && ! gone "$2" && said "NOT deleted: $2: " && printf '%s\n' "$OUT" | grep -F "NOT deleted: $2: " | grep -qF -- "$3"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
fresh; b late; old "$PT"; late "something new in it" "$B2" "newer than 2 days" "echo n >'$B2/n'"
fresh; b late; old "$PT"; late "a todo names it" "$B2" "named by two/todos/open-lane.md" "grep -q late '$ORG/two/todos/open-lane.md' || echo 'see $B2' >>'$ORG/two/todos/open-lane.md'"
fresh; b late; old "$PT"; late "the todo is open again" "$B2" "no complete todo has its name" "sed 's/^status: .*/status: in_progress/' '$ORG/one/todos/done-lane.md' >'$T/re'; cp '$T/re' '$ORG/one/todos/done-lane.md'"
fresh; late "a running session names it" "$A1" "session names it" "echo '/tmp/claude-$ME/s/900/' >>'$CL/projects/p/${U}71.jsonl'"
fresh; late "a claude starts that has no file yet" "$A1" "the running claude 98" "echo 'c 98 $ME Sun Dec 27 12:00:00 2026 claude' >>'$T/ps'"
fresh; b late; old "$PT"; late "a job starts in it" "$B2" "a running process has it open or works in it" "printf 'p98\nR1\nfcwd\nn$B2\n' >>'$T/lsof'"
fresh; late "a session is parked" "$A1" "session names it" "printf 'l\tl\t$P\t/x\tp\tt\tparked\tx\n' >'$ORG/one/sessions.tsv'; echo '/tmp/claude-$ME/s/900/' >'$CL/projects/p/$P.jsonl'"
rm "$T/bin/du"
# The last look at the files, after the step that gives write permission, takes long: what
# starts meanwhile still counts. last DESC PATH REASON CMD.
stub find 'case "$*" in *"-perm -200"*) : >"$HOOK_F" ;; "$HOOK_AT "*-mmin*) [ ! -e "$HOOK_F" ] || sh -c "$HOOK" ;; esac; exec '"$(command -v find)"' "$@"'
last() {
  rm -f "$T/opened"; OUT=$(HOOK=$4 HOOK_AT=$2 HOOK_F="$T/opened" PATH="$T/bin:$PATH" $LS_SH "$SWEEP" --delete 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
  if [ "$RC" = 1 ] && [ -e "$T/opened" ] && ! gone "$2" && printf '%s\n' "$OUT" | grep -F "NOT deleted: $2: " | grep -qF -- "$3"; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
fresh; last "a session names it during the last look at its files" "$A1" "session names it" "echo '/tmp/claude-$ME/s/900/' >>'$CL/projects/p/${U}71.jsonl'"
fresh; last "a job starts in it during that look" "$A1" "a running process has it open or works in it" "printf 'p98\nR1\nfcwd\nn$A1\n' >>'$T/lsof'"
stub grep 'case "${HOOK_NEW:+$1}" in -raohE) [ ! -e "$HOOK_F" ] || echo n >"$HOOK_NEW" ;; esac; exec '"$(command -v grep)"' "$@"'
fresh; export HOOK_NEW="$A1/scratchpad/new"; last "a file is written in it while the sessions are read" "$A1" "newer than 2 days" :; unset HOOK_NEW
rm "$T/bin/grep"
rm "$T/bin/find"

echo "--- usage, the LaunchAgent, another system ---------------------------------------------"
fresh
for a in "--days 1" "--days 0" "--days 02" "--days x" "--days -3" "--days" "--days 99999" "--delte" "x" "plist x" "plist --delete x" "--roots x"; do
  # $a bare: these are the arguments
  sweep $a; { [ "$RC" = 2 ] && [ -d "$A1" ] && [ -f "$B1" ]; } && ok "'$a': exit 2, nothing deleted" || bad "usage $a" "rc=$RC $OUT $ERR"
done
sweep plist; printf '%s\n' "$OUT" >"$T/list.plist"; sweep plist --delete; printf '%s\n' "$OUT" >"$T/delete.plist"
if command -v plutil >/dev/null 2>&1; then plutil -lint "$T/list.plist" "$T/delete.plist" >/dev/null && ok "plist: plutil -lint passes for both" || bad "plutil" "$(plutil -lint "$T/list.plist" "$T/delete.plist")"; else ok "SKIP plutil: not on this system"; fi
grep -q -- --delete "$T/list.plist" && bad "plist list-only" "$(cat "$T/list.plist")" || ok "plist lists only"
grep -qF "<string>--delete</string>" "$T/delete.plist" && ok "plist --delete deletes" || bad "plist --delete" "$(cat "$T/delete.plist")"
{ ! grep -qF "<string>$SWEEP</string>" "$T/list.plist" && [ "$(grep -cF "<string>$ORG/sweep.log</string>" "$T/list.plist")" = 2 ] && tr -d ' \n' <"$T/list.plist" | grep -qF "<key>Hour</key><integer>4</integer><key>Minute</key><integer>30</integer>"; } && ok "plist: no script folder, 04:30, the log" || bad "plist content" "$(cat "$T/list.plist")"
[ -z "$(find "$HOME" -name '*.plist')" ] && ok "plist installs nothing" || bad "plist installs" "$(find "$HOME" -name '*.plist')"
stub uname 'echo Linux'
OUT=$(unset LANE_SWEEP_TEST_ROOT LANE_SWEEP_TEST_HOME LANE_SWEEP_TEST_PS LANE_SWEEP_TEST_LSOF; PATH="$T/bin:$PATH" $LS_SH "$SWEEP" --roots 2>&1); RC=$?; ERR=""
{ [ "$RC" = 2 ] && [ "$OUT" = "lane-sweep: it runs on macOS only. Nothing deleted." ]; } && ok "on Linux: one clear line, exit 2" || bad "linux" "rc=$RC $OUT"
rm "$T/bin/uname"
mv "$ORG" "$T/noorg"; sweep --delete; { [ "$RC" = 2 ] && [ -d "$A1" ]; } && ok "no ~/.herdr-org: exit 2, nothing deleted" || bad "no org" "rc=$RC $OUT $ERR"; mv "$T/noorg" "$ORG"

echo "--- the job: the installed version (1.12.2) ------------------------------------"
# The job as launchd starts it: the arguments from the plist and nothing of this shell's
# environment but the four variables of the suite, with the home HOME and the PATH of launchd.
jobenv() { j_h=$1; shift; env -i HOME="$j_h" PATH=/usr/bin:/bin:/usr/sbin:/sbin LANE_SWEEP_STDOUT_IS_LOG=1 JOB_SH="$LS_SH" LANE_SWEEP_TEST_ROOT="$T/sys" LANE_SWEEP_TEST_HOME="$j_h" LANE_SWEEP_TEST_PS="$T/ps" LANE_SWEEP_TEST_LSOF="$T/lsof" "$@"; }
job() {   # PLIST HOME: both streams go to the log, as the plist has it; OUT is what it got
  : >"$2/.herdr-org/sweep.log"
  jobenv "$2" perl -e 'local $/; open my $f, "<", shift or die; my ($l) = <$f> =~ m{<key>ProgramArguments</key>\s*<array>(.*?)</array>}s or die "no arguments";
    my @a = $l =~ m{<string>(.*?)</string>}sg; for (@a) { s/&lt;/</g; s/&gt;/>/g; s/&amp;/&/g }
    $a[0] eq "/bin/sh" or die "not /bin/sh: $a[0]"; $a[0] = $ENV{JOB_SH}; exec @a; die' "$1" >>"$2/.herdr-org/sweep.log" 2>&1
  RC=$?; OUT=$(cat "$2/.herdr-org/sweep.log"); ERR=""
}
plists() {   # HOME: the two plists of a job of that home
  LANE_SWEEP_TEST_HOME="$1" $LS_SH "$SWEEP" plist >"$T/job.list"
  LANE_SWEEP_TEST_HOME="$1" $LS_SH "$SWEEP" plist --delete >"$T/job.delete"
}
entry() { printf '{"scope":"%s","installPath":"%s","version":"%s","installedAt":"2026-12-11T22:07:21.049Z"}' "$1" "$2" "$3"; }   # SCOPE FOLDER VERSION
plug() { p_m=$1; shift; p_l=$(IFS=,; echo "$*"); printf '"herdr-agent-org@%s":[%s]' "$p_m" "$p_l"; }   # MARKETPLACE ENTRY...
installed() {   # HOME MEMBER...: what Claude Code says is installed
  i_h=$1; shift; mkdir -p "$i_h/.claude/plugins"; i_l=$(IFS=,; echo "$*")
  printf '{\n  "version": 2,\n  "plugins": {%s}\n}\n' "$i_l" >"$i_h/.claude/plugins/installed_plugins.json"
}
version() { mkdir -p "$1/scripts"; printf '#!/bin/sh\necho "stub %s got $# $*"\n' "$2" >"$1/scripts/lane-sweep"; }   # FOLDER NAME

JH="$T/jo b's & home"; mkdir -p "$JH/.herdr-org"
V1="$JH/cache/o'ne 1 & co"; V2="$JH/cache/2"; version "$V1" one; version "$V2" two
plists "$JH"
if command -v plutil >/dev/null 2>&1; then plutil -lint "$T/job.list" "$T/job.delete" >/dev/null && ok "job: plutil -lint, with a space, & and ' in the home" || bad "job plutil" "$(cat "$T/job.list")"; else ok "SKIP plutil: not on this system"; fi
grep -qF -- "$PLUGIN" "$T/job.list" "$T/job.delete" && bad "job: no folder of this plugin" "$(cat "$T/job.list")" || ok "job: the plist names no folder of the plugin"

installed "$JH" "$(plug m "$(entry user "$V1" 1.0.0)")"; job "$T/job.list" "$JH"
{ [ "$RC" = 0 ] && said "stub one got 0 " && said "lane-sweep job: herdr-agent-org 1.0.0 runs $V1/scripts/lane-sweep" && [ "$(wc -l <"$JH/.herdr-org/sweep.log" | tr -d ' ')" = 2 ]; } && ok "job: the installed version runs without --delete, the log says which" || bad "job installed" "rc=$RC $OUT"
installed "$JH" "$(plug m "$(entry user "$V2" 2.0.0)")"; job "$T/job.list" "$JH"
{ [ "$RC" = 0 ] && said "stub two got 0 " && said "herdr-agent-org 2.0.0 runs $V2/scripts/lane-sweep"; } && ok "job: after an update the same plist runs the new version" || bad "job update" "rc=$RC $OUT"
job "$T/job.delete" "$JH"
{ [ "$RC" = 0 ] && said "stub two got 1 --delete"; } && ok "job: --delete comes from the plist that has it" || bad "job delete" "rc=$RC $OUT"
installed "$JH" "$(plug m "$(entry project "$V1" 1.0.0)" "$(entry user "$V2" 2.0.0)" "$(entry local "$V1" 1.0.0)")" '"other@m":[]'; job "$T/job.list" "$JH"
{ [ "$RC" = 0 ] && said "stub two got 0 "; } && ok "job: of the entries of the plugin the one with scope user wins" || bad "job scope" "rc=$RC $OUT"
installed "$JH" "$(plug m "$(entry project "$V1" 1.0.0)" "$(entry local "$V1" 1.0.0)")" "$(plug n "$(entry user "$V1" 1.0.0)")"; job "$T/job.list" "$JH"
{ [ "$RC" = 0 ] && said "stub one got 0 "; } && ok "job: several entries with one folder are no doubt" || bad "job same folder" "rc=$RC $OUT"

# refuses DESC REASON: one line in the log with the reason, exit 2, nothing runs, and the
# next night the same, with no new file anywhere.
home() { find "$JH" ! -name sweep.log -exec ls -ldn {} + | sort; }
refuses() {
  h_1=$(home); job "$T/job.delete" "$JH"; r_1=$RC; job "$T/job.delete" "$JH"
  if [ "$r_1" = 2 ] && [ "$RC" = 2 ] && [ "$(wc -l <"$JH/.herdr-org/sweep.log" | tr -d ' ')" = 1 ] && said " lane-sweep job: " && said "$2" && said "Nothing deleted." && [ "$h_1" = "$(home)" ]; then ok "job refuses: $1"; else bad "job refuses: $1" "rc=$r_1,$RC out=$OUT"; fi
}
J="$JH/.claude/plugins/installed_plugins.json"
rm "$J"; refuses "no installed_plugins.json" "there is no $J."
mkdir "$J"; refuses "a folder in its place" "$J cannot be read."; rmdir "$J"
if [ "$ME" = 0 ]; then ok "SKIP unreadable installed_plugins.json: root reads everything"; else
  installed "$JH" "$(plug m "$(entry user "$V1" 1.0.0)")"; chmod 000 "$J"; refuses "a file that cannot be read" "$J cannot be read."; chmod 644 "$J"
fi
for body in 'not json' '' '[]' '{"version":1,"plugins":{}}' '{"version":2,"plugins":[]}' '{"plugins":{}}'; do
  printf '%s\n' "$body" >"$J"; refuses "another format: '$body'" "$J is not the format this job knows (version 2)."
done
installed "$JH" '"herdr-agent-org@m":{}'; refuses "entries that are no list" "has an entry of herdr-agent-org@m that this job does not know"
installed "$JH" '"herdr-agent-org@m":["x"]'; refuses "an entry that is no object" "has an entry of herdr-agent-org@m that this job does not know"
installed "$JH" '"herdr-agent-org-claude@m":[]' '"other@m":[]'; refuses "no such plugin" "names no installed herdr-agent-org."
installed "$JH" '"herdr-agent-org@m":[{"scope":"user","version":"1.0.0"}]'; refuses "an entry without a folder" "has an entry of herdr-agent-org@m without an installPath."
installed "$JH" "$(plug m "$(entry user relative/path 1.0.0)")"; refuses "a folder that is not absolute" "without an installPath."
installed "$JH" "$(plug m "$(entry user "$V1" 1.0.0)")" "$(plug n "$(entry user "$V2" 2.0.0)")"; refuses "two marketplaces, two folders" "names 2 different folders for herdr-agent-org: $V2, $V1."
installed "$JH" "$(plug m "$(entry project "$V1" 1.0.0)" "$(entry project "$V2" 2.0.0)")"; refuses "two project entries, two folders" "names 2 different folders for herdr-agent-org"
installed "$JH" "$(plug m "$(entry user "$JH/cache/gone" 3.0.0)")"; refuses "a folder without the script" "there is no script $JH/cache/gone/scripts/lane-sweep that can be read."

# The real script, installed: what a list job and a delete job do to the test roots. The
# wrapper stops before it when a root is not the temp one.
fresh
RV="$T/plug in's & real"; mkdir -p "$RV/scripts"; cp "$SWEEP" "$PLUGIN/scripts/scratch-lib.sh" "$RV/scripts/"
mv "$RV/scripts/lane-sweep" "$RV/scripts/lane-sweep.real"
printf '#!/bin/sh\n[ "$(/bin/sh "0.real" --roots | head -1)" = "tmp=%s" ] || exit 99\nexec /bin/sh "0.real" "$@"\n' "$PT" >"$RV/scripts/lane-sweep"
plists "$HOME"; installed "$HOME" "$(plug m "$(entry user "$RV" 9.9.9)")"
: >"$ORG/sweep.log"; before=$(tree | grep -v sweep.log); job "$T/job.list" "$HOME"; after=$(tree | grep -v sweep.log)
{ [ "$RC" = 0 ] && said "herdr-agent-org 9.9.9 runs $RV/scripts/lane-sweep" && said "would delete 2 path(s)" && [ "$before" = "$after" ]; } && ok "job: the list job of the real script changes nothing" || bad "job real list" "rc=$RC $OUT"
job "$T/job.delete" "$HOME"
{ [ "$RC" = 0 ] && gone "$A1" && gone "$B1" && said " run: deleted 2 path(s), "; } && ok "job: the delete job of the real script deletes" || bad "job real delete" "rc=$RC $OUT"

echo "lane-sweep ($LS_SH): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
