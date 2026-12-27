#!/bin/bash
# review-package.test.sh: scripts/review-package over a throwaway repo, and
# the placeholder contract of templates/reviewer-delta-brief.md. No herdr, no
# key, no network.
#
# Run: bash plugins/herdr-agent-org/tests/review/review-package.test.sh
# RP_SH=dash (or bash) runs review-package under that shell instead of sh.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../.." && pwd)
RP="$PLUGIN/scripts/review-package"
T="$PLUGIN/templates/reviewer-delta-brief.md"
T1="$PLUGIN/templates/reviewer-brief.md"

command -v git >/dev/null 2>&1 || { echo "SKIP: git not installed"; exit 0; }

TMP=$(mktemp -d)
SLUG="rptest-$$"
cleanup() {
  rm -rf "$TMP"
}
trap cleanup EXIT
export HERDR_ORG_ROOT="$TMP/org"; mkdir "$HERDR_ORG_ROOT"
SCR="$HERDR_ORG_ROOT/scratch/$SLUG"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
RP_SH=${RP_SH:-sh}
rp() { OUT=$($RP_SH "$RP" "$@" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err"); }

# main: base; feat branches off it (f1 b.txt, later f2 c.txt); main then moves
# on (m1 main-only.txt), so a two-dot PR diff would drag main-only.txt in.
R="$TMP/repo"; git init -q -b main "$R"
c() { printf '%s\n' "$2" >"$R/$1"; git -C "$R" add "$1"; git -C "$R" commit -q -m "$3"; }
c a.txt base "base commit"
git -C "$R" checkout -q -b feat
c b.txt one "feat f1 subject"
F1=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q main
c main-only.txt moved "main m1 subject"
M1=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q feat
c c.txt two "feat f2 subject"

echo "--- review-package -------------------------------------------------------"
rp --slug "$SLUG" --cwd "$R" --base main --head feat
P="$SCR/review.diff"
if [ $RC -eq 0 ] && [ -s "$P" ] && printf '%s' "$OUT" | grep -qF "$P" && printf '%s' "$OUT" | grep -q "$(wc -l <"$P" | tr -d ' ') lines"; then ok "whole PR: review.diff written in the scratch dir of the lane, path and line count printed"; else bad "pr package" "rc=$RC out=$OUT err=$ERR"; fi
if grep -qF 'git diff --stat main...feat' "$P" && grep -qF 'git diff -U10 main...feat' "$P" && grep -qF 'git log --oneline main..feat' "$P"; then ok "whole PR: THREE dots on both diffs, two dots on the log (named in the package)"; else bad "pr dots" "$(grep '^#' "$P")"; fi
if grep -q 'b.txt' "$P" && grep -q 'c.txt' "$P" && ! grep -q 'main-only.txt' "$P" && grep -q 'feat f2 subject' "$P" && ! grep -q 'main m1 subject' "$P"; then ok "whole PR: a main that moved on contributes no file and no commit"; else bad "pr content" "$(cat "$P")"; fi
grep -q '^@@' "$P" && [ "$(grep -c '^ ' "$P")" -ge 0 ] && ok "whole PR: full -U10 diff body present" || bad "pr body" "$(cat "$P")"

rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat
P2="$SCR/review2.diff"
if [ $RC -eq 0 ] && [ -s "$P2" ] && printf '%s' "$OUT" | grep -qF "$P2" && grep -qF "git diff -U10 $F1..feat" "$P2" && grep -qF "git diff --stat $F1..feat" "$P2" && grep -qF "git log --oneline $F1..feat" "$P2"; then ok "delta: review2.diff in the scratch dir, two dots on the log and both diffs"; else bad "delta package" "rc=$RC out=$OUT err=$ERR head=$(grep '^#' "$P2" 2>/dev/null)"; fi
if grep -q 'c.txt' "$P2" && ! grep -q '^diff --git a/b.txt' "$P2" && grep -q 'feat f2 subject' "$P2" && ! grep -q 'feat f1 subject' "$P2"; then ok "delta: only the commits and files after --from"; else bad "delta content" "$(cat "$P2")"; fi
rp --slug "$SLUG" --cwd "$R" --from "$M1" --to feat --out "$TMP/offbranch.diff"
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'ancestor' && [ ! -e "$TMP/offbranch.diff" ] && ok "delta: a --from off the branch (not an ancestor of --to) is refused, nothing written" || bad "delta off-branch" "rc=$RC err=$ERR"

# One place for all three scripts, and the old names without a board.
. "$PLUGIN/scripts/scratch-lib.sh"
[ "$(lane_file "$SLUG" review.diff)" = "$P" ] && [ "$(sh "$PLUGIN/scripts/lane-clean" path "$SLUG" --no-todo)" = "$SCR" ] && ok "scratch-lib, lane-clean path and review-package name one place" || bad "one place" "$(lane_file "$SLUG" review.diff)"
[ "$(unset HERDR_ORG_ROOT; lane_file s review.diff; lane_file s review3.diff; lane_file s gate_2.log)" = "/tmp/s_review.diff
/tmp/s_review3.diff
/tmp/gate_s_2.log" ] && ok "without HERDR_ORG_ROOT: the /tmp names of before" || bad "old names" "$(unset HERDR_ORG_ROOT; lane_file s review.diff)"
# review-gate-check reads that package: one that is too big shows in what it says.
cp "$P" "$TMP/p.keep"; awk 'BEGIN { for (i = 0; i < 9000; i++) print "xxxxxxxxxx" }' >"$P"
gc() { JEV_CORPUS=0 JEV_DISABLE=1 sh "$PLUGIN/scripts/review-gate-check" "$1" --cwd "$R" --base main --head feat --send-diff 2>&1; }
case "$(gc "$SLUG") / $(gc "$SLUG-none")" in *exceeds*/*exceeds*) false ;; *exceeds*/*) ;; *) false ;; esac && ok "review-gate-check --send-diff takes the package from there" || bad "gate-check place" "$(gc "$SLUG")"
cp "$TMP/p.keep" "$P"
OUT=$(HERDR_ORG_ROOT="$TMP/no-such" $RP_SH "$RP" --slug "$SLUG" --cwd "$R" --base main --head feat 2>&1); RC=$?
[ $RC -eq 2 ] && [ ! -e "$TMP/no-such" ] && ok "HERDR_ORG_ROOT is no folder: exit 2, nothing written" || bad "no board dir" "rc=$RC out=$OUT"
rp --slug "$SLUG-o" --cwd "$R" --base main --head feat --out "$TMP/o.diff"
[ $RC -eq 0 ] && [ ! -e "$SCR-o" ] && ok "with --out no scratch dir is made" || bad "out no scratch" "rc=$RC err=$ERR"

rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --out "$TMP/custom.diff"
[ $RC -eq 0 ] && [ -s "$TMP/custom.diff" ] && printf '%s' "$OUT" | grep -qF "$TMP/custom.diff" && ok "--out overrides the package path" || bad "out" "rc=$RC out=$OUT err=$ERR"

rm -f "$P"
git -C "$R" checkout -q main
rp --slug "$SLUG" --cwd "$R" --base main --head feat
[ $RC -ne 0 ] && [ $RC -ne 2 ] && printf '%s' "$ERR" | grep -q 'HEAD' && [ ! -e "$P" ] && ok "HEAD is not --head: refused, nothing written" || bad "head moved" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat
[ $RC -ne 0 ] && [ $RC -ne 2 ] && printf '%s' "$ERR" | grep -q 'HEAD' && ok "HEAD is not --to: refused" || bad "to moved" "rc=$RC err=$ERR"
git -C "$R" checkout -q feat

rp --slug "$SLUG" --cwd "$R" --base main --head feat --from "$F1" --to feat
[ $RC -eq 2 ] && ok "both ranges at once: usage error (exit 2)" || bad "both modes" "rc=$RC"
rp --slug "$SLUG" --cwd "$R"
[ $RC -eq 2 ] && ok "no range: usage error (exit 2)" || bad "no mode" "rc=$RC"
rp --slug "$SLUG" --cwd "$R" --base main --head no-such-ref
[ $RC -eq 2 ] && ok "unresolvable ref: usage error (exit 2)" || bad "bad ref" "rc=$RC"
rp --cwd "$R" --base main --head feat
[ $RC -eq 2 ] && ok "no --slug: usage error (exit 2)" || bad "no slug" "rc=$RC"

echo "--- bounce 1/3 fixes (review I5 m5 m5b) ----------------------------------"
# R1: the fix tip was rebased onto a main that merged two other PRs.
R2="$TMP/repo2"; git init -q -b main "$R2"
c2() { printf '%s\n' "$2" >"$R2/$1"; git -C "$R2" add "$1"; git -C "$R2" commit -q -m "$3"; }
c2 a.txt base "base commit"
git -C "$R2" checkout -q -b feat
c2 b.txt one "feat round-1 work"
OLDTIP=$(git -C "$R2" rev-parse HEAD)
c2 fix.txt fixed "bounce fix"
git -C "$R2" checkout -q main
c2 other-pr.txt x "other PR merged"
c2 other-pr2.txt y "second other PR merged"
git -C "$R2" checkout -q feat
git -C "$R2" rebase -q main >/dev/null 2>&1
rp --slug "$SLUG" --cwd "$R2" --from "$OLDTIP" --to feat --out "$TMP/r1.diff"
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'range-diff' && printf '%s' "$ERR" | grep -q 'ancestor' && [ ! -e "$TMP/r1.diff" ] && ok "R1: --from not an ancestor of --to after a rebase: exit 2, names git range-diff, nothing written" || bad "R1 rebased" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --out "$TMP/no-such-dir/x.diff"
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'directory' && ! printf '%s' "$ERR" | grep -q 'merge base' && ok "m5: a missing --out directory is named as such, before any git work" || bad "out dir" "rc=$RC err=$ERR"
P3="$SCR/review3.diff"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --round 3
[ $RC -eq 0 ] && [ -s "$P3" ] && printf '%s' "$OUT" | grep -qF "$P3" && ok "m5b: --round 3 writes review3.diff" || bad "round 3" "rc=$RC out=$OUT err=$ERR"
printf 'round-3 evidence\n' >>"$P3"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --round 3
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--force' && grep -q 'round-3 evidence' "$P3" && ok "m5b: an existing delta package is refused without --force, left as it was" || bad "no overwrite" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --round 3 --force
[ $RC -eq 0 ] && ! grep -q 'round-3 evidence' "$P3" && ok "m5b: --force replaces it" || bad "force" "rc=$RC err=$ERR"
[ -e "$P" ] || $RP_SH "$RP" --slug "$SLUG" --cwd "$R" --base main --head feat >/dev/null 2>&1
rp --slug "$SLUG" --cwd "$R" --base main --head feat
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q -- '--force' && ok "m5b: an existing whole-PR package is refused without --force too" || bad "pr no overwrite" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R" --base main --head feat --round 2 --force
[ $RC -eq 2 ] && ok "--round on a whole-PR package: usage error (exit 2)" || bad "round on pr" "rc=$RC"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --round 1 --force
[ $RC -eq 2 ] && ok "--round 1: usage error (a delta is round 2 or later)" || bad "round 1" "rc=$RC"
# m-i (round 2): --out naming an existing directory is refused with or
# without --force, and nothing (no tmp file) lands in that directory.
mkdir -p "$TMP/outdir"
for f in "" --force; do
  rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --out "$TMP/outdir" $f
  [ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'directory' && [ -z "$(ls -A "$TMP/outdir")" ] && ok "m-i: --out <existing directory>${f:+ $f}: refused (exit 2), nothing written there" || bad "out is dir${f:+ $f}" "rc=$RC out=$OUT err=$ERR ls=$(ls -A "$TMP/outdir")"
done

echo "--- delta over merges of main (0.1.11, peer orch-bench-m3 lesson 3) ------"
# feat: round-1 work, then main is merged in TWICE (one clean, one conflicting
# on shared.txt, resolved by hand), then the bounce fix. A two-dot diff would
# carry main's files; the package must carry only the branch's own commits
# plus each merge's resolution edits.
R3="$TMP/repo3"; git init -q -b main "$R3"
c3() { printf '%s\n' "$2" >"$R3/$1"; git -C "$R3" add "$1"; git -C "$R3" commit -q -m "$3"; }
c3 a.txt base "base commit"
c3 shared.txt base "shared base"
git -C "$R3" checkout -q -b feat
c3 b.txt one "feat round-1 work"
RTIP=$(git -C "$R3" rev-parse HEAD)
git -C "$R3" checkout -q main
c3 main-only.txt moved "main moved on"
git -C "$R3" checkout -q feat
git -C "$R3" merge -q --no-edit main >/dev/null 2>&1
git -C "$R3" checkout -q main
c3 shared.txt from-main "main edits shared"
git -C "$R3" checkout -q feat
c3 shared.txt from-feat "feat edits shared"
git -C "$R3" merge -q --no-edit main >/dev/null 2>&1
printf 'resolved-by-hand\n' >"$R3/shared.txt"; git -C "$R3" add shared.txt; git -C "$R3" commit -q --no-edit
c3 fix.txt fixed "bounce fix"
rp --slug "$SLUG" --cwd "$R3" --from "$RTIP" --to feat --base main --out "$TMP/merges.diff"
PM="$TMP/merges.diff"
if [ $RC -eq 0 ] && grep -q '^# MERGES IN RANGE: 2 merge commit' "$PM" && printf '%s' "$ERR" | grep -q '2 merge commit'; then ok "merges in the delta: named in a MERGES IN RANGE header line and on stderr"; else bad "merges header" "rc=$RC err=$ERR head=$(grep '^#' "$PM" 2>/dev/null)"; fi
own=$(sed -n '/^# git log --first-parent --no-merges -p/,/^# MERGE /p' "$PM")
if printf '%s' "$own" | grep -q '^diff --git a/fix.txt' && printf '%s' "$own" | grep -q 'feat edits shared' && ! printf '%s' "$own" | grep -q 'main-only.txt' && ! printf '%s' "$own" | grep -q 'main moved on'; then ok "merges in the delta: the branch's own commits are diffed, main's file and commit are not"; else bad "merges own" "$own"; fi
[ "$(grep -c '^# git show --remerge-diff' "$PM")" = 2 ] && sed -n '/^# git show --remerge-diff/,$p' "$PM" | grep -q 'resolved-by-hand' && ok "merges in the delta: each merge follows with its remerge-diff; the hand resolution is visible" || bad "remerge" "$(sed -n '/^# git show --remerge-diff/,$p' "$PM")"
[ "$(grep -c '^# MERGE .* brought in the base' "$PM")" = 2 ] && grep -A1 '^# MERGE .* brought in the base' "$PM" | grep -q 'main moved on' && ! grep -q '^diff --git a/main-only.txt' "$PM" && grep -q '2 merged the base in' "$PM" && ok "main merges (second parent in --base): their commits LISTED under each merge, never diffed (review I1)" || bad "main merges listed" "$(grep -A2 '^# MERGE' "$PM")"
rp --slug "$SLUG" --cwd "$R" --from "$F1" --to feat --out "$TMP/nomerge.diff"
! grep -q 'MERGES IN RANGE' "$TMP/nomerge.diff" && grep -qF "# git diff -U10 $F1..feat" "$TMP/nomerge.diff" && ok "merge-free delta: packaged exactly as before (no MERGES line, plain two-dot diff)" || bad "nomerge" "$(grep '^#' "$TMP/nomerge.diff")"
# Review I1: a same-branch co-worker's commits brought in by a plain `git pull`
# (a merge, not a rebase) must reach the package. Worker A commits r1 (the
# reviewed tip), co-worker B commits security.txt on the same branch, A
# commits w2, then pulls (merges) B's work, then the fix.
R4="$TMP/repo4"; git init -q -b main "$R4"
c4() { printf '%s\n' "$2" >"$R4/$1"; git -C "$R4" add "$1"; git -C "$R4" commit -q -m "$3"; }
c4 a.txt base "base commit"
git -C "$R4" checkout -q -b feat
c4 r1.txt one "worker A round-1"
R4TIP=$(git -C "$R4" rev-parse HEAD)
git -C "$R4" checkout -q -b coworker
c4 security.txt co-worker-secret-check "co-worker B security"
git -C "$R4" checkout -q feat
c4 w2.txt two "worker A w2"
git -C "$R4" merge -q --no-ff --no-edit coworker >/dev/null 2>&1
c4 fix.txt fixed "worker A fix"
rp --slug "$SLUG" --cwd "$R4" --from "$R4TIP" --to feat --base main --out "$TMP/coworker.diff"
PC="$TMP/coworker.diff"
if [ $RC -eq 0 ] && grep -q '^diff --git a/security.txt' "$PC" && grep -q 'co-worker-secret-check' "$PC" && grep -q '^# MERGE .* did NOT bring in the base' "$PC" && grep -A1 '^# MERGE .* did NOT bring in the base' "$PC" | grep -q 'co-worker B security' && grep -q '1 did not' "$PC"; then ok "co-worker pull merge (second parent not in --base): its commits are listed AND diffed, never dropped (review I1)"; else bad "coworker" "rc=$RC err=$ERR head=$(grep '^#' "$PC" 2>/dev/null)"; fi
rp --slug "$SLUG" --cwd "$R3" --from "$RTIP" --to feat --out "$TMP/nobase.diff"
[ $RC -eq 0 ] && grep -q '^diff --git a/main-only.txt' "$TMP/nobase.diff" && printf '%s' "$ERR" | grep -q 'origin/main unresolved' && grep -q '0 merged the base in' "$TMP/nobase.diff" && ok "default base origin/main unresolvable: nothing is excluded, every merge's commits are included" || bad "nobase" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R3" --from "$RTIP" --to feat --base no-such-ref --out "$TMP/badbase.diff"
[ $RC -eq 2 ] && printf '%s' "$ERR" | grep -q 'cannot resolve --base no-such-ref' && [ ! -e "$TMP/badbase.diff" ] && ok "an explicit --base that does not resolve: refused (exit 2), nothing written" || bad "badbase" "rc=$RC err=$ERR"
rp --slug "$SLUG" --cwd "$R3" --from "$RTIP" --to feat --base main --out "$TMP/merges-net.diff"
[ $RC -eq 0 ] && ! printf '%s' "$ERR" | grep -q 'WARNING' && ! grep -q '^# WARNING UNCOVERED' "$TMP/merges-net.diff" && grep '^# PATHS WITHOUT A DIFF HERE' "$TMP/merges-net.diff" | grep -q 'main-only.txt' && ok "coverage net: main's file, excluded with a base merge, is named as excluded, never as a warning (review I1-r2)" || bad "net base quiet" "rc=$RC err=$ERR head=$(grep '^#' "$TMP/merges-net.diff" | head -4)"
# Review I1-r2 (P1): a merge NESTED on the co-worker's side (B merged main
# into B's branch and added evil.txt in that merge commit) keeps its
# resolution edits in the package.
R5="$TMP/repo5"; git init -q -b main "$R5"
c5() { printf '%s\n' "$2" >"$R5/$1"; git -C "$R5" add "$1"; git -C "$R5" commit -q -m "$3"; }
c5 a.txt base "base"
git -C "$R5" checkout -q -b feat
c5 r1.txt one "A round-1"
R5TIP=$(git -C "$R5" rev-parse HEAD)
git -C "$R5" checkout -q main
c5 m1.txt main1 "main moved"
git -C "$R5" checkout -q feat
git -C "$R5" checkout -q -b coworker
c5 b1.txt bee "B work"
git -C "$R5" merge -q --no-ff --no-commit main >/dev/null 2>&1
printf 'EVIL-RESOLUTION-LINE\n' >"$R5/evil.txt"; git -C "$R5" add evil.txt
git -C "$R5" commit -q --no-edit
git -C "$R5" checkout -q feat
c5 w2.txt two "A w2"
git -C "$R5" merge -q --no-ff --no-edit coworker >/dev/null 2>&1
c5 fix.txt fixed "A fix"
rp --slug "$SLUG" --cwd "$R5" --from "$R5TIP" --to feat --base main --out "$TMP/nested.diff"
PN="$TMP/nested.diff"
if [ $RC -eq 0 ] && grep -q '^diff --git a/evil.txt' "$PN" && grep -q 'EVIL-RESOLUTION-LINE' "$PN" && grep -q '^diff --git a/b1.txt' "$PN" && ! printf '%s' "$ERR" | grep -q 'WARNING'; then ok "co-worker side holding its own merge (evil.txt added in it): that merge's resolution edits are in the package, no coverage warning (review I1-r2 P1)"; else bad "nested coworker merge" "rc=$RC err=$ERR evil=$(grep -c 'evil.txt' "$PN" 2>/dev/null)"; fi
# The net itself: a git whose patch output loses evil.txt (a shim on PATH)
# must leave a warning on stderr and in the header, naming the path.
REALGIT=$(command -v git)
mkdir -p "$TMP/shim"
cat >"$TMP/shim/git" <<EOF
#!/bin/sh
case " \$* " in
  *" -p "*|*" --remerge-diff "*|*" --cc "*)
    "$REALGIT" "\$@" >"$TMP/shim.out"; rc=\$?
    awk '/^diff --/ { drop = (\$0 ~ /evil\.txt/) } /^commit / { drop = 0 } !drop' "$TMP/shim.out"
    exit \$rc ;;
esac
exec "$REALGIT" "\$@"
EOF
chmod +x "$TMP/shim/git"
OUT=$(PATH="$TMP/shim:$PATH" $RP_SH "$RP" --slug "$SLUG" --cwd "$R5" --from "$R5TIP" --to feat --base main --out "$TMP/lossy.diff" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err")
if [ $RC -eq 0 ] && ! grep -q '^diff --git a/evil.txt' "$TMP/lossy.diff" && printf '%s' "$ERR" | grep 'WARNING' | grep -q 'evil.txt' && grep '^# WARNING UNCOVERED' "$TMP/lossy.diff" | grep -q 'evil.txt' && ! grep '^# WARNING UNCOVERED' "$TMP/lossy.diff" | grep -q 'fix.txt'; then ok "coverage net: a path in git diff --name-only F..T with no diff in the package is warned on stderr and in the header (review I1-r2)"; else bad "net warns" "rc=$RC err=$ERR head=$(grep '^#' "$TMP/lossy.diff" 2>/dev/null | head -4)"; fi
# A git without remerge (a shim refusing it): the --cc fallback still shows
# the nested merge's evil.txt, and the net counts `diff --cc` as covered.
mkdir -p "$TMP/oldgit"
cat >"$TMP/oldgit/git" <<EOF
#!/bin/sh
case " \$* " in *" --diff-merges=remerge "*|*" --remerge-diff "*) echo "fatal: unrecognized argument" >&2; exit 129 ;; esac
exec "$REALGIT" "\$@"
EOF
chmod +x "$TMP/oldgit/git"
OUT=$(PATH="$TMP/oldgit:$PATH" $RP_SH "$RP" --slug "$SLUG" --cwd "$R5" --from "$R5TIP" --to feat --base main --out "$TMP/oldgit.diff" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err")
[ $RC -eq 0 ] && grep -q 'git too old for --diff-merges=remerge' "$TMP/oldgit.diff" && grep -q 'EVIL-RESOLUTION-LINE' "$TMP/oldgit.diff" && ! printf '%s' "$ERR" | grep -q 'WARNING' && ok "git without remerge: the --cc fallback keeps the nested merge's evil.txt, no coverage warning" || bad "cc fallback" "rc=$RC err=$ERR head=$(grep '^#' "$TMP/oldgit.diff" 2>/dev/null | head -5)"

echo "--- templates/reviewer-delta-brief.md ------------------------------------"
if [ -f "$T" ]; then
  # The line after "PLACEHOLDERS" is the fill-in list; a "KEPT AS WRITTEN"
  # line names angle-bracket tokens that are quoted command syntax.
  LIST=$(sed -n '1,/-->/p' "$T" | sed -n '/^PLACEHOLDERS/{n;p;}' | grep -o '<[^<>]*>' | sort -u)
  KEPT=$(sed -n '1,/-->/p' "$T" | grep '^KEPT AS WRITTEN' | grep -o '<[^<>]*>' | sort -u)
  BODY=$(sed '1,/-->/d' "$T")
  for p in '<slug>' '<from>' '<to>' '<round-1 report pointer>' '<orchestrator-agent>'; do
    printf '%s\n' "$LIST" | grep -qxF "$p" || bad "placeholder list" "missing $p in the top comment"
  done
  printf '%s\n' "$LIST" | grep -qxF '<orchestrator-agent>' && ok "the top comment lists the issue's placeholders" || true
  stale=""
  while IFS= read -r p; do printf '%s' "$BODY" | grep -qF "$p" || stale="$stale $p"; done <<EOF
$LIST
EOF
  [ -z "$stale" ] && ok "every listed placeholder is used in the template" || bad "stale placeholders" "$stale"
  FILLED=$BODY
  while IFS= read -r p; do FILLED=${FILLED//"$p"/FILLED}; done <<EOF
$LIST
EOF
  while IFS= read -r p; do [ -n "$p" ] && FILLED=${FILLED//"$p"/}; done <<EOF
$KEPT
EOF
  left=$(printf '%s\n' "$FILLED" | grep -o '<[^<>]*>' | sort -u | tr '\n' ' ')
  [ "$KEPT" = '<path>' ] && ok "the only KEPT token is <path> (the NEVER line's ls -la syntax)" || bad "kept list" "$KEPT"
  [ -z "$left" ] && ok "sed of the documented placeholder list leaves no <...> placeholder" || bad "unfilled" "$left"
  same=0; total=0
  for prefix in 'You are the review lane for todo' 'VERDICT, forced' 'REPORT: the full report' 'NEVER: '; do
    total=$((total + 1))
    line=$(grep -m1 "^$prefix" "$T1")
    [ -n "$line" ] && grep -qxF -- "$line" "$T" && same=$((same + 1))
  done
  [ "$same" = "$total" ] && ok "conduct, verdict, report/close-out and NEVER lines are verbatim from reviewer-brief.md ($same/$total)" || bad "verbatim blocks" "$same/$total"
  grep -q 'review<round>.diff' "$T" && grep -q -- '--round <round>' "$T" && grep -q 'range-diff' "$T" && grep -q 'CLOSED' "$T" && grep -q 'MINOR-DEFERRED' "$T" && grep -q 'STAGE 1' "$T" && grep -q 'STAGE 2' "$T" && grep -q 'review-package' "$T" && ok "template names the per-round delta package, --round, range-diff, CLOSED, MINOR-DEFERRED, both stages, review-package" || bad "sections" "$(grep -n '' "$T" | head -5)"
else
  bad "delta template" "$T missing"
fi

echo
echo "review-package: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || exit 1
