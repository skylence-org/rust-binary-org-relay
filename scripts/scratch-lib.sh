# scratch-lib.sh: where the files of a lane go. The one place that says so (1.11.6);
# lane-clean, review-package, integration-gate and review-gate-check source it. Below that
# are the checks that lane-clean and lane-sweep (1.11.7) have in common.

# The scratch dir of lane $1. Only with HERDR_ORG_ROOT set.
lane_scratch() { printf '%s/scratch/%s\n' "${HERDR_ORG_ROOT%/}" "$1"; }

# File $2 of lane $1: review.diff, review<N>.diff or gate_<n>.log. Without
# HERDR_ORG_ROOT there is no board, and the file has its old name in /tmp.
lane_file() {
  if [ -n "${HERDR_ORG_ROOT:-}" ]; then printf '%s/%s\n' "$(lane_scratch "$1")" "$2"; return; fi
  case "$2" in
    gate_*) printf '/tmp/gate_%s_%s\n' "$1" "${2#gate_}" ;;
    *) printf '/tmp/%s_%s\n' "$1" "$2" ;;
  esac
}

# --- what lane-clean and lane-sweep share: the checks before a delete, and the delete ---
# They need ME (the caller's user id) and TMPROOT. A check puts in WHY what is against a
# path; empty means nothing is.
exists() { [ -e "$1" ] || [ -L "$1" ]; }
listed() { ls -a -- "$1" 2>/dev/null | grep -qxF -- "$2"; }   # DIR has an entry spelled NAME

# Whatever the class of PATH ($1). Below $2 every part has to be the caller's own.
unsafe() {
  WHY=""
  case "$1" in /*) ;; *) WHY="not an absolute path"; return ;; esac
  case "$1/" in *//*|*/./*|*/../*) WHY="it has a '..', '.' or empty part"; return ;; esac
  case "$1" in *[[:cntrl:]]*|*[[:space:]]) WHY="it has a control character, or ends in white space"; return ;; esac
  u_at=""; u_rest=${1#/}
  while [ -n "$u_rest" ]; do
    u_part=${u_rest%%/*}
    case "$u_rest" in */*) u_rest=${u_rest#*/} ;; *) u_rest="" ;; esac
    [ ! -L "$u_at/$u_part" ] || { WHY="$u_at/$u_part is a link"; return; }
    [ -e "$u_at/$u_part" ] || return
    listed "$u_at/" "$u_part" || { WHY="$u_at/$u_part is spelled otherwise on disk, or its folder cannot be read"; return; }
    u_at="$u_at/$u_part"
    case "$u_at" in
      "$2"/*) [ "$(ls -ldn -- "$u_at" 2>/dev/null | awk 'NR == 1 { print $3 }')" = "$ME" ] || { WHY="$u_at belongs to another user"; return; } ;;
    esac
  done
  case "$(PATH="$PATH:/sbin:/usr/sbin" mount 2>/dev/null)" in *" on $1 "*|*" on $1/"*) WHY="a volume is mounted there" ;; esac
}

# $1 is the name right under TMPROOT of files that all lanes share.
shared_name() {
  case "$1" in claude-herdr-org-*|cc-socks*|skylence-build*) WHY="all lanes share it" ;; esac
}

# The first of the files $4.. that names $1 or a part of it. The todo $3 does not count,
# nor does a complete one or a [CLEANED: line. With $2 = parent only a mention of $1
# itself counts, not one of something inside it. Each line
# is read twice: as it is, and with //, /./ and backslashes taken as a shell takes them.
# A longer name is another path, but only when a letter or digit follows: _/a/b_ and
# "/a/b- the probe" do name /a/b.
named_in() {   # NEEDLE HOW SELF FILE...
  n_n=$1; n_how=$2; n_self=$3; shift 3
  N=$n_n HOW=$n_how SELF=$n_self awk '
    function names(l) {
      while ((i = index(l, n)) > 0) {
        l = substr(l, i + length(n))
        if (l ~ /^[._-]*[a-z0-9]/) continue
        if (ENVIRON["HOW"] == "parent" && l ~ /^\/[a-z0-9._-]/) continue
        return 1
      }
      return 0
    }
    BEGIN { n = tolower(ENVIRON["N"]) }
    FILENAME == ENVIRON["SELF"] { next }
    FNR == 1 { front = ($0 == "---"); st = "" }
    front && FNR > 1 && $0 == "---" { front = 0; done[FILENAME] = (st == "complete") }
    front && st == "" && /^status:/ { st = $0; sub(/^status:[ \t]*/, "", st) }
    /^\[CLEANED: / || (FILENAME in hit) { next }
    {
      l = tolower($0); m = l
      gsub(/\\/, "", m)
      while (gsub(/\/\.\//, "/", m) + gsub(/\/\/+/, "/", m)) ;
      if (names(l) || names(m)) { hit[FILENAME] = 1; order[++k] = FILENAME }
    }
    END { for (i = 1; i <= k; i++) if (!done[order[i]]) { print (order[i] == "" ? "-" : order[i]); exit } }' "$@" || echo "(the todos of the board cannot be read)"
}

kb() { du -sk -- "$1" 2>/dev/null | awk 'END { print $1 + 0 }'; }
human() { awk -v k="$1" 'BEGIN { if (k >= 1048576) printf "%.1f GB", k / 1048576; else if (k >= 1024) printf "%.1f MB", k / 1024; else printf "%d KB", k }'; }

# Delete $1 in the steps $2, with the check $3 right before each; nothing slow comes
# between a check and its delete. The folder is entered first and has to be the one that
# was checked: a parent that became a link meanwhile leads nowhere. rm -r does not follow
# links, nor does find. `try` is a quiet rm, `open` gives the caller's own dirs in it write
# permission, `rm` says what is in its way.
guarded_rm() {
  for g_step in $2; do
    "$3" "$1"
    [ -z "$WHY" ] || return 1
    (
      cd -P -- "${1%/*}" 2>/dev/null && [ "$(pwd -P)" = "${1%/*}" ] || exit 1
      case "$g_step" in
        try) rm -rf -- "./${1##*/}" 2>/dev/null ;;
        open) find "./${1##*/}" -type d -user "$ME" ! -perm -200 -exec chmod u+w {} + 2>/dev/null; exit 1 ;;
        rm) rm -rf -- "./${1##*/}" ;;
      esac
    ) && return 0
    exists "$1" || return 0
  done
  return 1
}
