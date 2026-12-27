#!/bin/sh
# lane-clean.test.sh: scripts/lane-clean over a throwaway board and a throwaway stand-in
# for /private/tmp. It never deletes under the real /private/tmp, ~/.claude or
# ~/.herdr-org: LANE_CLEAN_TEST_ROOT moves the roots, and the first check is that the
# script sees them moved. No herdr, no key, no network.
#
# Run: sh plugin/tests/clean/lane-clean.test.sh
# lane-clean runs under the shell this suite was started with; LC_SH names another one.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
LC="$PLUGIN/scripts/lane-clean"
if [ -z "${LC_SH:-}" ]; then
  LC_SH=$(ps -o comm= -p $$ 2>/dev/null); LC_SH=${LC_SH##*/}
  case "$LC_SH" in dash|bash) ;; *) LC_SH=sh ;; esac   # Git Bash's ps has no -o
fi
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
note() { printf '%s\n' "$1" | bd comment "$L" --stdin; }

echo "--- the scratch dir --------------------------------------------------------"
lane
yes "path creates and prints it" [ "$S" = "$T/org/scratch/$L" ]
yes "and keep/ in it" [ -d "$S/keep" ]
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

# add PATH: record it and expect success. drop: the lane's todo would count as another one.
add() { lc add "$L" "$1"; [ "$RC" = 0 ] || bad "add $1" "rc=$RC $OUT $ERR"; }
drop() { rm "$T/org/todos/$L.md"; }

lane; mkdir "$S/keep/sub"; echo r >"$S/keep/sub/my report"; echo h >"$S/.hidden"; echo h >"$S/..h"; mkdir "$S/a dir"; for f in gate_1.log review.diff review2.diff; do echo e >"$S/$f"; done
lc "$L" --keep; { [ "$RC" = 0 ] && said "would delete 4 path(s)" && said "kept: gate_1.log keep/ review.diff review2.diff"; } && ok "--keep lists the entries, and what stays" || bad "keep list" "rc=$RC $OUT $ERR"
lc "$L" --delete --keep
{ [ "$RC" = 0 ] && [ "$(ls -A "$S" | tr '\n' ,)" = "gate_1.log,keep,review.diff,review2.diff," ] && [ -f "$S/keep/sub/my report" ] && said "kept in $S: gate_1.log keep/ review.diff review2.diff"; } && ok "--keep leaves keep/ whole, gate logs and review packages, and names them" || bad "keep" "rc=$RC $OUT $ERR $(ls -A "$S")"
grep -q "^\[CLEANED: 4 path(s), .*scratch/$L/log" "$T/org/todos/$L.md" && grep '^\[CLEANED: ' "$T/org/todos/$L.md" | grep -qF "scratch/$L/a dir" && ok "the line counts and names the entries that went" || bad "keep line" "$OUT"
lc "$L" --delete --keep; { [ "$RC" = 0 ] && said "nothing to delete" && [ "$(cleaned "$L")" = 1 ]; } && ok "--keep twice is a no-op" || bad "keep twice" "rc=$RC $OUT $ERR"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$S" ]; } && ok "without --keep the evidence goes too, keep/ with it" || bad "keep off" "rc=$RC $OUT $ERR"
lc "$L" --delete --keep; { [ "$RC" = 0 ] && said "nothing to delete"; } && ok "--keep after that: a no-op, no complaint" || bad "keep gone" "rc=$RC $OUT $ERR"
lane; lc "$L" --delete --keep; { [ "$RC" = 0 ] && [ -d "$S/keep" ] && ! said "kept"; } && ok "an empty keep/ stays and is not named" || bad "empty keep" "rc=$RC $OUT $ERR"
lane; echo x >"$S/a
b"; lc "$L" --delete --keep; { [ "$RC" = 2 ] && said "control character" && [ -f "$S/log" ]; } && ok "--keep: an entry with a newline in its name is refused" || bad "newline entry" "rc=$RC $OUT $ERR"
if [ "$(id -u)" = 0 ]; then ok "SKIP undeletable entry: root deletes everything"; else
  lane; mkdir "$S/ro"; echo x >"$S/ro/f"; chmod 000 "$S/ro"; echo z >"$S/zz"; lc "$L" --delete --keep; chmod 755 "$S/ro"
  { [ "$RC" = 1 ] && [ ! -e "$S/log" ] && [ ! -e "$S/zz" ] && [ -d "$S/ro" ] && grep -q "^\[CLEANED: 2 path(s), .*\] scratch/$L/log, scratch/$L/zz; NOT deleted: scratch/$L/ro\$" "$T/org/todos/$L.md"; } && ok "--keep: the line has the entries that went and the one that did not, exit 1" || bad "undeletable entry" "rc=$RC $OUT $ERR"
fi

# What changes while the sizes are measured, or while the first entry goes, still counts.
# during PROG CMD ARGS: PROG (du or rm) runs CMD before its own work.
mkdir "$T/hook"
for c in du rm; do printf '#!/bin/sh\n[ "${HOOK_ON:-}" != %s ] || sh -c "$HOOK"\nexec %s "$@"\n' "$c" "$(command -v "$c")" >"$T/hook/$c"; chmod +x "$T/hook/$c"; done
during() { d_on=$1; d_do=$2; shift 2; OUT=$(HOOK_ON=$d_on HOOK=$d_do PATH="$T/hook:$PATH" $LC_SH "$LC" "$L" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
lane; during du "echo pkg >'$S/review.diff'; echo e >'$S/keep/e'" --delete --keep
{ [ "$RC" = 0 ] && [ -f "$S/review.diff" ] && [ -f "$S/keep/e" ] && [ ! -e "$S/log" ]; } && ok "--keep: evidence written during the run stays" || bad "late package" "rc=$RC $OUT $ERR"
lane; echo z >"$S/zz"; bd create late --title o; during rm "echo 'log: $S/zz' >>'$T/org/todos/late.md'" --delete --keep
{ [ "$RC" = 1 ] && [ -f "$S/zz" ] && [ ! -e "$S/log" ] && said "NOT deleted: scratch/$L/zz" && said "another todo names it: late.md"; } && ok "--keep: a claim made while an earlier entry goes counts, exit 1" || bad "late entry claim" "rc=$RC $OUT $ERR"
rm "$T/org/todos/late.md"
lane; mkdir -p "$PT/late"; add "$PT/late"; bd create late --title o; during du "grep -q 'see $PT' '$T/org/todos/late.md' || echo 'see $PT/late' >>'$T/org/todos/late.md'" --delete
{ [ "$RC" = 1 ] && [ -d "$PT/late" ] && [ -f "$S/paths.list" ] && said "NOT deleted: $PT/late" && said "another todo names it: late.md" && said "its list has $PT/late"; } && ok "a path that another todo claims during the run stays, and the list with it, exit 1" || bad "late claim" "rc=$RC $OUT $ERR"
rm "$T/org/todos/late.md"; drop
lane; mkdir -p "$PT/late2"; during du "grep -q late2 '$S/paths.list' 2>/dev/null || echo '$PT/late2' >>'$S/paths.list'" --delete
{ [ "$RC" = 1 ] && [ -f "$S/paths.list" ] && [ -d "$PT/late2" ]; } && ok "a path added during the run: the list stays, exit 1" || bad "late add" "rc=$RC $OUT $ERR"

echo "--- add and the list --------------------------------------------------------"
lane; mkdir -p "$PT/claude-$ME/s/1711/scratchpad" "$PT/probe $L/target"; echo x >"$PT/probe $L/target/o"
add "$PT/claude-$ME/s/1711/scratchpad"; add "$PT/probe $L/"; said "recorded: $PT/probe $L" && ok "add says what it recorded" || bad "add out" "$OUT"
[ "$(cat "$S/paths.list")" = "$PT/claude-$ME/s/1711/scratchpad
$PT/probe $L" ] && ok "one path per line" || bad "list" "$(cat "$S/paths.list")"
[ "$(grep -cxF "lane-clean add: $PT/probe $L" "$T/org/todos/$L.md")" = 1 ] && ok "add files one comment as a record" || bad "add comment" "$(cat "$T/org/todos/$L.md")"
lc add "$L" "$PT/probe $L"; { [ "$RC" = 0 ] && said "on the list already" && [ "$(wc -l <"$S/paths.list" | tr -d ' ')" = 2 ] && [ "$(grep -c "lane-clean add: .*probe" "$T/org/todos/$L.md")" = 1 ]; } && ok "the same path twice: one line, one comment" || bad "add twice" "rc=$RC $OUT $ERR"
add "$PT/never-was"; said "not there as written, yet: $PT/never-was" && ok "add of a path that is not there says so" || bad "add never-was" "$OUT"
lc "$L"; { [ "$RC" = 0 ] && said "not there as written: $PT/never-was" && said "would delete 3 path(s)"; } && ok "the list has the three, a path with a space too" || bad "list three" "rc=$RC $OUT $ERR"
lc "$L" --delete --keep; { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1711/scratchpad" ] && [ -d "$PT/claude-$ME/s/1711" ] && [ ! -e "$PT/probe $L" ] && [ -f "$S/paths.list" ] && ! said "kept" && [ "$(cleaned "$L")" = 1 ]; } && ok "with --keep the paths go; the list stays and is not named as evidence" || bad "delete three" "rc=$RC $OUT $ERR"
mkdir -p "$PT/claude-$ME/s/1711/scratchpad"; lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1711/scratchpad" ] && [ ! -e "$S" ]; } && ok "a scratchpad that is back after a resume goes at the end, and the list with the scratch dir" || bad "resume" "rc=$RC $OUT $ERR"
lane; mkdir -p "$PT/claude-$ME/s/1712" "$PT/viatmp"; add "$T/sys/tmp/claude-$ME/s/1712"; add "$T/sys/tmp/viatmp"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1712" ] && [ ! -e "$PT/viatmp" ]; } && ok "add reads /tmp as /private/tmp" || bad "tmp pair" "rc=$RC $OUT $ERR"
lane; rm -rf "$S"; mkdir -p "$PT/nodir"; add "$PT/nodir"; { [ -f "$S/paths.list" ] && [ -d "$S/keep" ]; } && ok "add makes the scratch dir when it is not there" || bad "add no dir" "$OUT"
lane; for q in 1 2 3 4 5 6 7 8 9 10 11 12; do mkdir -p "$PT/par/$q"; $LC_SH "$LC" add "$L" "$PT/par/$q" >/dev/null 2>&1 & done; wait
[ "$(sort "$S/paths.list" | uniq | grep -c "^$PT/par/[0-9]*$") $(wc -l <"$S/paths.list" | tr -d ' ')" = "12 12" ] && ok "twelve adds at once: twelve whole lines" || bad "parallel add" "$(cat "$S/paths.list")"
lc "$L" --delete; { [ "$RC" = 0 ] && [ -z "$(ls "$PT/par")" ] && [ ! -e "$S" ]; } && ok "and all twelve go" || bad "parallel delete" "rc=$RC $OUT $ERR"

# A path that went is off the list: what is made there later is somebody else's. again DESC
# PATH: somebody else makes it now, and neither a run with --keep nor the last one takes it.
again() {
  mkdir -p "$2"; echo theirs >"$2/wip"; lc "$L" --delete --keep; a_rc=$RC; lc "$L" --delete
  { [ "$a_rc$RC" = 00 ] && [ -f "$2/wip" ] && [ ! -e "$S" ]; } && ok "$1" || bad "$1" "rc=$a_rc/$RC $OUT $ERR"
}
lane; mkdir "$PT/probe1"; add "$PT/probe1"; lc "$L" --delete --keep; [ ! -e "$PT/probe1" ] || bad "probe1" "$OUT $ERR"
again "deleted by us, then made again by somebody else: it stays" "$PT/probe1"
lane; mkdir "$PT/probe2"; add "$PT/probe2"; rmdir "$PT/probe2"; lc "$L" --delete --keep; said "not there as written: $PT/probe2" || bad "probe2" "$OUT $ERR"
again "removed by the lane itself and seen gone by a --delete run: the next one there stays" "$PT/probe2"
lane; mkdir -p "$PT/nest/in"; add "$PT/nest"; add "$PT/nest/in"; lc "$L" --delete --keep
again "a listed path that went with the dir around it is off the list too" "$PT/nest/in"
lane; mkdir "$PT/claude-probe"; add "$PT/claude-probe"; lc "$L" --delete --keep
again "a probe called claude-something is no scratchpad: off the list" "$PT/claude-probe"
lane; mkdir "$PT/probe3"; add "$PT/probe3"; lc "$L" --delete --keep; mkdir "$PT/probe3"; add "$PT/probe3"; said "recorded: $PT/probe3" || bad "add anew" "$OUT"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/probe3" ]; } && ok "added again after it went: on the list again, and it goes" || bad "add anew" "rc=$RC $OUT $ERR"
lane; add "$PT/probe4"; lc "$L"; mkdir "$PT/probe4"; lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/probe4" ]; } && ok "a run without --delete takes nothing off the list" || bad "list only marks" "rc=$RC $OUT $ERR"

# The comment of an add could not be filed: the next add files it.
mkdir "$T/fb"; cp "$LC" "$PLUGIN/scripts/scratch-lib.sh" "$T/fb/"; printf '#!/bin/sh\nexit 1\n' >"$T/fb/board"; chmod +x "$T/fb/board"
lane; mkdir "$PT/nocomment"; $LC_SH "$T/fb/lane-clean" add "$L" "$PT/nocomment" >/dev/null 2>&1; r=$?; lc add "$L" "$PT/nocomment"
{ [ "$r$RC" = 10 ] && [ "$(wc -l <"$S/paths.list" | tr -d ' ')" = 1 ] && [ "$(grep -cxF "lane-clean add: $PT/nocomment" "$T/org/todos/$L.md")" = 1 ]; } && ok "add again after its comment failed: files the comment, one line on the list" || bad "add comment later" "rc=$r/$RC $OUT $ERR"

# Text on the todo changes nothing, whatever it looks like. F is a fence.
F='```'
text() {
  lane; mkdir -p "$PT/text/a" "$PT/claude-$ME/s/1721"; echo r >"$S/r.md"; echo e >"$S/keep/e"; note "$2"; lc "$L" --delete --keep
  { [ "$RC" = 0 ] && [ -d "$PT/text/a" ] && [ -d "$PT/claude-$ME/s/1721" ] && [ ! -e "$S/r.md" ] && [ -f "$S/keep/e" ]; } && ok "text: $1" || bad "text $1" "rc=$RC $OUT $ERR"
  drop
}
X="keep: r.md
created: $PT/text/a
scratch: $PT/claude-$ME/s/1721"
text "the lines from before add, at the margin" "$X"
text "in a fence" "$F
$X
$F"
text "behind a fence on a list line" "- $F
  make
  $F
$X"
text "behind a numbered fence" "1. $F sh
   make
   $F
$X"
text "opener indented 4, closer 2" "- a
    $F
    x
  $F
$X"
text "closer indented 4" "$F
x
    $F
$X"
text "closer with text behind it" "$F
x
$F (end)
$X"
text "a fence that is not closed" "$F
x
$X"
text "behind a quoted '## Comments'" "## Comments
$X"
text "prose with keep" "- --keep: narrower
- Keep: the split
evidence, keep: r.md"
printf '%s\n' "$X" >"$T/brief"; mkdir -p "$PT/text/a"; bd create brief-lane --body-file "$T/brief"; lc brief-lane --delete
{ [ "$RC" = 0 ] && [ -d "$PT/text/a" ]; } && ok "text: in the brief" || bad "brief" "rc=$RC $OUT $ERR"
rm "$T/org/todos/brief-lane.md"

# A link inside a deleted dir goes, its target stays.
lane; mkdir -p "$T/outside" "$PT/links-$L"; echo keep >"$T/outside/f"
ln -s "$T/outside" "$S/out"; ln -s "$T/outside" "$PT/links-$L/out"; ln -s "$T/outside/f" "$PT/links-$L/f"; add "$PT/links-$L"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$S" ] && [ ! -e "$PT/links-$L" ] && [ -f "$T/outside/f" ]; } && ok "links in a deleted dir go, their targets stay" || bad "links inside" "rc=$RC $OUT $ERR"
lane; ln -s "$T/outside" "$S/out"; lc "$L" --delete --keep; { [ "$RC" = 0 ] && [ ! -L "$S/out" ] && [ -f "$T/outside/f" ]; } && ok "the same with --keep" || bad "links keep" "rc=$RC $OUT $ERR"

echo "--- refused: exit 2, the reason, nothing deleted -----------------------------"
# refused DESC REASON [VICTIM]: --delete refuses, the lane's own scratch file is still there.
refused() {
  lc "$L" --delete
  if [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q "^refused: .*$2" && [ -f "$S/log" ] && [ "$(cleaned "$L")" = 0 ] && { [ -z "${3:-}" ] || [ -e "$3" ]; }; then ok "$1"; else bad "$1" "rc=$RC out=$OUT err=$ERR"; fi
}
# line DESC PATH REASON [VICTIM]: add refuses it with that reason and records nothing; and
# when it stands on the list all the same, the delete refuses.
line() {
  lc add "$L" "$2"
  if [ "$RC" = 2 ] && printf '%s' "$ERR" | tr '\n' ' ' | grep -q "^refused: .*$3" && [ ! -e "$S/paths.list" ] && ! grep -q '^lane-clean add' "$T/org/todos/$L.md"; then ok "add: $1"; else bad "add: $1" "rc=$RC out=$OUT err=$ERR"; fi
  printf '%s\n' "$2" >"$S/paths.list"; refused "delete: $1" "" "${4:-}"; rm "$S/paths.list"
}
mkdir -p "$PT/real/sub" "$PT/claude-$ME/s/1713/scratchpad/x" "$PT/claude-$((ME + 1))/s/5" "$PT/cc-socks" "$PT/skylence-build.lock" "$PT/claude-herdr-org-lanes-a" "$PT/skylence-build.lock.queue" "$T/org/pads" "$T/sys/private/tmpx"
lane
line "a path outside /private/tmp" "$T/outside" "does not lie under" "$T/outside/f"
line "a path that only starts like it" "$T/sys/private/tmpx" "does not lie under" "$T/sys/private/tmpx"
line "a home path" "~/x" "not an absolute path"
line "a relative path" "a/b" "not an absolute path"
line "an empty path" "" "not an absolute path"
line "'..' in a path" "$PT/real/../real" "'..'" "$PT/real/sub"
line "'..' at the end" "$PT/real/sub/.." "'..'" "$PT/real/sub"
line "'..' in a scratchpad" "$PT/claude-$ME/s/1713/../1713" "'..'" "$PT/claude-$ME/s/1713"
line "an empty part" "$PT//real" "empty part" "$PT/real"
line "white space at the end" "$PT/real " "white space" "$PT/real"
line "a newline in it" "$PT/real
b" "control character" "$PT/real"
line "/private/tmp itself" "$PT" "does not lie under" "$PT/real"
line "/private/tmp/ itself" "$PT/" "does not lie under" "$PT/real"
line "/tmp itself" "$T/sys/tmp" "is a link" "$PT/real"
line "claude-<uid>" "$PT/claude-$ME" "Claude sessions" "$PT/claude-$ME/s"
line "claude-<uid>/s" "$PT/claude-$ME/s" "Claude sessions" "$PT/claude-$ME/s"
line "something in a scratchpad" "$PT/claude-$ME/s/1713/scratchpad/x" "Claude sessions" "$PT/claude-$ME/s/1713/scratchpad/x"
line "no digits" "$PT/claude-$ME/s/17a" "Claude sessions"
line "the scratchpad of another user" "$PT/claude-$((ME + 1))/s/5" "Claude sessions" "$PT/claude-$((ME + 1))/s/5"
for f in skylence-build.lock skylence-build.lock.queue cc-socks claude-herdr-org-lanes-a; do line "shared: $f" "$PT/$f" "all lanes share it" "$PT/$f"; done
line "inside a shared dir" "$PT/cc-socks/1.sock" "all lanes share it"
ln -s "$PT/real" "$PT/alink"; ln -s "$T/outside" "$PT/out"; ln -s "$T/nowhere" "$PT/dangling"; ln -s "$T/outside" "$PT/claude-$ME/s/99"
line "a link" "$PT/alink" "is a link" "$PT/real/sub"
line "a link with a / behind it" "$PT/out/" "is a link" "$T/outside/f"
line "a path through a link" "$PT/out/f" "is a link" "$T/outside/f"
line "a link that leads nowhere" "$PT/dangling" "is a link"
line "a link as scratchpad" "$PT/claude-$ME/s/99" "is a link" "$T/outside/f"
[ -L "$PT/alink" ] && [ -L "$PT/dangling" ] && ok "the links themselves are still there" || bad "links" "$(ls -l "$PT")"
if [ -e "$PT/REAL" ]; then line "a path spelled otherwise than on disk" "$PT/REAL" "spelled otherwise" "$PT/real/sub"; else ok "SKIP spelling: this disk tells REAL from real"; fi
lane; rm -rf "$S"; ln -s "$T/outside" "$S"; lc "$L" --delete
{ [ "$RC" = 2 ] && said "is a link" && [ -f "$T/outside/f" ] && [ -L "$S" ]; } && ok "a link in the place of the scratch dir" || bad "scratch link" "rc=$RC $OUT $ERR"
lc path "$L"; yes "path does not go through it either" [ "$RC" = 2 ]
lc add "$L" "$PT/real"; { [ "$RC" = 2 ] && [ ! -e "$T/outside/paths.list" ]; } && ok "nor does add" || bad "add scratch link" "rc=$RC $OUT $ERR"
lane; echo "$PT/real" >"$T/otherlist"; ln -s "$T/otherlist" "$S/paths.list"; refused "a link in the place of the list" "is a link, or no readable file" "$PT/real/sub"
lane; printf '%s\n\n' "$PT/never-was" >"$S/paths.list"; refused "an empty line on the list" "not an absolute path"

# It was right when it was added: the delete checks again.
lane; mkdir -p "$PT/turned/a" "$PT/good"; add "$PT/good"; add "$PT/turned/a"; mv "$PT/turned" "$T/turned"; ln -s "$T/turned" "$PT/turned"
refused "a path that became a link after the add, and the good one stays too" "is a link" "$T/turned/a"; [ -d "$PT/good" ] && ok "one refused path stops all of it" || bad "one stops all" "$OUT"
lc "$L"; [ "$RC" = 2 ] && ok "the list says the same, exit 2" || bad "list refused" "rc=$RC $OUT"
drop

# The trees of this lane. tree_line DESC PATH COMMENT: the path is on the list from before
# the comment; add refuses it as well.
mkdir -p "$PT/ws-2"; ln -s "$PT/ws" "$T/wslink"
SES="session: 85c03edd-e92d-42e5-b454-c00b0d82205a name=x cwd="
wip() { mkdir -p "$PT/ws/tree/sub" "$PT/ws/tree/other"; echo wip >"$PT/ws/tree/sub/wip"; }
tree_line() {
  wip; lane; note "$3"; echo "$2" >"$S/paths.list"; refused "$1" "lane tree of this todo" "$PT/ws/tree/sub/wip"
  lc add "$L" "$2"; { [ "$RC" = 2 ] && said "lane tree of this todo"; } || bad "add: $1" "rc=$RC $OUT $ERR"
  drop
}
tree_line "a path that holds the lane's own tree" "$PT/ws" "$SES$PT/ws/tree"
tree_line "the tree itself" "$PT/ws/tree" "$SES$PT/ws/tree"
tree_line "a path in the tree" "$PT/ws/tree/sub" "$SES$PT/ws/tree"
tree_line "the tree named by /tmp" "$PT/ws" "$SES$T/sys/tmp/ws/tree"
tree_line "the tree named through another link" "$PT/ws" "$SES$T/wslink/tree"
tree_line "the tree named with a / behind it" "$PT/ws/tree" "$SES$PT/ws/tree/"
tree_line "the tree named before a quoted '## Comments'" "$PT/ws" "$SES$PT/ws/tree
## Comments
x"
tree_line "only a [PARKED-SESSION: ...] line names the tree" "$PT/ws/tree" "[PARKED-SESSION: uuid=85c03edd name=x cwd=$PT/ws/tree] idle, waiting"
# Any other line with a cwd= counts by the git tree it is in.
gt() { wip; git init -q "$PT/ws/tree"; tree_line "$@"; rm -rf "$PT/ws/tree/.git"; }
gt "a bullet before the session: line" "$PT/ws/tree" "- $SES$PT/ws/tree"
gt "in quotes, in a sentence" "$PT/ws/tree" "it ran with (cwd=\"$PT/ws/tree\"), see above"
gt "a dir in the git tree, in a sentence" "$PT/ws" "it ran with cwd=$PT/ws/tree/sub"
for e in . ": 5 passed" "|" "}" "!" "**" ".)" "..." "\\n"; do gt "'$e' behind it" "$PT/ws/tree" "it ran with cwd=$PT/ws/tree$e"; done
tree_line "words behind it" "$PT/ws/tree" "$SES$PT/ws/tree resumed"
if [ -d "$PT/WS" ]; then wip; tree_line "the tree in capitals" "$PT/ws" "$SES$PT/WS/Tree"; else ok "SKIP capitals: this disk tells WS from ws"; fi
if [ -d "/System/Volumes/Data$PT" ]; then wip; tree_line "the tree by /System/Volumes/Data" "$PT/ws" "$SES/System/Volumes/Data$PT/ws/tree"; else ok "SKIP /System/Volumes/Data: not on this system"; fi
wip; git init -q "$PT/ws/tree"; tree_line "the cwd is a dir in the git tree, the path another one" "$PT/ws/tree/other" "$SES$PT/ws/tree/sub"; rm -rf "$PT/ws/tree/.git"
mkdir -p "$PT/w s/t cwd=1"; tree_line "' cwd=' in the name of the tree" "$PT/w s" "$SES$PT/w s/t cwd=1"
lane; note "$SES$S"; refused "the scratch dir is the lane tree" "lane tree of this todo"
wip; lane; note "$SES$PT/ws/tree"; add "$PT/ws-2"; lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/ws-2" ] && [ -f "$PT/ws/tree/sub/wip" ]; } && ok "the neighbour of the tree goes" || bad "tree neighbour" "rc=$RC $OUT $ERR"

git init -q "$T/org"; lane; mkdir -p "$PT/claude-$ME/s/1731/scratchpad/x" "$S/probe" "$PT/plain/x"; add "$PT/claude-$ME/s/1731/scratchpad"; add "$PT/plain"
note "5 passed, cwd=$PT/claude-$ME/s/1731/scratchpad/x and cwd=$S/probe and cwd=$PT/plain/x, the daemon has cwd=/ "; lc "$L" --delete; rm -rf "$T/org/.git"
{ [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/1731/scratchpad" ] && [ ! -e "$PT/plain" ] && [ ! -e "$S" ]; } && ok "a cwd= of a probe in a sentence is no lane tree" || bad "cwd of a probe" "rc=$RC $OUT $ERR"

# Another user: id says so, the files are the real user's.
mkdir -p "$T/bin"; printf '#!/bin/sh\necho %s\n' "$((ME + 1))" >"$T/bin/id"; chmod +x "$T/bin/id"
lane; add "$PT/real"
as() { OUT=$(PATH="$T/bin:$PATH" $LC_SH "$LC" "$@" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
as "$L" --delete; { [ "$RC" = 2 ] && said "belongs to another user" && [ -d "$PT/real/sub" ] && [ -f "$S/log" ]; } && ok "a path of another user" || bad "owner" "rc=$RC $OUT $ERR"
as add "$L" "$PT/real/sub"; { [ "$RC" = 2 ] && said "belongs to another user"; } && ok "add: a path of another user" || bad "add owner" "rc=$RC $OUT $ERR"
printf '#!/bin/sh\necho "disk on %s/vol (apfs)"\n' "$PT/real" >"$T/bin/mount"; chmod +x "$T/bin/mount"; rm "$T/bin/id"
as "$L" --delete; { [ "$RC" = 2 ] && said "a volume is mounted there" && [ -d "$PT/real/sub" ]; } && ok "a volume mounted in it" || bad "mount" "rc=$RC $OUT $ERR"
drop

# Another todo of the board. OTHER is the mention, the lane has .../shared/a on its list.
n=0
other() { mkdir -p "$PT/shared/a/b"; n=$((n + 1)); bd create "other-$n" --title o; bd comment "other-$n" "$2"; lane
  if [ "$3" = refused ]; then echo "$PT/shared/a" >"$S/paths.list"; refused "$1" "another todo names it: other-$n.md" "$PT/shared/a/b"
    lc add "$L" "$PT/shared/a"; { [ "$RC" = 2 ] && said "another todo names it"; } || bad "add: $1" "rc=$RC $OUT $ERR"
  else add "$PT/shared/a"; lc "$L"; [ "$RC" = 0 ] && ok "$1" || bad "$1" "rc=$RC $OUT $ERR"; fi
  rm "$T/org/todos/other-$n.md"; drop; }
other "another todo has it on record" "lane-clean add: $PT/shared/a" refused
other "another todo names it in a sentence" "see $PT/shared/a." refused
other "another todo names it by /tmp" "see /tmp/shared/a, please" refused
other "another todo names it in capitals" "see /TMP/Shared/A" refused
other "another todo names something in it" "log: $PT/shared/a/b/c.log" refused
other "another todo names its parent" "path: $PT/shared" refused
other "another todo names its parent with a slash" "path: $PT/shared/" refused
other "another todo writes it in italics" "in _$PT/shared/a_ now" refused
other "another todo names it with a dash behind it" "$PT/shared/a- the probe" refused
other "another todo names it with /./" "path: $PT/shared/./a" refused
other "another todo names it with //" "path: $PT/shared//a" refused
other "another todo names it by a pattern" "rm $PT/shared/*" refused
mkdir -p "$PT/shared/x y"; bd create esc --title o; bd comment esc "ls $PT/shared/x\\ y"; lane; echo "$PT/shared/x y" >"$S/paths.list"; refused "another todo names it with a backslash before the space" "another todo names it: esc.md" "$PT/shared/x y"; rm "$T/org/todos/esc.md"; drop
other "another todo has deleted it: no claim" "[CLEANED: 1 path(s), 4 KB] $PT/shared/a" free
other "a neighbour is another path" "path: $PT/shared/ab and $PT/shared/a.log and $PT/shared/a-2 and $PT/shared/a_b" free
# The status of the other todo: only a complete one does not block.
for s in pending in_progress blocked verified complete; do
  bd create st-lane --title o; bd comment st-lane "path: $PT/shared/a
status: complete"; bd set-status st-lane "$s"; grep -qx "status: $s" "$T/org/todos/st-lane.md" || bad "status $s" "not set"
  mkdir -p "$PT/shared/a/b"; lane; echo "$PT/shared/a" >"$S/paths.list"
  if [ "$s" = complete ]; then lc "$L"; yes "a complete todo does not block" [ "$RC" = 0 ]; else refused "a todo that is $s blocks" "another todo names it: st-lane.md" "$PT/shared/a/b"; fi
  rm "$T/org/todos/st-lane.md"; drop
done
lane; bd create other-s --title o; bd comment other-s "log in $S/gate_1.log"; refused "another todo names the scratch dir" "another todo names it: other-s.md"; rm "$T/org/todos/other-s.md"
bd create "$L-b" --title o; bd comment "$L-b" "log in $S-b/gate_1.log"; lc "$L"; yes "the scratch dir of a longer slug is another one" [ "$RC" = 0 ]

# The board itself under /private/tmp: a path that holds it, and one in it.
mkdir -p "$PT/holder/org"; cp -R "$T/org/todos" "$PT/holder/org/"; lane; cp "$T/org/todos/$L.md" "$PT/holder/org/todos/"
( HERDR_ORG_ROOT="$PT/holder/org"
  lc add "$L" "$PT/holder"; { [ "$RC" = 2 ] && said "the board lies in it"; } || { echo "FAIL board inside: rc=$RC $OUT $ERR"; exit 1; }
  lc add "$L" "$PT/holder/org/todos"; { [ "$RC" = 2 ] && said "it lies in the board"; } || { echo "FAIL in the board: rc=$RC $OUT $ERR"; exit 1; }
  mkdir -p "$PT/holder/org/scratch/$L"; echo "$PT/holder" >"$PT/holder/org/scratch/$L/paths.list"; lc "$L" --delete; [ "$RC" = 2 ] && [ -f "$PT/holder/org/todos/$L.md" ]
) && ok "a path the board lies in, and a path in the board" || bad "board inside" "the FAIL line above"

echo "--- a disk without /private/tmp (Linux) ----------------------------------------"
( LANE_CLEAN_TEST_ROOT="$T/linux"; PT="$T/linux/tmp"; mkdir -p "$PT/claude-$ME/s/5/scratchpad" "$PT/linux-probe" "$PT/cc-socks"
  lc --roots; case "$OUT" in "tmp=$PT
"*) ;; *) echo "FAIL Linux roots: $OUT"; exit 1 ;; esac
  lane; add "$PT/claude-$ME/s/5/scratchpad"; add "$PT/linux-probe"; lc "$L" --delete
  { [ "$RC" = 0 ] && [ ! -e "$PT/claude-$ME/s/5/scratchpad" ] && [ ! -e "$PT/linux-probe" ] && [ ! -e "$S" ]; } || { echo "FAIL Linux delete: rc=$RC $OUT $ERR"; exit 1; }
  lane; lc add "$L" "$PT/cc-socks"; { [ "$RC" = 2 ] && said "all lanes share it"; } || { echo "FAIL Linux shared: rc=$RC $OUT $ERR"; exit 1; }
  echo "$PT" >"$S/paths.list"; lc "$L" --delete; { [ "$RC" = 2 ] && [ -d "$PT/cc-socks" ]; } || { echo "FAIL Linux /tmp itself: rc=$RC $OUT $ERR"; exit 1; }
) && ok "the root is /tmp: both kinds of path work, the refusals too" || bad "linux" "the FAIL line above"
i=$((i + 10))   # the subshell took some names

echo "--- no board, no todo -------------------------------------------------------"
lane
OUT=$(env -u HERDR_ORG_ROOT $LC_SH "$LC" "$L" --delete 2>&1); RC=$?; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "HERDR_ORG_ROOT unset: exit 2" || bad "unset" "rc=$RC $OUT"
printf '%s' "$OUT" | grep -q "env HERDR_ORG_ROOT=<root> .*/lane-clean" && ok "the message names the form that works" || bad "unset message" "$OUT"
OUT=$(env -u HERDR_ORG_ROOT sh -c "env HERDR_ORG_ROOT='$T/org' '$LC' path '$L'"); [ "$OUT" = "$S" ] && ok "that form works in a shell without HERDR_ORG_ROOT" || bad "env form" "$OUT"
OUT=$(env -u HERDR_ORG_ROOT $LC_SH "$LC" path "$L" 2>/dev/null); RC=$?; { [ "$RC" = 2 ] && [ -z "$OUT" ]; } && ok "path without a board: exit 2 and no output" || bad "path unset" "rc=$RC $OUT"
OUT=$(cd "$T" && HERDR_ORG_ROOT=org $LC_SH "$LC" "$L" --delete 2>&1); RC=$?; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "HERDR_ORG_ROOT relative: exit 2" || bad "relative" "rc=$RC $OUT"
lc nosuch --delete; yes "no such todo: exit 2" [ "$RC" = 2 ]
lc path nosuch; { [ "$RC" = 2 ] && [ -z "$OUT" ] && [ ! -e "$T/org/scratch/nosuch" ]; } && ok "path without a todo: exit 2, nothing made" || bad "path nosuch" "rc=$RC $OUT"
lc path nosuch-2 --no-todo; { [ "$RC" = 0 ] && [ "$OUT" = "$T/org/scratch/nosuch-2" ] && [ -d "$OUT/keep" ]; } && ok "path --no-todo, for the two scripts: makes it" || bad "path --no-todo" "rc=$RC $OUT $ERR"
lc path nosuch --no-tod; { [ "$RC" = 2 ] && [ ! -e "$T/org/scratch/nosuch" ]; } && ok "path with another flag: exit 2, nothing made" || bad "path flag" "rc=$RC $OUT"
lc add nosuch "$PT/real"; { [ "$RC" = 2 ] && [ ! -e "$T/org/scratch/nosuch" ]; } && ok "add without a todo: exit 2, nothing made" || bad "add nosuch" "rc=$RC $OUT"
lc add "$L"; yes "add without a path: exit 2" [ "$RC" = 2 ]
mv "$T/org/todos/$L.md" "$T/moved"; lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the todo is gone: exit 2, the scratch dir stays" || bad "todo gone" "rc=$RC $OUT"
sed "s/^id: .*/id: else/" "$T/moved" >"$T/org/todos/$L.md"; lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the file is another todo: exit 2" || bad "todo id" "rc=$RC $OUT"
cp "$T/moved" "$T/org/todos/$L.md"; chmod 000 "$T/org/todos/$L.md"
if [ -r "$T/org/todos/$L.md" ]; then ok "SKIP unreadable todo: this user reads everything"; else lc "$L" --delete; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "the todo cannot be read: exit 2" || bad "unreadable" "rc=$RC $OUT"; fi
chmod 644 "$T/org/todos/$L.md"
for s in ../x a/b "" -x "a b"; do lc "$s" --delete; [ "$RC" = 2 ] && ok "slug '$s': exit 2" || bad "slug $s" "rc=$RC $OUT"; done
lc path ../x; yes "path ../x: exit 2" [ "$RC" = 2 ]
lc "$L" --delte; { [ "$RC" = 2 ] && [ -f "$S/log" ]; } && ok "an unknown flag: exit 2" || bad "flag" "rc=$RC"

echo "--- a delete that fails -------------------------------------------------------"
mode() { ls -ld "$1" | cut -c1-10; }
# The folder around it is read-only, and that one is outside the path.
lane; mkdir -p "$PT/locked/in"; echo x >"$PT/locked/in/f"; add "$PT/locked/in"; chmod 555 "$PT/locked"
lc "$L" --delete
if [ ! -e "$PT/locked/in" ]; then ok "SKIP failed delete: this user deletes everything"
else { [ "$RC" = 1 ] && said "NOT deleted: $PT/locked/in" && [ -f "$S/paths.list" ] && grep -q "^\[CLEANED: 0 path(s).*NOT deleted: $PT/locked/in" "$T/org/todos/$L.md"; } && ok "exit 1, said on stderr and in the line; the list stays with it" || bad "failed delete" "rc=$RC $OUT $ERR"; fi
[ "$(mode "$PT/locked")" = dr-xr-xr-x ] && ok "the folder around it keeps its mode" || bad "parent mode" "$(mode "$PT/locked")"
chmod 755 "$PT/locked"
lc "$L" --delete; { [ "$RC" = 0 ] && [ ! -e "$PT/locked/in" ]; } && ok "the next run finishes it" || bad "retry" "rc=$RC $OUT $ERR"

# Read-only dirs, as the Go module cache has them.
ro() { mkdir -p "$1/m@v1/sub"; echo x >"$1/m@v1/sub/f"; ln -s "$T/rodir" "$1/m@v1/link"; chmod -R a-w "$1/m@v1/sub"; chmod a-w "$1/m@v1"; }
mkdir "$T/rodir"; echo c >"$T/rodir/c"; chmod 555 "$T/rodir"
lane; ro "$S/gomod"; ro "$PT/gomod"; add "$PT/gomod"; lc "$L" --delete --keep
{ [ "$RC" = 0 ] && [ ! -e "$S/gomod" ] && [ ! -e "$PT/gomod" ]; } && ok "a tree with read-only dirs goes" || bad "read-only tree" "rc=$RC $OUT $ERR"
{ [ -f "$T/rodir/c" ] && [ "$(mode "$T/rodir")" = dr-xr-xr-x ]; } && ok "a read-only dir that a link in it points to keeps its mode" || bad "link target mode" "$(mode "$T/rodir")"
drop
if [ "$(id -u)" = 0 ]; then ok "SKIP claim at the first try: root needs no second one"; else
  lane; ro "$PT/gomod"; add "$PT/gomod"; bd create late --title o; during rm "echo 'see $PT/gomod' >>'$T/org/todos/late.md'" --delete
  { [ "$RC" = 1 ] && said "another todo names it: late.md" && [ -f "$PT/gomod/m@v1/sub/f" ] && [ "$(mode "$PT/gomod/m@v1/sub")" = dr-xr-xr-x ]; } && ok "claimed before the write permission is given: it stays as it is" || bad "claim before chmod" "rc=$RC $OUT $ERR"
  chmod -R u+w "$PT/gomod"; rm "$T/org/todos/late.md"
fi

echo "--- --build-dirs ---------------------------------------------------------------"
G="$T/tree one"; git init -q -b main "$G"; printf 'target/\nnode_modules/\n' >"$G/.gitignore"; echo a >"$G/a"; git -C "$G" add .gitignore a; git -C "$G" commit -q -m x
fill() { mkdir -p "$G/target/debug" "$G/node_modules/p" "$G/sub/target"; echo o >"$G/target/debug/o"; echo o >"$G/node_modules/p/o"; echo o >"$G/sub/target/o"; }
tree() { lane; note "session: 85c03edd-e92d-42e5-b454-c00b0d82205a name=$L cwd=$1"; }
bdirs() { lc "$L" --delete --build-dirs --cwd "$1"; }
fill; tree "$G"; lc "$L" --delete; { [ "$RC" = 0 ] && [ -f "$G/target/debug/o" ]; } && ok "without the flag the build dirs stay" || bad "no flag" "rc=$RC $OUT $ERR"
bdirs "$G"; { [ "$RC" = 0 ] && [ ! -e "$G/target" ] && [ ! -e "$G/node_modules" ] && [ -f "$G/sub/target/o" ] && [ -f "$G/a" ] && [ -z "$(git -C "$G" status --porcelain -uno)" ]; } && ok "target/ and node_modules/ at the top go, nothing else" || bad "build dirs" "rc=$RC $OUT $ERR"
bdirs "$G"; { [ "$RC" = 0 ] && said "nothing to delete"; } && ok "again: a no-op" || bad "again" "rc=$RC $OUT $ERR"
# brefused DESC REASON TREE: target/ and the scratch file stay.
brefused() { d=$1; r=$2; bdirs "$3"; if [ "$RC" = 2 ] && printf '%s' "$ERR" | grep -q "^refused: .*$r" && [ -f "$G/target/debug/o" ] && [ -f "$S/log" ]; then ok "$d"; else bad "$d" "rc=$RC out=$OUT err=$ERR"; fi; }
fill; tree "$G"; brefused "--cwd is not the tree on the todo" "not the lane tree on the todo" "$T/outside"
tree "$G"; lc "$L" --delete --build-dirs; { [ "$RC" = 2 ] && said "say which tree with --cwd" && said "$G" && [ -f "$G/target/debug/o" ] && [ -f "$S/log" ]; } && ok "no --cwd: refused, and it names the tree of the todo" || bad "no --cwd" "rc=$RC $OUT $ERR"
lane; brefused "the todo names no tree" "not the lane tree on the todo" "$G"
lane; note "it ran in cwd=$G"; brefused "only a session: line names a lane tree" "not the lane tree on the todo" "$G"
tree "$G"; note "session: 85c03edd-e92d-42e5-b454-c00b0d82205b name=x cwd=$T/outside"
bdirs "$G"; { [ "$RC" = 0 ] && [ ! -e "$G/target" ]; } && ok "two trees: --cwd says which" || bad "two trees cwd" "rc=$RC $OUT $ERR"
fill; git init -q "$G/target/debug/inner"; tree "$G/target"; brefused "a folder in a tree is no tree" "not the top of a git tree" "$G/target"
ln -s "$G" "$T/treelink"; tree "$T/treelink"; brefused "a tree behind a link" "is a link" "$T/treelink"
git -C "$G" add -f target/debug/o; tree "$G"; brefused "git tracks a file in it" "git tracks files in it" "$G"
git -C "$G" rm -q --cached target/debug/o
printf 'node_modules/\n' >"$G/.gitignore"; tree "$G"; brefused "git does not ignore it" "does not ignore it" "$G"
printf 'target\nnode_modules/\n' >"$G/.gitignore"; mv "$G/target" "$T/elsewhere"; ln -s "$T/elsewhere" "$G/target"; tree "$G"; brefused "target/ is a link" "is a link" "$G"
rm "$G/target"; mv "$T/elsewhere" "$G/target"
tree "$T/removed"; bdirs "$T/removed"; { [ "$RC" = 0 ] && [ ! -e "$S" ]; } && ok "the tree is gone: no error, the scratch goes" || bad "tree gone" "rc=$RC $OUT $ERR"

echo "lane-clean ($LC_SH): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
