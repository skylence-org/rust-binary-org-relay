#!/bin/sh
# check-plugin: wiring invariants of the herdr-agent-org Claude plugin in
# plugin/ (moved here from skylence-org/claudecode-jev-marketplace, where the
# same checks ran as part of tools/check-parity.sh). The one cross-repo rule:
# plugin/scripts/jev must stay byte-identical to the marketplace's
# plugins/core/scripts/jev (both plugins call Jev, neither can import the
# other); pass CORE_JEV=<path> to compare, CI fetches it from the marketplace.
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0
err() { echo "plugin: $*"; fail=1; }
ORG=plugin
SK=$ORG/skills

need() { f=$1; shift; for p in "$@"; do grep -qF -- "$p" "$f" || err "$f missing invariant: $p"; done; }

if [ -n "${CORE_JEV:-}" ]; then
  cmp -s "$CORE_JEV" "$ORG/scripts/jev" || err "jev helper twins diverged: $CORE_JEV vs $ORG/scripts/jev (must be byte-identical)"
else
  echo "plugin: jev twin check skipped (CORE_JEV unset)"
fi

need "$ORG/scripts/jev-questions.json" '"tier-gauge"' '"review-gate"' "downgrade_bar" "gate_lines"
need "$ORG/scripts/dispatch-worker" "tier-gauge" "--no-gauge" "TIER-GAUGE" "ADVISOR_UP" '. "$HERE/pane-lib.sh"'
need "$ORG/scripts/fleet-ctl" '. "$HERE/pane-lib.sh"'
need "$ORG/scripts/pane-lib.sh" "pane_agent()" "place_pane()" "trust_dialog_up()" "answer_trust()"
need "$ORG/scripts/tier-gauge" "exit 3" "ungauged" "downgrade_bar"
need "$ORG/scripts/review-gate-check" "MANDATORY-REVIEW" "WAIVABLE-UNGAUGED" "gate_lines"
need "$SK/herdr-orchestrator/SKILL.md" "TIER-GAUGE" "review-gate-check" "TIER BY BRIEF" "ACCEPT SEQUENCE" "CONTRACT, NOT A MENU" "BULK LANES"
need "$SK/herdr-worker/SKILL.md" "BULK LANE"
need "$ORG/scripts/conduct" "herdr-agent-org:herdr-orchestrator"
# One source for the place of a lane's files (1.11.6), and the doctrine that uses it.
for f in lane-clean lane-sweep review-package integration-gate review-gate-check; do need "$ORG/scripts/$f" '. "$HERE/scratch-lib.sh"'; done
need "$ORG/scripts/dispatch-worker" '"$HERE/lane-clean" "$TODO" --delete --keep'
for f in "$SK/herdr-worker/SKILL.md" "$SK/herdr-replacer/SKILL.md" "$SK/herdr-orchestrator/SKILL.md" "$ORG/templates/reviewer-brief.md" "$ORG/templates/reviewer-delta-brief.md"; do need "$f" "lane-clean"; done
# The bare name has no HERDR_ORG_ROOT in a skyline shell: the texts name the form that works.
for f in "$SK/herdr-worker/SKILL.md" "$SK/herdr-replacer/SKILL.md" "$SK/herdr-orchestrator/SKILL.md"; do need "$f" 'env HERDR_ORG_ROOT=<root> <dir of board>/lane-clean'; done
for f in "$ORG/templates/reviewer-brief.md" "$ORG/templates/reviewer-delta-brief.md"; do need "$f" 'your board command with `lane-clean` in the place of `board`' 'never `--build-dirs`'; done
for f in "$SK/herdr-worker/SKILL.md" "$SK/herdr-replacer/SKILL.md" "$ORG/templates/reviewer-brief.md" "$ORG/templates/reviewer-delta-brief.md"; do need "$f" '`lane-clean add'; done
for f in "$SK/herdr-worker/SKILL.md" "$SK/herdr-orchestrator/SKILL.md" "$ORG/templates/reviewer-brief.md" "$ORG/templates/reviewer-delta-brief.md"; do need "$f" '`keep/`'; done
for f in "$ORG/templates/reviewer-brief.md" "$ORG/templates/reviewer-delta-brief.md"; do need "$f" "your own files by name, never by path"; done
need "$SK/herdr-orchestrator/SKILL.md" "--build-dirs --cwd <lane tree>"
grep -rnE '`(scratch|created|keep): ?(<|`)' "$SK" "$ORG/templates" >/dev/null && err "a skill or template still names a scratch:, created: or keep: line: lane-clean reads none (use lane-clean add, keep/)"
grep -rnF '$(lane-clean' "$SK" "$ORG/templates" >/dev/null && err "a skill or template builds a path from the bare lane-clean: empty in a skyline shell"
need "$ORG/scripts/lane-clean" "two boards do not know each other" "on the todo of a reviewer" "No text on a todo makes it delete or keep anything" "of a lane from before \`add\` do nothing" "no --delete run came in between" "board can lose one of the two comments" "or \`CWD=/x\`"
need "$SK/herdr-worker/SKILL.md" "path=<scratch dir>/keep/testlog"
need "$ORG/skills/herdr-setup/SKILL.md" 'herdr-agent-org/*/scripts(N/om)' "plugin:herdr-agent-org:relay"
for f in "$ORG/scripts/conduct" "$ORG/scripts/fleet-ctl" "$ORG/skills/herdr-setup/SKILL.md"; do
  grep -qF 'herdr-agent-org-claude' "$f" && err "$f still names the pre-fork plugin herdr-agent-org-claude"
done
for f in "$ORG/scripts/jev" "$ORG/scripts/tier-gauge" "$ORG/scripts/review-gate-check" "$ORG/scripts/dispatch-worker" "$ORG/scripts/trust-repos" "$ORG/scripts/lane-clean" "$ORG/scripts/lane-sweep" "$ORG/bin/org-relay"; do
  [ -x "$f" ] || err "$f is not executable"
done
# Every role skill is a plain plugin skill (herdr-agent-org:<name>), one copy:
# a top-level skills/ would be a second, unserved one, and the binary no longer
# serves skills over MCP (1.10.0).
for n in herdr-orchestrator herdr-worker herdr-replacer architect herdr-fleet herdr-control herdr-org-audit herdr-setup; do
  f="$ORG/skills/$n/SKILL.md"
  [ -f "$f" ] || { err "$f missing: role skills live in plugin/skills/"; continue; }
  [ "$(sed -n 's/^name: *//p' "$f" | head -1)" = "$n" ] || err "$f: frontmatter name is not $n"
done
[ -e skills ] && err "top-level skills/ exists: role skills belong in plugin/skills/"

if [ "$fail" = 0 ]; then echo "plugin: OK"; else echo "plugin: FAILED"; exit 1; fi
