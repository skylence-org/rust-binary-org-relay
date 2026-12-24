# pane-lib.sh: what dispatch-worker and fleet-ctl both need to know about a
# pane: herdr's own view of it, and Claude Code's folder-trust dialog. Sourced,
# never run; the caller sets $HERDR and may run under set -eu.

# herdr's own view of a pane (#21), from `herdr agent list`: prints
# "<agent_status>|<name>" when an agent is listed there (name empty when herdr
# left it unnamed), "none" when the list was read and holds no agent for the
# pane, "unknown" when it could not be read. Only "none" lets a pane be closed.
pane_agent() {
  pa_json=$($HERDR agent list 2>/dev/null) || { echo unknown; return 0; }
  pa_out=$(printf '%s' "$pa_json" | jq -r --arg p "$1" '
    if (.result.agents | type) != "array" then "unknown"
    else ([.result.agents[] | select(.pane_id == $p)] | .[0]
          | if . == null then "none" else "\(.agent_status // "unknown")|\(.name // "")" end)
    end' 2>/dev/null) || pa_out=""
  echo "${pa_out:-unknown}"
}

# The folder-trust dialog. One implementation for both scripts
# (claudecode-jev-marketplace#19: fleet-ctl had its own, which pressed enter on
# a preselected "No, exit"). The rules are in dispatch-worker's header, FOLDER
# TRUST. The caller defines how its pane is reached:
#   read_frame     prints the visible frame, or nothing
#   send_key KEY   sends one key
trust_dialog_up() {
  case "$1" in *"trust this folder"*|*"one you trust"*) return 0 ;; esac
  return 1
}
# Which trust option the frame shows as selected: yes | no | none.
trust_sel() {
  if printf '%s\n' "$1" | grep -q '❯.*Yes, I trust this folder'; then echo yes
  elif printf '%s\n' "$1" | grep -q '❯.*No, exit'; then echo no
  else echo none; fi
}
# The key that moves a selected No toward Yes: up when Yes is listed above No.
trust_key() {
  y=$(printf '%s\n' "$1" | grep -n 'Yes, I trust this folder' | head -1 | cut -d: -f1)
  n=$(printf '%s\n' "$1" | grep -n 'No, exit' | head -1 | cut -d: -f1)
  if [ -n "$y" ] && [ -n "$n" ] && [ "$y" -lt "$n" ]; then echo up; else echo down; fi
}
# A SETTLED frame: two identical consecutive reads 0.5 s apart (review M1: a
# TUI stalled over 3 s queues both moves, and a read between them can show a
# transient ❯ Yes whose enter would land on No). Never settled within ~3 s
# prints nothing, which reads as no selection.
settled_frame() {
  sf_a=$(read_frame); sf_k=0
  while [ "$sf_k" -lt 6 ]; do
    sleep 0.5; sf_b=$(read_frame)
    [ "$sf_a" = "$sf_b" ] && { printf '%s\n' "$sf_b"; return 0; }
    sf_a=$sf_b; sf_k=$((sf_k + 1))
  done
}
# Answer the dialog. Sets TRUST=accepted when enter went to a selected Yes, else
# TRUST=unconfirmed (enter not sent); moves is the number of move keys sent, and
# FLIP_YES=1 when Yes settled only after the second, flipped move.
# The key comes from a settled frame (mark 589: the option order and the
# preselected row are not stable; i1171-doctor-sky 2026-11-30 was left on
# `No, exit`): enter only on a selected Yes, a move only from a selected No, at
# most two moves, never a key while nothing shows, and never enter after the
# second (flipped) move (review M1-r2).
answer_trust() {
  moves=0; waits=0; FLIP_YES=0
  while :; do
    frame=$(settled_frame); sel=$(trust_sel "$frame")
    case "$sel" in
      yes)
        # Review M1-r2: after the flipped second key, a settled Yes can still be
        # the first key's repaint with the flipped key queued behind it, so that
        # enter would land on No. Enter is sent only in a pass with at most one
        # key sent.
        [ "$moves" -lt 2 ] || { TRUST="unconfirmed"; FLIP_YES=1; return 0; }
        send_key enter
        TRUST="accepted"
        return 0
        ;;
      no)
        [ "$moves" -lt 2 ] || { TRUST="unconfirmed"; return 0; }
        key=$(trust_key "$frame")
        # The retry flips the key: a lost or unsupported key, or a list that
        # wraps, still reaches Yes, and enter still needs ❯ Yes.
        if [ "$moves" -eq 1 ]; then case "$key" in up) key=down ;; *) key=up ;; esac; fi
        send_key "$key"
        moves=$((moves + 1))
        # Give the repaint up to 3 settled reads to leave No.
        i=0
        while [ "$i" -lt 3 ]; do [ "$(trust_sel "$(settled_frame)")" = no ] || break; i=$((i + 1)); done
        ;;
      *)
        waits=$((waits + 1))
        [ "$waits" -lt 4 ] || { TRUST="unconfirmed"; return 0; }
        ;;
    esac
  done
}
