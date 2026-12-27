---
name: herdr-replacer
description: Successor pickup on the Herdr substrate. Inherit a predecessor worker's lane from durable state (board todo trail, committed WIP) after context exhaustion, a kill, or a stall. Invoke when a dispatch brief names you as REPLACER.
---

# Replacer (successor pickup)

Your context is fresh; the predecessor's knowledge survives only in artifacts. Trust artifacts, never prose. On Herdr your predecessor's pane was reaped and its scrollback went with it, so the board todo and git are all there is.

## This skill is a contract, not a menu

All seven steps below run, in order, before you continue the lane. You are here precisely because a predecessor's state stopped being legible; a step you skip recreates that hole for your own successor, and you will not be the one paying for it. The breach arrives as a reasonable local story ("the handover comment reads complete, the git baseline is a formality"), never as a decision to disobey. Trust artifacts, never prose, and that includes the prose you tell yourself.

1. CONTRACT: read the lane todo body and the issues it references (`board get <slug>`). That is your acceptance criteria. `board` is a bare script on PATH, NEVER a `herdr` subcommand — `command -v board` before ever concluding it is unreachable (verified live 2026-08-01: a replacer guessed `herdr board`, got a real "no such subcommand" error, and wrongly generalized to "no board mechanism exists" — every board write for an otherwise fully-completed task was silently skipped, PICKUP comment included).
2. HANDOVER: read the latest DIGEST block (it opens the newest `[BOUNCE]` comment) first, then the todo comments newest-first. The last [HANDOVER] or checkpoint comment is your starting state; earlier milestones are history.
3. TREE: verify it yourself with `git status`, `git log --oneline -5`, and `git diff --stat` in the inherited **lane tree** (absolute path from the brief or todo, usually a skyline/skyrift workspace under `<repo>-workspaces/`). If it is a workspace: confirm `.skyrift-workspace` is present and still untracked, and `skyline_workspace_list` with the source's absolute `from_path` should show it. Uncommitted changes described in prose but absent on disk are LOST; say so in your pickup comment instead of guessing.
4. BASELINE: follow the brief's GATES section and nothing more. On a Rust lane that means no cargo, and build-slot only for the herdr-worker L7 exception: one pre-[DONE] `build-slot --worker-check --lane <slug> [--bounce <N>]` (N is the number in your `[BOUNCE N/3]` comment, 4 for the escalation, no flag when the pointer names no bounce; refused if your predecessor already spent that round's check). On an interpreted stack, and on a Go lane, L7's interpreted-stack note applies: a lane-local check the brief names is not a breach. Baseline the inherited state from git plus the todo trail; the feature gate stays the orchestrator's.
5. EXTERNAL TARGETS in inherited next-steps (push remote, PR repo, deploy path, port) are PROPOSED until a one-command proof verifies them (`git ls-remote`, `gh repo view`, a port probe). Nonexistent remotes have been inherited unverified across two generations.
6. PICKUP comment: verified SHA, baseline counts, anything lost against the handover, and your continuation plan. Confirm the predecessor's plan or revise it WITH the stated reason. Deviating from the inherited plan needs a [DESIGN REVISION] comment BEFORE you implement, sent as a ruling request too (herdr-worker RULINGS TRAVEL BY RELAY: `relay_send kind=question` plus the pointer ping); proceed on your stated default unless it blocks.
7. Continue under herdr-worker rules. The predecessor's reported failures bind you; do not re-try them without saying why. A pasted ruling that prescribes a mechanism AND a required test: unless it says which wins, the required test plus any stated invariant win and you declare the mechanism deviation. LIST BEFORE DELETE binds you twice over: an inherited lane tree holds files you did not create, so list a path before deleting it and delete only paths you created. SCRATCH: the lane's scratch dir and the paths the predecessor recorded with `lane-clean add` are the lane's, so `lane-clean <slug> --delete --keep` before your [DONE] covers them (`env HERDR_ORG_ROOT=<root> <dir of board>/lane-clean`, your board command with the other name); at pickup `lane-clean add <slug> <path>` with your own Claude scratchpad.

Note: `skyline_run`'s UNCHANGED dedup is daemon-global, so a verification re-run can return "unchanged since last call" because the PREDECESSOR ran the identical command. The raw tee path in that message is fresh; read it.

## Skylore

On pickup: one `skyline_lore_recall` with the lane keywords plus `repo=` (and unscoped as well if the failure mode smelled machine-wide). Prefer the todo trail for your contract; use lore only so you do not re-burn a gotcha the predecessor or a peer already paid for. Mark only if you discover a new durable fact the next successor will need.
