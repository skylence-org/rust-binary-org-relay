#!/bin/sh
# conduct-windows.test.sh: the Windows launcher pair in scripts/windows/. A fake
# plugin cache holds two versions whose `conduct` records what reached it, so
# neither the real conduct nor claude runs. The sh half is plain POSIX and runs
# on every box; the cmd half runs where cmd.exe exists (Git Bash on Windows).
#
# Run: sh plugin/tests/conduct/conduct-windows.test.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/../../scripts/windows"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
CFG="$TMP/cfg"
OUT="$TMP/out"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; echo "     $2"; }

# fake <config dir> <version> <mtime>: one installed plugin version.
fake() {
  d="$1/plugins/cache/some-marketplace/herdr-agent-org/$2/scripts"
  mkdir -p "$d"
  cat >"$d/conduct" <<EOF
#!/bin/sh
{ echo "version=$2"; for a in "\$@"; do echo "arg=\$a"; done; } >"\$CONDUCT_TEST_OUT"
exit "\${CONDUCT_TEST_EXIT:-0}"
EOF
  chmod +x "$d/conduct"
  touch -t "$3" "$d"
}
got() { tr -d '\r' <"$OUT" 2>/dev/null | tr '\n' '|'; }

# The launcher is used as a copy in a folder on PATH, so a copy is tested.
mkdir -p "$TMP/bin"
cp "$SRC/conduct" "$SRC/conduct.cmd" "$TMP/bin/"

# EXIT is what the fake conduct exits with. It is a global and not a
# `VAR=x run` prefix: a prefix before a function outlives the call in some shs.
EXIT=0
run() {
  rm -f "$OUT"
  CLAUDE_CONFIG_DIR="$CFG" CONDUCT_TEST_OUT="$OUT" CONDUCT_TEST_EXIT="$EXIT" sh "$TMP/bin/conduct" "$@"
}

fake "$CFG" 1.9.3 202601010000
fake "$CFG" 1.10.0 202602010000

run demo --model "two words"; rc=$?
[ "$(got)" = "version=1.10.0|arg=demo|arg=--model|arg=two words|" ] && [ "$rc" -eq 0 ] \
  && ok "sh: newest scripts dir runs, args arrive unchanged" || bad "sh newest" "rc=$rc out=$(got)"

run demo --orient
[ "$(got)" = "version=1.10.0|arg=demo|arg=--orient|" ] && ok "sh: --orient passes through to conduct" || bad "sh orient" "out=$(got)"

# mtime decides, as in the zsh block of herdr-setup S3: a sort by name would
# rank 1.9.3 above 1.10.0, and a reinstalled older version has to win.
touch -t 202603010000 "$CFG/plugins/cache/some-marketplace/herdr-agent-org/1.9.3/scripts"
run demo
[ "$(got)" = "version=1.9.3|arg=demo|" ] && ok "sh: mtime decides, not the version string" || bad "sh mtime" "out=$(got)"

EXIT=7; run demo; rc=$?; EXIT=0
[ "$rc" -eq 7 ] && ok "sh: conduct's exit code comes back" || bad "sh exit code" "rc=$rc"

rm -f "$OUT"
msg=$(CLAUDE_CONFIG_DIR="$TMP/nowhere" CONDUCT_TEST_OUT="$OUT" sh "$TMP/bin/conduct" demo 2>&1); rc=$?
[ "$rc" -eq 127 ] && [ ! -e "$OUT" ] && printf '%s' "$msg" | grep -q 'not installed' \
  && ok "sh: no plugin in the cache: exit 127 with a message" || bad "sh no plugin" "rc=$rc msg=$msg"

fake "$TMP/home/.claude" 3.0.0 202601010000
rm -f "$OUT"
( unset CLAUDE_CONFIG_DIR; HOME="$TMP/home" CONDUCT_TEST_OUT="$OUT" sh "$TMP/bin/conduct" demo )
[ "$(got)" = "version=3.0.0|arg=demo|" ] && ok "sh: without CLAUDE_CONFIG_DIR the cache is under ~/.claude" || bad "sh home" "out=$(got)"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    # Run from the copy's folder, so the command line names no path that would
    # need quotes. The exported paths reach cmd.exe in Windows form.
    BASHW=$(cygpath -w "$(command -v bash)")
    BASHPATH=$BASHW
    runcmd() {
      rm -f "$OUT"
      ( cd "$TMP/bin" && CLAUDE_CONFIG_DIR="$CFG" CONDUCT_TEST_OUT="$OUT" CONDUCT_TEST_EXIT="$EXIT" \
          CLAUDE_CODE_GIT_BASH_PATH="$BASHPATH" cmd.exe //c conduct.cmd "$@" )
    }

    runcmd demo --model "two words"; rc=$?
    [ "$(got)" = "version=1.9.3|arg=demo|arg=--model|arg=two words|" ] && [ "$rc" -eq 0 ] \
      && ok "cmd: conduct.cmd reaches conduct through the named bash.exe, args unchanged" || bad "cmd args" "rc=$rc out=$(got) bash=$BASHW"

    runcmd demo --orient
    [ "$(got)" = "version=1.9.3|arg=demo|arg=--orient|" ] && ok "cmd: --orient passes through to conduct" || bad "cmd orient" "out=$(got)"

    EXIT=7; runcmd demo; rc=$?; EXIT=0
    [ "$rc" -eq 7 ] && ok "cmd: conduct's exit code comes back" || bad "cmd exit code" "rc=$rc"

    BASHPATH='C:\nowhere\bash.exe'
    msg=$(runcmd demo 2>&1); rc=$?
    [ "$rc" -eq 127 ] && [ ! -e "$OUT" ] && printf '%s' "$msg" | grep -q 'no Git Bash' \
      && ok "cmd: no bash.exe at the named path: exit 127 with a message" || bad "cmd no bash" "rc=$rc msg=$msg"

    if [ -f "$(cygpath -u "${PROGRAMFILES:-C:\\Program Files}")/Git/bin/bash.exe" ]; then
      BASHPATH=
      runcmd demo; rc=$?
      [ "$(got)" = "version=1.9.3|arg=demo|" ] && [ "$rc" -eq 0 ] \
        && ok "cmd: with no bash.exe named, the one under %ProgramFiles%\\Git\\bin runs" || bad "cmd default bash" "rc=$rc out=$(got)"
    else
      echo "skip cmd default bash: no Git under %ProgramFiles%"
    fi
    ;;
  *) echo "skip cmd half: no cmd.exe on $(uname -s)" ;;
esac

echo "conduct-windows: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
