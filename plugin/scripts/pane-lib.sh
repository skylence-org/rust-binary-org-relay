# pane-lib.sh: what dispatch-worker and fleet-ctl both need to know about a
# pane: herdr's own view of it, where a new one goes, and Claude Code's
# folder-trust dialog. Sourced, never run; the caller sets $HERDR and may run
# under set -eu. integration-gate takes reviewer_name and real_dir.

# A reviewer lane's name, rev-* or revN-* (rev-i<nr>-<slug>, rev2-...): it only
# reads its tree. dispatch-worker gives it the reviewer defaults (L10),
# integration-gate gates beside it.
reviewer_name() { case "$1" in rev-*|rev[0-9]-*) return 0 ;; esac; return 1; }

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

# Where the next worker pane goes (operator order 2026-12-25): place_pane ORCH_PANE
# prints "<pane to split> <right|down> [<ratio>]". The ratio is the share the split
# pane keeps (measured on herdr 0.9.5), none is herdr's half. Workers go beside the
# orchestrator, so it stays readable:
#   no worker    the orchestrator right, it keeps 0.4 of its width but at least 80
#                columns; below it only when it has under 160, it keeps 0.6 of the height
#   workers      never the orchestrator: the widest worker right while both halves
#                have 80 columns, else the tallest worker down
#   no layout    the last worker down; no worker: the orchestrator right
#   no list      (or one without the orchestrator's pane) no label says who is a
#                worker: the largest other pane of the layout, by the same 80 columns
# A worker is a pane in the orchestrator's own tab with the label dispatch-worker
# sets, "<name>: <todo>" or "<name>" (orch* is not one, and no lane gets such a name).
# There is no state file: a reaped pane is gone from the next layout.
place_pane() {
  pl_list=$($HERDR pane list 2>/dev/null) || pl_list=""
  pl_lay=$($HERDR pane layout --pane "$1" 2>/dev/null) || pl_lay=""
  jq -rn --arg o "$1" --arg list "$pl_list" --arg lay "$pl_lay" '
    def parsed: try fromjson catch null;
    [$list | parsed | .result?.panes[]?] as $panes
    | [$lay | parsed | .result?.layout?.panes[]? | select(.rect.width and .rect.height)
       | {key: .pane_id, value: .rect}] | from_entries as $rect
    | ([$panes[] | select(.pane_id == $o)] | .[0]) as $me
    | [$panes[] | select($me and .pane_id != $o)
       | select((.label // "") | test("^[a-z][a-z0-9_-]*(: |$)") and (test("^orch") | not))
       | select(if $rect[$o] then $rect[.pane_id] else .tab_id == $me.tab_id end)
       | {id: .pane_id, w: $rect[.pane_id].width, h: $rect[.pane_id].height}] as $workers
    | [$rect | select($me == null and .[$o]) | to_entries[] | select(.key != $o)
       | {id: .key, w: .value.width, h: .value.height}] as $others
    | if $others != [] then
        $others | max_by(.w * .h) | "\(.id) \(if .w >= 160 then "right" else "down" end)"
      elif $workers == [] then
        ($rect[$o].width // 200) as $w
        | if $w >= 200 then "\($o) right 0.4"
          elif $w >= 160 then "\($o) right \((800000 / $w | ceil) / 10000)"
          else "\($o) down 0.6" end
      elif $rect[$o] then
        ($workers | max_by([.w, .h])) as $widest
        | if $widest.w >= 160 then "\($widest.id) right" else "\($workers | max_by([.h, .w]) | .id) down" end
      else "\($workers[-1].id) down" end' 2>/dev/null || echo "$1 right 0.4"
}

# The folder-trust dialog. One implementation for both scripts
# (claudecode-jev-marketplace#19: fleet-ctl had its own, which pressed enter on
# a preselected "No, exit"). The rules are in dispatch-worker's header, FOLDER
# TRUST. The caller defines how its pane is reached:
#   read_frame     prints the visible frame, or nothing
#   send_key KEY   sends one key
#
# Every wording it knows, one a line: <title row>|<the row that trusts>. Both
# must be the whole row, a title that ends in * only its start. Claude Code
# 2.1.358 asks about the repository in a repo and about the folder elsewhere.
# Left out on purpose, because their Yes gives more than the lane folder: "Trust
# this repository and your home folder?" and "Trust every worktree listed in this
# folder, now or later?".
TRUST_WORDINGS='Quick safety check:*|Yes, I trust this folder
Trust this folder?|Yes, I trust this folder
Trust this repository?|Yes, I trust this repository'
# awk functions over that list, for trust_scan and dispatch-worker's frame_seen.
# trust_title(row): the number of the wording whose title the row is, else 0.
TRUST_AWK='
  function trust_load(   i, p, w) {
    trust_n = split(ENVIRON["TRUST_WORDINGS"], w, "\n")
    for (i = 1; i <= trust_n; i++) { p = index(w[i], "|"); trust_t[i] = substr(w[i], 1, p - 1); trust_y[i] = substr(w[i], p + 1) }
  }
  function trust_title(r,   i, l) {
    gsub(/^[ \t]+|[ \t\r]+$/, "", r)
    for (i = 1; i <= trust_n; i++) {
      l = length(trust_t[i])
      if (r == trust_t[i] || (substr(trust_t[i], l) == "*" && index(r, substr(trust_t[i], 1, l - 1)) == 1)) return i
    }
    return 0
  }'
# What the frame shows, as "<known|unknown|none>TAB<selected row: yes|no|none>TAB
# <key from No toward Yes: up|down>TAB<title of an unknown dialog>". known: a
# title of the list with one of its option rows below it (a low pane draws only
# the selected one); any row that starts with "No, " is one, but only "No, exit"
# is reported as no. unknown: a "No, exit" row and the word trust, but no known
# title; its title is the first row below the last rule, else the first row that
# says trust. Text that only mentions a row is not that row.
# yes needs the last cursor row of the frame to be the whole listed row of the
# last dialog. So a known dialog turns unknown, and that row is quoted, when below
# its title comes a row that starts with "Trust " or another "Yes, " row under the
# cursor, or below its options a question that says trust, a second "No, exit",
# any other row under the cursor, or a line that goes on from its Yes row. A
# selected listed row whose title is out of view is unknown too, and is quoted
# itself.
trust_scan() {
  printf '%s\n' "$1" | TRUST_WORDINGS=$TRUST_WORDINGS awk "$TRUST_AWK"'
    function start(i) { t = i; y = n = opt = 0; sel = "none"; bad = lone = goes_on = "" }
    function unknown(quote) { start(0); bad = quote }
    # The word, not a part of a path or a name (/code/x-trust).
    function says_trust(r) { return r ~ /(^|[^A-Za-z0-9_\/.~-])[Tt]rust/ }
    BEGIN { trust_load(); start(0) }
    {
      r = $0; gsub(/^[ \t]+|[ \t\r]+$/, "", r)
      if (r == "") { goes_on = ""; next }
      if (index(r, "───") == 1) { start(0); first = said = ""; rule = 1; next }
      if (i = trust_title(r)) { start(i); next }
      if (first == "") first = r
      if (said == "" && r ~ /[Tt]rust/) said = r
      on = index(r, "❯") == 1
      if (on) { sub(/^❯[ \t]*/, "", r); sel = "none"; lone = "" }
      sub(/^[0-9]+\.[ \t]*/, "", r)
      if (r == "No, exit") {
        if (t && n) unknown(r)
        n = NR; opt = 1; if (on && t) sel = "no"
      } else if (t && r == trust_y[t]) { y = NR; opt = 1; goes_on = r; if (on) sel = "yes"; next }
      else if (t && index(r, "No, ") == 1) opt = 1
      else if (r ~ /^[Ee]nter to confirm/ || index(r, "Trusting:") == 1) goes_on = ""
      else if (t && (index(r, "Trust ") == 1 || (on && index(r, "Yes, ") == 1))) unknown(r)
      else if (t && opt && (on || (says_trust(r) && r ~ /\?$/))) unknown(r)
      else if (t && goes_on != "") unknown(goes_on)
      else if (on && !t) for (i = 1; i <= trust_n; i++) if (r == trust_y[i]) lone = r
      goes_on = ""
    }
    END {
      if (t && opt) printf "known\t%s\t%s\t\n", sel, (y && n && y < n) ? "up" : "down"
      else {
        quote = bad != "" ? bad : (n && said != "") ? (rule ? first : said) : lone
        printf "%s\tnone\tdown\t%s\n", (quote == "" ? "none" : "unknown"), quote
      }
    }'
}
trust_dialog_up() { case "$(trust_scan "$1")" in known*) return 0 ;; esac; return 1; }
# The title row of a trust dialog that is not in the list, or nothing.
trust_unknown() { trust_scan "$1" | awk -F '\t' '$1 == "unknown" { print $4 }'; }
# Which trust option the frame shows as selected: yes | no | none.
trust_sel() { trust_scan "$1" | cut -f2; }
# The key that moves a selected No toward Yes: up when Yes is listed above No.
trust_key() { trust_scan "$1" | cut -f3; }
# May the dialog of folder DIR be answered when nobody passed a flag? trusted_copy DIR:
# 0 when DIR is a copy of a repo that the user has trusted, a skyrift workspace or a
# linked git worktree; else 1, and NOT_TRUSTED says why. Whoever can write into DIR can
# put a marker or a .git link there, so DIR only names the source to ask. The source has
# to be trusted in Claude Code's own file (read, never written), and to say itself that
# DIR is its copy:
#   skyrift    SOURCE/.skyrift is about SOURCE, has the source_id of the marker, and its
#              workspaces_dir is the folder that DIR is directly in. It has no list of its
#              workspaces: everything put directly into that folder counts as a copy.
#   worktree   the link leads to exactly SOURCE/.git/worktrees/ID, and the gitdir file in
#              there leads back to DIR. A worktree deleted without a prune still has that
#              file: its folder, made again with the same link, counts as the copy.
# No git runs: DIR's config is not trusted yet, and GIT_DIR in the env could answer for
# another repo.
trusted_copy() {
  NOT_TRUSTED="$1 is not a skyrift workspace or a linked git worktree"
  tc_dir=$(real_dir "$1") || return 1
  tc_mark=$tc_dir/.skyrift-workspace
  if [ -f "$tc_mark" ]; then
    tc_src=$(toml_str source_root "$tc_mark")
  elif [ -f "$tc_dir/.git" ]; then
    tc_link=$(sed -n '1s/^gitdir: //p' "$tc_dir/.git" 2>/dev/null) || tc_link=""
    # Only the form git writes, one line and no CR: git takes the whole file as the path,
    # drops the line ends and stops at a NUL, so any other form can lead it elsewhere.
    case "$tc_link" in *"$(printf '\r')"*) return 1 ;; esac
    printf 'gitdir: %s\n' "$tc_link" | cmp -s - "$tc_dir/.git" || return 1
    case "$tc_link" in /*) ;; *) tc_link=$tc_dir/$tc_link ;; esac
    tc_adm=$(real_dir "$tc_link") || return 1
    tc_src=${tc_adm%/.git/worktrees/*}
    [ "$tc_adm" = "$tc_src/.git/worktrees/${tc_adm##*/}" ] || return 1
  else
    return 1
  fi
  NOT_TRUSTED="its source '$tc_src' is no folder"
  tc_src=$(real_dir "$tc_src") || return 1
  tc_cfg=${CLAUDE_CONFIG_DIR:-${HOME:-}}/.claude.json
  NOT_TRUSTED="its source $tc_src is not trusted in $tc_cfg, or that file cannot be read"
  jq -e --arg r "$tc_src" '.projects[$r].hasTrustDialogAccepted == true' "$tc_cfg" >/dev/null 2>&1 || return 1
  NOT_TRUSTED="$tc_src does not have $tc_dir as its copy"
  if [ -f "$tc_mark" ]; then
    tc_id=$(toml_str source_id "$tc_mark")
    [ -n "$tc_id" ] && [ "$(toml_str id "$tc_src/.skyrift")" = "$tc_id" ] \
      && [ "$(real_dir "$(toml_str source_root "$tc_src/.skyrift")")" = "$tc_src" ] \
      && [ "$(real_dir "$(toml_str workspaces_dir "$tc_src/.skyrift")")" = "$(dirname "$tc_dir")" ]
  else
    # One line, all of it: a worktree at "wt<newline>x" must not read as wt.
    tc_back=$(head -1 "$tc_adm/gitdir" 2>/dev/null) || return 1
    printf '%s\n' "$tc_back" | cmp -s - "$tc_adm/gitdir" || return 1
    case "$tc_back" in /*) ;; *) tc_back=$tc_adm/$tc_back ;; esac
    [ "$(real_dir "${tc_back%/.git}")" = "$tc_dir" ]
  fi
}
# The physical path of the absolute path $1, a folder; fails on anything else, and on a
# path with a newline: $( ) drops one at the end, so "src<newline>" would come back as src.
real_dir() { case "$1" in /*) CDPATH='' cd -P -- "$1" 2>/dev/null && [ "$(pwd -P | wc -l)" -eq 1 ] && pwd -P ;; *) return 1 ;; esac; }
# The string value of key $1 in the flat TOML file $2, or nothing.
toml_str() { sed -n "s/^$1 = \"\(.*\)\"\$/\1/p" "$2" 2>/dev/null | head -1; }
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
