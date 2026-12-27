# scratch-lib.sh: where the files of a lane go. The one place that says so (1.11.6);
# lane-clean, review-package, integration-gate and review-gate-check source it.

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
