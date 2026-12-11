#!/bin/sh
# bin/org-relay picks the binary for this machine. A release puts the real
# binaries next to it; here every platform name is a stub that prints its own
# name, so the launcher's choice shows in its output.
#   sh org-relay.test.sh <expected>   e.g. linux-x64, darwin-arm64, windows-x64.exe
# The caller names the expected binary: working it out here from uname would
# repeat the launcher's own table and prove nothing.
set -u
want=${1:?usage: org-relay.test.sh <expected binary suffix>}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cp "$ROOT/bin/org-relay" "$TMP/org-relay"
for n in darwin-arm64 darwin-x64 linux-x64 linux-arm64 windows-x64.exe; do
  printf '#!/bin/sh\necho "%s $*"\nexit 7\n' "$n" > "$TMP/org-relay-$n"
  chmod +x "$TMP/org-relay-$n"
done

pass=0; fail=0
check() { # $1=label $2=got $3=want
  if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got [$2] want [$3]"; fi
}

out=$(sh "$TMP/org-relay" --version "two words"); rc=$?
check "runs the binary for this machine, arguments unchanged" "$out" "$want --version two words"
check "the binary's exit code comes back" "$rc" 7

echo "org-relay launcher: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
