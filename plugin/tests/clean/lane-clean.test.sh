#!/bin/sh
# lane-clean.test.sh: scripts/lane-clean over a throwaway board and a throwaway stand-in
# for /private/tmp. It never deletes under the real /private/tmp, ~/.claude or
# ~/.herdr-org: LANE_CLEAN_TEST_ROOT moves the roots, and the first check is that the
# script sees them moved. No herdr, no key, no network.
#
# Run: sh plugin/tests/clean/lane-clean.test.sh
# LC_SH=dash runs lane-clean under that shell instead of sh.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
LC="$PLUGIN/scripts/lane-clean"
LC_SH=${LC_SH:-sh}
TMP=$(mktemp -d) || exit 1
T=$(cd "$TMP" && pwd -P)   # macOS temp dirs sit behind a link; the script refuses those
case "$T" in ""|/|/private/tmp/*) echo "FAIL temp root '$T' is under the real /private/tmp: set TMPDIR to another place"; exit 1 ;; esac
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
unset HERDR_PANE_ID HERDR_WORKSPACE_ID HERDR_BIN_PATH CDPATH
HOME="$T/home"; HERDR_ORG_ROOT="$T/org"; HERDR_ORG_WAKER_CFG="$T/none"; LANE_CLEAN_TEST_ROOT="$T/sys"
export HOME HERDR_ORG_ROOT HERDR_ORG_WAKER_CFG LANE_CLEAN_TEST_ROOT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
ME=$(id -u)
PT="$T/sys/private/tmp"
mkdir -p "$HOME" "$PT/claude-$ME/s"
ln -s private/tmp "$T/sys/tmp"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }
yes() { d=$1; shift; if "$@"; then ok "$d"; else bad "$d" "rc=$RC out=$OUT err=$ERR"; fi; }
bd() { sh "$PLUGIN/scripts/board" "$@" >/dev/null 2>&1; }
lc() { OUT=$($LC_SH "$LC" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
said() { printf '%s\n%s\n' "$OUT" "$ERR" | grep -qF -- "$1"; }
cleaned() { grep -c '^\[CLEANED: ' "$HERDR_ORG_ROOT/todos/$1.md"; }

# Nothing runs before this: the roots are the temp ones.
lc --roots
if [ "$OUT" = "tmp=$PT
board=$T/org
uid=$ME" ]; then ok "the script sees the temp roots ($LC_SH)"; else echo "FAIL the script does not see the temp roots, nothing was run: $OUT $ERR"; exit 1; fi

bd init "$T/org"
# A lane with one file in its scratch dir: L is the slug, S the dir.
i=0
lane() { i=$((i + 1)); L="lane-$i"; bd create "$L" --title t; lc path "$L"; S=$OUT; echo x >"$S/log"; }
note() { bd comment "$L" "$1"; }

echo "--- the scratch dir --------------------------------------------------------"
lane
yes "path creates and prints it" [ "$S" = "$T/org/scratch/$L" ]
lc path "$L"; yes "path twice: the same dir, its files stay" [ -f "$S/log" ]
yes "the board's own git does not take scratch in" [ -z "$(git -C "$T/org" status --porcelain --untracked-files=all -- scratch; git -C "$T/org" ls-files -- scratch)" ]
rm -rf "$T/org/.git"   # from here on the board makes no commits: that is most of the run time
lc "$L"
yes "the list names it with a size, exit 0" [ "$RC" = 0 ]
yes "the list says what --delete would do" said "would delete 1 path(s)"
{ [ -f "$S/log" ] && [ "$(cleaned "$L")" = 0 ]; } && ok "listing deletes and files nothing" || bad "list only" "$OUT"
lc "$L" --delete
{ [ "$RC" = 0 ] && [ ! -e "$S" ] && [ "$(cleaned "$L")" = 1 ]; } && ok "--delete deletes it and files one [CLEANED: line" || bad "delete" "rc=$RC $OUT $ERR"
grep -qF "[CLEANED: 1 path(s), " "$T/org/todos/$L.md" && grep -qF "$S" "$T/org/todos/$L.md" && ok "the line has the count, the size and the path" || bad "line" "$(cat "$T/org/todos/$L.md")"
lc "$L" --delete
{ [ "$RC" = 0 ] && said "nothing to delete" && [ "$(cleaned "$L")" = 1 ]; } && ok "a second --delete is a no-op and files nothing" || bad "second" "rc=$RC $OUT $ERR"

lane; echo g >"$S/my report"; echo h >"$S/.hidden"; for f in gate_1.log review.diff review2.diff; do echo e >"$S/$f"; done; note "keep: my report
keep: none"
lc "$L" --delete --keep
{ [ "$RC" = 0 ] && [ "$(ls -A "$S" | tr '\n' ,)" = "gate_1.log,my report,review.diff,review2.diff," ] && said "kept in $S: gate_1.log my report review.diff review2.diff"; } && ok "--keep leaves gate logs, review packages and keep: entries, and names them" || bad "keep" "rc=$RC $OUT $ERR $(ls -A "$S")"
lc "$L" --delete --keep; { [ "$RC" = 0 ] && said "nothing to delete" && [ "$(cleaned "$L")" = 1 ]; } && ok "--keep twice is a no-op" || bad "keep twice" "rc=$RC $OUT $ERR"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$S" ]; } && ok "without --keep the evidence goes too" || bad "keep off" "rc=$RC $OUT $ERR"
lc "$L" --delete --keep; { [ "$RC" = 0 ] && said "nothing to delete"; } && ok "--keep after that: a no-op, no complaint" || bad "keep gone" "rc=$RC $OUT $ERR"
for k in report.md ../x . LOG; do
  lane; note "keep: $k"; lc "$L" --delete --keep; { [ "$RC" = 2 ] && said "refused: keep: $k" && [ -f "$S/log" ]; } && ok "keep: $k names no entry: exit 2, nothing deleted" || bad "keep $k" "rc=$RC $OUT $ERR"
done

echo "--- scratch: and created: lines --------------------------------------------"
lane; mkdir -p "$PT/claude-$ME/s/1711/scratchpad" "$PT/probe $L/target"; echo x >"$PT/probe $L/target/o"
note "scratch: $PT/claude-$ME/s/1711/scratchpad"; note "done
created: $PT/probe $L/
created: none
created: $PT/never-was"
lc "$L"; { [ "$RC" = 0 ] && said "gone: $PT/never-was" && said "no path, left alone: created: none" && said "would delete 3 path(s)"; } && ok "the list has the three, a path with a space too" || bad "list three" "rc=$RC $OUT $ERR"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1711/scratchpad" ] && [ -d "$PT/claude-$ME/s/1711" ] && [ ! -e "$PT/probe $L" ] && [ "$(cleaned "$L")" = 1 ]; } && ok "the three go; a path that is gone is no error" || bad "delete three" "rc=$RC $OUT $ERR"
lane; mkdir -p "$PT/claude-$ME/s/1712" "$PT/viatmp"; note "scratch: $T/sys/tmp/claude-$ME/s/1712
created: $T/sys/tmp/viatmp"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1712" ] && [ ! -e "$PT/viatmp" ]; } && ok "/tmp is read as /private/tmp" || bad "tmp pair" "rc=$RC $OUT $ERR"
printf 'created: %s\nscratch: %s\n' "$PT/inbrief" "$PT/inbrief" >"$T/brief"; mkdir -p "$PT/inbrief"
bd create brief-lane --body-file "$T/brief"; lc brief-lane --delete
{ [ "$RC" = 0 ] && [ -d "$PT/inbrief" ]; } && ok "a line in the brief is no order: only comments count" || bad "brief" "rc=$RC $OUT $ERR"

# A link inside a deleted dir goes, its target stays.
lane; mkdir -p "$T/outside" "$PT/links-$L"; echo keep >"$T/outside/f"
ln -s "$T/outside" "$S/out"; ln -s "$T/outside" "$PT/links-$L/out"; ln -s "$T/outside/f" "$PT/links-$L/f"; note "created: $PT/links-$L"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$S" ] && [ ! -e "$PT/links-$L" ] && [ -f "$T/outside/f" ]; } && ok "links in a deleted dir go, their targets stay" || bad "links inside" "rc=$RC $OUT $ERR"
lane; ln -s "$T/outside" "$S/out"; note "keep: log"; lc "$L" --delete --keep; { [ "$RC" = 0 ] && [ ! -L "$S/out" ] && [ -f "$T/outside/f" ]; } && ok "the same with --keep" || bad "links keep" "rc=$RC $OUT $ERR"

echo "--- refused: exit 2, the reason, nothing deleted -----------------------------"
# refused DESC REASON [VICTIM]: the lane's own scratch file is still there as well.
refused() {
  lc "$L" --delete
  if [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q "^refused: .*$2" && [ -f "$S/log" ] && [ "$(cleaned "$L")" = 0 ] && { [ -z "${3:-}" ] || [ -e "$3" ]; }; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
line() { lane; note "$2"; refused "$1" "$3" "${4:-}"; drop; }
drop() { rm "$T/org/todos/$L.md"; }   # its lines would count as those of another todo
mkdir -p "$PT/real/sub" "$PT/claude-$ME/s/1713/scratchpad/x" "$PT/claude-$((ME + 1))/s/5" "$PT/cc-socks" "$PT/skylence-build.lock" "$PT/claude-herdr-org-lanes-a" "$PT/skylence-build.lock.queue" "$T/org/pads" "$T/sys/private/tmpx"
line "a path outside /private/tmp" "created: $T/outside" "does not lie under" "$T/outside/f"
line "a path that only starts like it" "created: $T/sys/private/tmpx" "does not lie under" "$T/sys/private/tmpx"
line "a home path" "created: ~/x" "not an absolute path"
line "a relative path" "created: a/b" "not an absolute path"
line "'..' in a path" "created: $PT/real/../real" "'..'" "$PT/real/sub"
line "'..' at the end" "created: $PT/real/sub/.." "'..'" "$PT/real/sub"
line "'..' in a scratch: line" "scratch: $PT/claude-$ME/s/1713/../1713" "'..'" "$PT/claude-$ME/s/1713"
line "an empty part" "created: $PT//real" "empty part" "$PT/real"
line "white space at the end" "created: $PT/real " "white space" "$PT/real"
line "/private/tmp itself" "created: $PT" "does not lie under" "$PT/real"
line "/private/tmp/ itself" "created: $PT/" "does not lie under" "$PT/real"
line "/tmp itself" "created: $T/sys/tmp" "does not lie under" "$PT/real"
line "claude-<uid>" "created: $PT/claude-$ME" "Claude sessions" "$PT/claude-$ME/s"
line "claude-<uid>/s" "created: $PT/claude-$ME/s" "Claude sessions" "$PT/claude-$ME/s"
line "a session dir on a created: line" "created: $PT/claude-$ME/s/1713" "Claude sessions" "$PT/claude-$ME/s/1713"
line "claude-<uid> on a scratch: line" "scratch: $PT/claude-$ME" "takes only" "$PT/claude-$ME/s"
line "claude-<uid>/s on a scratch: line" "scratch: $PT/claude-$ME/s" "takes only" "$PT/claude-$ME/s"
line "something in the scratchpad on a scratch: line" "scratch: $PT/claude-$ME/s/1713/scratchpad/x" "takes only" "$PT/claude-$ME/s/1713/scratchpad/x"
line "no digits" "scratch: $PT/claude-$ME/s/17a" "takes only"
line "another place on a scratch: line" "scratch: $PT/real" "takes only" "$PT/real"
line "the scratchpad of another user" "scratch: $PT/claude-$((ME + 1))/s/5" "takes only" "$PT/claude-$((ME + 1))/s/5"
for f in skylence-build.lock skylence-build.lock.queue cc-socks claude-herdr-org-lanes-a; do line "shared: $f" "created: $PT/$f" "all lanes share it" "$PT/$f"; done
line "inside a shared dir" "created: $PT/cc-socks/1.sock" "all lanes share it"
ln -s "$PT/real" "$PT/alink"; ln -s "$T/outside" "$PT/out"; ln -s "$T/nowhere" "$PT/dangling"; ln -s "$T/outside" "$PT/claude-$ME/s/99"
line "a link" "created: $PT/alink" "is a link" "$PT/real/sub"
line "a link with a / behind it" "created: $PT/out/" "is a link" "$T/outside/f"
line "a path through a link" "created: $PT/out/f" "is a link" "$T/outside/f"
line "a link that leads nowhere" "created: $PT/dangling" "is a link"
line "a link as scratchpad" "scratch: $PT/claude-$ME/s/99" "is a link" "$T/outside/f"
[ -L "$PT/alink" ] && [ -L "$PT/dangling" ] && ok "the links themselves are still there" || bad "links" "$(ls -l "$PT")"
lane; rm -rf "$S"; ln -s "$T/outside" "$S"; lc "$L" --delete
{ [ "$RC" = 2 ] && said "is a link" && [ -f "$T/outside/f" ] && [ -L "$S" ]; } && ok "a link in the place of the scratch dir" || bad "scratch link" "rc=$RC $OUT $ERR"
lc path "$L"; yes "path does not go through it either" [ "$RC" = 2 ]
if [ -e "$PT/REAL" ]; then line "a path spelled otherwise than on disk" "created: $PT/REAL" "spelled otherwise" "$PT/real/sub"; else ok "SKIP spelling: this disk tells REAL from real"; fi

# Another user: id says so, the files are the real user's.
mkdir -p "$T/bin"; printf '#!/bin/sh\necho %s\n' "$((ME + 1))" >"$T/bin/id"; chmod +x "$T/bin/id"
lane; note "created: $PT/real"
OUT=$(PATH="$T/bin:$PATH" $LC_SH "$LC" "$L" --delete 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
{ [ "$RC" = 2 ] && said "belongs to another user" && [ -d "$PT/real/sub" ] && [ -f "$S/log" ]; } && ok "a path of another user" || bad "owner" "rc=$RC $OUT $ERR"
printf '#!/bin/sh\necho "disk on %s/vol (apfs)"\n' "$PT/real" >"$T/bin/mount"; chmod +x "$T/bin/mount"; rm "$T/bin/id"
OUT=$(PATH="$T/bin:$PATH" $LC_SH "$LC" "$L" --delete 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
{ [ "$RC" = 2 ] && said "a volume is mounted there" && [ -d "$PT/real/sub" ]; } && ok "a volume mounted in it" || bad "mount" "rc=$RC $OUT $ERR"

# Another todo of the board. OTHER is the mention, the lane has created: .../shared/a.
mkdir -p "$PT/shared/a/b"
n=0
other() { n=$((n + 1)); bd create "other-$n" --title o; bd comment "other-$n" "$2"; lane; note "created: $PT/shared/a"
  if [ "$3" = refused ]; then refused "$1" "another todo names it: other-$n.md" "$PT/shared/a/b"
  else lc "$L"; [ "$RC" = 0 ] && ok "$1" || bad "$1" "rc=$RC $OUT $ERR"; fi
  rm "$T/org/todos/other-$n.md"; drop; }
other "another todo has it on a created: line" "created: $PT/shared/a" refused
other "another todo names it in a sentence" "see $PT/shared/a." refused
other "another todo names it by /tmp" "see /tmp/shared/a, please" refused
other "another todo names it in capitals" "see /TMP/Shared/A" refused
other "another todo names something in it" "log: $PT/shared/a/b/c.log" refused
other "another todo names its parent" "created: $PT/shared" refused
other "another todo names its parent with a slash" "created: $PT/shared/" refused
other "another todo has deleted it: no claim" "[CLEANED: 1 path(s), 4 KB] $PT/shared/a" free
other "a neighbour is another path" "created: $PT/shared/ab and $PT/shared/a.log and $PT/shared/a-2" free
lane; bd create other-s --title o; bd comment other-s "log in $S/gate_1.log"; refused "another todo names the scratch dir" "another todo names it: other-s.md"; rm "$T/org/todos/other-s.md"
bd create "$L-b" --title o; bd comment "$L-b" "log in $S-b/gate_1.log"; lc "$L"; yes "the scratch dir of a longer slug is another one" [ "$RC" = 0 ]

# The board itself under /private/tmp: a created: line that holds it.
mkdir -p "$PT/holder"; cp -R "$T/org" "$PT/holder/org"; lane; note "created: $PT/holder"; cp "$T/org/todos/$L.md" "$PT/holder/org/todos/"
OUT=$(HERDR_ORG_ROOT="$PT/holder/org" $LC_SH "$LC" "$L" --delete 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
{ [ "$RC" = 2 ] && said "the board lies in it" && [ -f "$PT/holder/org/todos/$L.md" ]; } && ok "a path the board lies in" || bad "board inside" "rc=$RC $OUT $ERR"
drop

# One refused path stops all of it, whatever the order.
mkdir -p "$PT/good"; lane; note "created: $PT/good
created: $T/outside"; refused "one refused path, and the good ones stay too" "does not lie under" "$PT/good"
lc "$L"; [ "$RC" = 2 ] && ok "the list says the same, exit 2" || bad "list refused" "rc=$RC $OUT"

echo "--- no board, no todo -------------------------------------------------------"
lane
OUT=$(env -u HERDR_ORG_ROOT $LC_SH "$LC" "$L" --delete 2>&1); RC=$?; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "HERDR_ORG_ROOT unset: exit 2" || bad "unset" "rc=$RC $OUT"
OUT=$(cd "$T" && HERDR_ORG_ROOT=org $LC_SH "$LC" "$L" --delete 2>&1); RC=$?; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "HERDR_ORG_ROOT relative: exit 2" || bad "relative" "rc=$RC $OUT"
lc nosuch --delete; yes "no such todo: exit 2" [ "$RC" = 2 ]
mv "$T/org/todos/$L.md" "$T/moved"; lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the todo is gone: exit 2, the scratch dir stays" || bad "todo gone" "rc=$RC $OUT"
sed "s/^id: .*/id: else/" "$T/moved" >"$T/org/todos/$L.md"; lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the file is another todo: exit 2" || bad "todo id" "rc=$RC $OUT"
cp "$T/moved" "$T/org/todos/$L.md"; chmod 000 "$T/org/todos/$L.md"
if [ -r "$T/org/todos/$L.md" ]; then ok "SKIP unreadable todo: this user reads everything"; else lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the todo cannot be read: exit 2" || bad "unreadable" "rc=$RC $OUT"; fi
chmod 644 "$T/org/todos/$L.md"
for s in ../x a/b "" -x "a b"; do lc "$s" --delete; [ "$RC" = 2 ] && ok "slug '$s': exit 2" || bad "slug $s" "rc=$RC $OUT"; done
lc path ../x; yes "path ../x: exit 2" [ "$RC" = 2 ]
lc "$L" --delte; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "an unknown flag: exit 2" || bad "flag" "rc=$RC"

echo "--- a delete that fails -------------------------------------------------------"
lane; mkdir -p "$PT/locked/in"; echo x >"$PT/locked/in/f"; chmod 555 "$PT/locked/in"; note "created: $PT/locked"
lc "$L" --delete
if [ ! -e "$PT/locked" ]; then ok "SKIP failed delete: this user deletes everything"
else { [ "$RC" = 1 ] && said "NOT deleted: $PT/locked" && [ ! -e "$S" ] && grep -q "^\[CLEANED: 1 path(s).*NOT deleted: $PT/locked" "$T/org/todos/$L.md"; } && ok "exit 1, said on stderr and in the line; the rest is gone" || bad "failed delete" "rc=$RC $OUT $ERR"; fi
chmod 755 "$PT/locked/in"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/locked" ]; } && ok "the next run finishes it" || bad "retry" "rc=$RC $OUT $ERR"

echo "--- --build-dirs ---------------------------------------------------------------"
G="$T/tree one"; git init -q -b main "$G"; printf 'target/\nnode_modules/\n' >"$G/.gitignore"; echo a >"$G/a"; git -C "$G" add .gitignore a; git -C "$G" commit -q -m x
fill() { mkdir -p "$G/target/debug" "$G/node_modules/p" "$G/sub/target"; echo o >"$G/target/debug/o"; echo o >"$G/node_modules/p/o"; echo o >"$G/sub/target/o"; }
tree() { lane; note "session: 85c03edd-e92d-42e5-b454-c00b0d82205a name=$L cwd=$1"; }
bdirs() { lc "$L" --delete --build-dirs "$@"; }
fill; tree "$G"; lc "$L" --delete; { [ "$RC" = 0 ] && [ -f "$G/target/debug/o" ]; } && ok "without the flag the build dirs stay" || bad "no flag" "rc=$RC $OUT $ERR"
bdirs; { [ "$RC" = 0 ] && [ ! -e "$G/target" ] && [ ! -e "$G/node_modules" ] && [ -f "$G/sub/target/o" ] && [ -f "$G/a" ] && [ -z "$(git -C "$G" status --porcelain -uno)" ]; } && ok "target/ and node_modules/ at the top go, nothing else" || bad "build dirs" "rc=$RC $OUT $ERR"
bdirs; { [ "$RC" = 0 ] && said "nothing to delete"; } && ok "again: a no-op" || bad "again" "rc=$RC $OUT $ERR"
# brefused DESC REASON [ARGS]: target/ and the scratch file stay.
brefused() { d=$1; r=$2; shift 2; bdirs "$@"; if [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q "^refused: .*$r" && [ -f "$G/target/debug/o" ] && [ -f "$S/log" ]; then ok "$d"; else bad "$d" "rc=$RC out=$OUT err=$ERR"; fi; }
fill; tree "$G"; brefused "--cwd is not the tree on the todo" "not the lane tree on the todo" --cwd "$T/outside"
lane; brefused "the todo names no tree" "names a lane tree"
lane; brefused "the todo names no tree, --cwd does not help" "names a lane tree" --cwd "$G"
tree "$G"; note "session: 85c03edd-e92d-42e5-b454-c00b0d82205b name=x cwd=$T/outside"; brefused "two trees" "more than one tree"
bdirs --cwd "$G"; { [ "$RC" = 0 ] && [ ! -e "$G/target" ]; } && ok "--cwd says which of the two" || bad "two trees cwd" "rc=$RC $OUT $ERR"
fill; git init -q "$G/target/debug/inner"; tree "$G/target"; brefused "a folder in a tree is no tree" "not the top of a git tree"
ln -s "$G" "$T/treelink"; tree "$T/treelink"; brefused "a tree behind a link" "is a link"
git -C "$G" add -f target/debug/o; tree "$G"; brefused "git tracks a file in it" "git tracks files in it"
git -C "$G" rm -q --cached target/debug/o
printf 'node_modules/\n' >"$G/.gitignore"; tree "$G"; brefused "git does not ignore it" "does not ignore it"
printf 'target\nnode_modules/\n' >"$G/.gitignore"; mv "$G/target" "$T/elsewhere"; ln -s "$T/elsewhere" "$G/target"; tree "$G"; brefused "target/ is a link" "is a link"
rm "$G/target"; mv "$T/elsewhere" "$G/target"
tree "$T/removed"; lc "$L" --delete --build-dirs; { [ "$RC" = 0 ] && [ ! -e "$S" ]; } && ok "the tree is gone: no error, the scratch goes" || bad "tree gone" "rc=$RC $OUT $ERR"

echo "lane-clean ($LC_SH): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
