#!/bin/sh
# trust-repos.test.sh: trust-repos against a synthetic CLAUDE_CONFIG_DIR, never
# the real ~/.claude.json.
#
# Run: sh plugin/tests/setup/trust-repos.test.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
TR="$HERE/../../scripts/trust-repos"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
T=$(cd "$TMP" && pwd -P)   # macOS temp dirs sit behind a symlink; keys are physical paths

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }

mkdir -p "$T/cfg" "$T/code/orgA/repo1/.git" "$T/code/orgA/plain" "$T/code/orgB/.git" "$T/code/empty"
mkdir -p "$T/code/orgA/repo2" && echo "gitdir: /elsewhere" >"$T/code/orgA/repo2/.git"
echo notes >"$T/code/notes.md"   # a file next to the org folders, as <root>/* matches it
CFG="$T/cfg/.claude.json"
printf '%s\n' "{\"numStartups\":3,\"projects\":{\"/keep\":{\"allowedTools\":[\"x\"]},\"$T/code/orgA/repo1\":{\"allowedTools\":[\"y\"],\"hasTrustDialogAccepted\":false}}}" >"$CFG"
chmod 600 "$CFG"
cp "$CFG" "$T/orig.json"

run() { OUT=$(CLAUDE_CONFIG_DIR="$T/cfg" sh "$TR" "$@" 2>&1); RC=$?; }
flag() { jq -r --arg r "$1" '.projects[$r].hasTrustDialogAccepted' "$CFG"; }

run; [ "$RC" = 2 ] && ok "no args: exit 2" || bad "no args" "rc=$RC $OUT"
OUT=$(CLAUDE_CONFIG_DIR="$T/none" sh "$TR" "$T/code/orgA" 2>&1); RC=$?
[ "$RC" = 2 ] && ok "missing config: exit 2" || bad "missing config" "rc=$RC $OUT"
run "$T/code/empty"; [ "$RC" = 2 ] && ok "no repos found: exit 2" || bad "no repos" "rc=$RC $OUT"
run "$T/code/nope"; [ "$RC" = 2 ] && ok "missing path: exit 2" || bad "missing path" "rc=$RC $OUT"
cmp -s "$CFG" "$T/orig.json" && ok "refusals leave the config untouched" || bad "untouched" "$(cat "$CFG")"

run "$T"/code/*
[ "$RC" = 0 ] && ok "trust run over <root>/*: exit 0" || bad "trust run" "rc=$RC $OUT"
case $OUT in *"skipped, not a directory: $T/code/notes.md"*) ok "a file in the glob is skipped with a note" ;; *) bad "file skip" "$OUT" ;; esac
for r in orgA/repo1 orgA/repo2 orgB; do
  [ "$(flag "$T/code/$r")" = true ] && ok "trusted $r" || bad "trusted $r" "$(flag "$T/code/$r")"
done
[ "$(flag "$T/code/orgA/plain")" = null ] && ok "a folder without .git is left alone" || bad "plain" "$(flag "$T/code/orgA/plain")"
[ "$(jq -c '.projects["/keep"].allowedTools' "$CFG")" = '["x"]' ] && ok "other projects kept" || bad "other projects" "$(cat "$CFG")"
[ "$(jq -c --arg r "$T/code/orgA/repo1" '.projects[$r].allowedTools' "$CFG")" = '["y"]' ] && ok "existing project keys kept" || bad "project keys" "$(cat "$CFG")"
[ "$(jq .numStartups "$CFG")" = 3 ] && ok "top-level keys kept" || bad "top-level keys" "$(cat "$CFG")"
case $(ls -l "$CFG") in -rw-------*) ok "config stays 0600" ;; *) bad "mode" "$(ls -l "$CFG")" ;; esac
cmp -s "$CFG.bak" "$T/orig.json" && ok "backup holds the original" || bad "backup" "$(cat "$CFG.bak" 2>&1)"
[ "$(ls -A "$T/cfg" | wc -l | tr -d ' ')" = 2 ] && ok "no temp file left behind" || bad "temp file" "$(ls -A "$T/cfg")"

cp "$CFG" "$T/after.json"
run "$T"/code/*
case $OUT in *"already trusted: 3"*) ok "second run: all already trusted" ;; *) bad "second run" "$OUT" ;; esac
cmp -s "$CFG" "$T/after.json" && ok "second run writes nothing" || bad "idempotent" "$(cat "$CFG")"

echo '[1,2]' >"$CFG"
run "$T/code/orgA"; [ "$RC" = 2 ] && [ "$(cat "$CFG")" = '[1,2]' ] && ok "non-object config: exit 2, untouched" || bad "bad json" "rc=$RC $OUT"

echo "trust-repos: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
