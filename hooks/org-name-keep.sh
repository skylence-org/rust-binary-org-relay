#!/bin/sh
# Stop hook: a worker whose name herdr has dropped takes it back (#60). herdr 0.9.5
# gives up a start it has not seen idle within --timeout, and clears the name with it, at
# the next state change or `agent get` after that. Until then it still lists the name and
# refuses a rename. So this asks `agent get` first, which ends a launch that is over its
# deadline, and only then looks whether the name is gone.
#
# The name is the one that $HERDR_ORG_ROOT/sessions.tsv has for exactly this session, in
# state live. Nothing happens when there is none, when the pane has a name or another
# session, or when another agent has the name. Silent, always exit 0; a herdr call that
# does not answer is killed after 0.6 s, and there are three at most. The answer goes to a
# file, not a pipe: a child of a killed wrapper script would keep a pipe open.
exec 2>/dev/null
{ [ -n "$HERDR_PANE_ID" ] && [ -f "$HERDR_ORG_ROOT/sessions.tsv" ] && command -v jq >/dev/null; } || exit 0
sid=$(jq -r '.session_id // empty')
[ -n "$sid" ] || exit 0
name=$(awk -F'\t' -v u="$sid" 'tolower($3) == tolower(u) { n = $7 == "live" ? $2 : "" } END { print n }' "$HERDR_ORG_ROOT/sessions.tsv")
[ -n "$name" ] || exit 0
answer=$(mktemp "${TMPDIR:-/tmp}/org-name-keep.XXXXXX") || answer=$(mktemp /tmp/org-name-keep.XXXXXX) || exit 0
trap 'rm -f "$answer"' EXIT

ask() {
  "${HERDR_BIN_PATH:-herdr}" "$@" </dev/null >"$answer" &
  call=$!
  { sleep 0.6; kill -9 "$call"; } >/dev/null &
  limit=$!
  wait "$call"
  kill "$limit"
}
ask agent get "$HERDR_PANE_ID"
lost=$(jq -r --arg u "$sid" '
  .result.agent | select((.name // "") == "" and (.agent_session.value // "" | ascii_downcase) == ($u | ascii_downcase)) | "yes"' "$answer")
[ "$lost" = yes ] || exit 0
ask agent list
free=$(jq -r --arg n "$name" --arg p "$HERDR_PANE_ID" '
  .result.agents | select(type == "array" and all(.[]; .pane_id == $p or .name != $n)) | "yes"' "$answer")
[ "$free" = yes ] || exit 0
ask agent rename "$HERDR_PANE_ID" "$name"
exit 0
