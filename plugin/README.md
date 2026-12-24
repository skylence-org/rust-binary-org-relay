# herdr-agent-org

Claude Code port of the Skylence agent-org, running on **[Herdr](https://herdr.dev)**, forked from [multi-llm-marketplace](https://github.com/skylence-org/multi-llm-marketplace)'s `herdr-agent-org-claude` 2.4.1, with [TypeSafe Jev](https://docs.typesafe.ai) measuring two laws the orchestrator used to judge from memory. Install this **instead of** `herdr-agent-org-claude`, never beside it: both carry the same role skills and hooks.

## What Jev adds (and where it deliberately is not)

One Jev request per lane per **event**, never per tool call, and nothing changes when there is no key:

- **`scripts/tier-gauge`**, called by `dispatch-worker` before any pane exists (L17 TIER BY BRIEF, measured). One request over the brief: the work tier as a Choice over *descriptions of the work* (mechanical / ordinary / hard — never model names), a `risky` Noul over the L10 surfaces, and three brief-template lint Nouls (lane-tree path, milestone comments, inlined board calls). A cheap tier (`--model haiku`) on a brief the gauge reads as not mechanical is **refused** (exit 2 from `dispatch-worker`, the same hard stop as a missing `--upgrade-reason`); a hard brief below the top tier only warns; it never auto-upgrades. The verdict is filed on the todo as `[TIER-GAUGE: jev-1.13.0 tier=… conf=… risky=… verdict=…]`. `--no-gauge` skips it; file the L13 reason.
- **`scripts/review-gate-check <slug> --cwd <lane-tree> --base <base> --head <tip>`** at ACCEPT SEQUENCE step 1 (L10 REVIEW GATE, measured). Changed lines are counted in code (≥ 150 is MANDATORY before Jev is asked at all); below that, one request answers four surface Nouls over the changed paths, commit subjects and `--stat` summary. The diff itself leaves the box only with `--send-diff` or `JEV_SEND_DIFF=1` (set per repo in `.claude/settings.json` `env` for repos that may share source with the vendor); `JEV_DISABLE=1` the same way turns Jev off for a repo entirely. Both refs must resolve, or the script exits 2: a diff that cannot be computed is never a pass. Prints exactly one line to paste on the todo: `MANDATORY-REVIEW: …` (exit 3), `WAIVABLE: …` (exit 0; the `[REVIEW-WAIVED]` filing is still yours), or `WAIVABLE-UNGAUGED` (no Jev; judge the surfaces yourself).
- **`scripts/jev`** and **`scripts/jev-questions.json`**: the shared door to the API and the one file holding every question and threshold. Byte-identical to `core`'s copy (`tools/check-parity.sh` enforces it). Fail-open, cached by request checksum, one audit line per call in `~/.claude/jev-audit.jsonl`, `JEV_STUB_ANSWERS` for tests. Tune thresholds in `~/.claude/jev-questions.json`.

Not on Jev, on purpose: the org-relay nudge watchdog (timing), the reviewer lane (needs generation), the architect dry-read gate (the gauge must be the priced worker tier), and `tests/conduct` (a live model under pressure is the subject under test).

Setup: put the key in `~/.config/typesafe/api_key` (one line, `chmod 600`). `jev` reads that file when `TYPESAFE_API_KEY` is not in the environment, and a file is what makes the org work: split panes inherit the herdr *server's* env, not yours, and a skyline-routed shell call runs inside a detached daemon — neither sees a shell export, both read a file owned by the same user. The env-variable route still works (pane shell before `claude` starts, or the tool call's `env` parameter per the SKYLINE-ROUTED SHELL GOTCHA), it just has to be repeated per process. `sh scripts/jev doctor` prints which source it found.

---

The rest of this README is the upstream `herdr-agent-org-claude` document, unchanged except the install commands.

Herdr is the agent multiplexer: real terminal panes, semantic agent state (`working` / `blocked` / `done` / `idle`), and CLI plus socket control so agents can orchestrate each other. This plugin maps the Skylence conductor-and-workers doctrine onto those primitives plus a **filesystem board**, so the board needs no MCP server.

## Prerequisites

1. **Herdr** installed and running (`brew install herdr`, or `curl -fsSL https://herdr.dev/install.sh | sh`). Target **>= 0.7** for `agent start` / `wait` / `prompt`.
2. Orchestrator and workers must run **inside Herdr panes** (`HERDR_ENV=1`).
3. `jq` on PATH (the hooks and `dispatch-worker` parse Herdr's JSON).
4. Optional: `herdr integration install claude`. See the caveat below before assuming it does more than it does.
5. Recommended: the **org-waker** herdr plugin (`herdr plugin install skylence-org/claudecode-jev-marketplace/herdr-plugins/org-waker`). It is the event-driven wake mechanism L6 builds on; without it the org runs on fallback waits alone.

## What it provides

- **Skills** (roles). Plain plugin skills in `skills/`, invoked as `herdr-agent-org:<name>` (org-relay 1.10.0 and later; source of truth is this repo, [skylence-org/rust-binary-org-relay](https://github.com/skylence-org/rust-binary-org-relay) `plugin/skills/`). From 0.2.0 to 1.9.6 every role skill except `herdr-setup` was served by the org-relay daemon over MCP as `plugin_herdr-agent-org_relay:<name>`; that serving is gone, so the skills no longer depend on the daemon running. `herdr-setup` installs that daemon:
  - `orchestrator` conducts: dispatches via Herdr panes plus the board, verifies, merges, owns the single gate build
  - `herdr-worker` is worker conduct for dispatched agents
  - `replacer` is successor pickup after a stall, kill, or compaction
  - `org-audit` is an on-demand cold review, never scheduled
  - `herdr` is the low-level control surface (pane, agent, workspace CLI)
  - `herdr-setup` is the one-shot playbook to bootstrap a fresh box from "herdr installed" to "org-ready" (claude only)
  - `architect` is the operator-side planning contract: transcription-grade, blueprint-bound, SHA-pinned GitHub issues (haiku dry-read gated) that the orchestrator turns into lane briefs — never a dispatched org agent
- **Scripts**:
  - `board` is the filesystem board (todos, comments, pads, blockers); `set-status` best-effort publishes the lane's status into the herdr sidebar pane (`pane report-metadata`), `ready` lists unblocked pending todos, `create --tags`/`list --tags` tag and filter todos, `query <text>` case-insensitively searches todo files, `list`/`ready`/`get` support `--json`, and every mutating command snapshots a best-effort silent git commit when git is available
  - `dispatch-worker` splits a pane (auto layout: first worker below the orchestrator, later workers rightward in rows of at most 2, a fresh row per 2; explicit `--direction` overrides), starts a named agent, sends the pointer prompt, and reports the post-send state; optional `--beat-note TEXT` is forwarded to waker registration so settle/block/death rings carry the orchestrator's beat script
    - 0.1.6: a hard brief below the top tier stops the dispatch until `--upgrade-reason` or `--keep-tier "<why>"` (`[TIER-KEPT: ...]`); `--relaunch <name> --model <m>` reaps and relaunches a just-started lane at another model (`[RELAUNCH: ...]`); `--accept-trust` answers Claude Code's startup folder-trust dialog with content-free keys (`state=trust-prompt` without it); the default pointer carries the exact board command (`env HERDR_ORG_ROOT=<root> <abs>/board`); the lane is appended to the session's stop-gate marker even when dispatch-worker runs from a script
    - 0.1.7: `tier-gauge` gauges what the next worker receives: a todo with a `[BOUNCE n]` comment is gauged on its latest DIGEST + ruling (`source=bounce`, no template lint), anything else on its body (`source=body`); a review lane always on its brief; `--show-brief` prints the gauged text without a Jev call. The stop gate counts only unfinished named lanes in this workspace for a keyless line, ends a keyed line whose agent is gone, and marks `herdr agent start` / `dispatch-worker` stages inside `for … do`, `if … then`, `else` and `{ … }`
    - 0.1.8: `--replacer [--bounce N]` builds the replacer/bounce pointer itself (the `herdr-replacer` skill, the exact board command, the lane tree's tip SHA, and the round). The round comes from `tier-gauge --todo <slug> --round-only`, the same parser the gauge uses: the LAST comment whose first line starts with `**[BOUNCE r/n]` or `[BOUNCE 4 / ESCALATION]`, so a bounce quoted in the body or named in prose is no bounce; round 4 points at the ESCALATION comment; none found omits the bounce clause. `--bounce` takes 1, 2 or 3. It needs `--todo` and a git `--cwd`, refuses `--prompt`, works with every other flag, and the JSON summary adds `replacer`, `tip`, `bounce`
    - 1.9.0 (measured model/effort map): the default effort follows the model (haiku `medium`; sonnet, opus and fable `high`), and only an effort above the chosen model's default needs `--upgrade-reason`; `tier-gauge` ends its verdict line with `suggest=<model>/<effort>` and, with model and effort left to the doctrine, a mechanical brief runs on haiku at `medium` (`[TIER-AUTO: ...]`); `--reviewer` (implied by a `rev-` name) defaults to opus at `high`, below it needs `--keep-tier`; an unknown `--effort` is refused
    - 0.1.11: the box's defaults no longer leak into a lane: `--effort medium` when no effort is given, and with no `--advisor` the pane env carries `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1` (Claude Code has no advisor-off flag; probed on 2.1.332); the `--effort=X`, `--model=X` and `--advisor=X` forms count like `--effort X`. The pointer names the close-out `relay_send to="<orchestrator relay name>"`, the `agent=` of the orchestrator's `relay_await` (`--relay-to`, else `$HERDR_ORG_RELAY_TO`, exported at Board bootstrap; the caller pane's herdr name is only a note when it differs, and `--wake-target` is no fallback). It names the board command once, and when the DEFAULT pointer's launch line is over `DISPATCH_LAUNCH_MAX` (900) bytes it is filed as a `**[POINTER]**` comment with a short pointer to it, because a typed line of 1024 bytes or more never submits; a custom `--prompt` over budget is refused (exit 2), never filed. A `timed out` start closes its pane, files `[INCIDENT]` and is retried once in a fresh split; every failed start closes its split pane, and when that close fails there is no retry: exit 1 naming the stray pane, with the `[INCIDENT]` saying `NOT closed`. `--accept-trust` picks each key from a settled frame (two identical reads 0.5 s apart): `enter` only on a selected Yes, `up`/`down` toward Yes from a selected No, one retry with the opposite key, and never `enter` after that flipped key (a key still queued behind it could land enter on No): trust=unconfirmed with a hint to check the pane and send enter by hand. A `--relaunch` whose start fails closes the new split first and files `[RELAUNCH-FAILED]` with the close outcome; a split it could not close is named, to close by hand before the re-dispatch. The JSON adds `relay_to`, `advisor_off`, `pointer_filed`, `launch_bytes` and `start_attempts`.
    - 1.9.3 (#12): `dispatch-worker` refuses an empty `HERDR_PANE_ID` (exit 1, before any split or `agent start`; the message says to run from the orchestrator's pane or pass `HERDR_PANE_ID=<pane id>` in the command's env, as a non-pane shell such as an MCP tool shell must), defaults `HERDR_WORKSPACE_ID` to the pane id's prefix (`w8V:p1` -> `w8V`) so the pane list stays in the caller's workspace, and never splits with `pane split --current`: `--direction` and the first-worker fallback split `--pane "$HERDR_PANE_ID"`.
  - `build-slot` is the machine-wide compile serializer
    - 0.1.11, L7 amendment PROPOSAL (its own commits, subjects starting `herdr-agent-org L7 amendment PROPOSAL`; drop it with `git log --format=%h --grep='^herdr-agent-org L7 amendment PROPOSAL' | xargs git revert --no-edit`, which reverts every part, newest first): `--worker-check --lane <slug> [--round <n>] cargo check|clippy ...` is the ONE compile-only check a worker may run before [DONE]. It waits on the same machine-wide lock as the gate. It refuses tests, builds and nextest, and refuses a second check for the same lane and round (exit 3; marker `/tmp/skylence-build-worker-<lane>-r<round>`). Tests: `tests/gate/build-slot.test.sh`.
  - `tier-gauge` measures a brief's worker tier, risk, and template completeness (L17; one Jev request, called by `dispatch-worker`)
  - `build-slot` lock reclaim (0.1.11, #23; not part of the L7 proposal, so it stays when that is reverted): the slot is held only once the caller created the lock's pid file with O_EXCL (`set -C`), because ubuntu-26.04's `mkdir` (uutils coreutils 0.10.0) let two waiters that woke together both create the same lock dir (CI, 2026-11-30); and a waiter reclaims only the lock instance it judged dead or stale: renamed aside atomically, re-checked, a live one put back, and when that is impossible it exits 4 without running. Two waiters on one release can no longer both run (`tests/gate/build-slot-lock.test.sh`).
  - `build-slot` (0.1.12, #24): the EXIT/INT/TERM trap removes the lock only when its pid file holds this shell (a displaced holder no longer deletes the next owner's live lock), and a pid-less lock older than `BUILD_SLOT_PIDLESS_GRACE` (default 30 s) is reclaimed as dead instead of wedging every caller until `BUILD_SLOT_STALE`; orchestrator SKILL.md RELAY TARGET names the relay name as the L18 agent rename.
  - `build-slot` (0.1.13, #26): after the pid write the holder checks the pid file still names it and otherwise exits 4 without running; `tests/gate/build-slot-lock.test.sh` also pins that guard, the TERM/INT release, and the put-back of a pid-less lock that gained a live pid during a reclaim move; `tests/jev/dispatch.test.sh` unsets `HERDR_ORG_RELAY_TO` itself so its relay cases pass whatever the caller exports.
  - `build-slot` (1.10.15): callers get the slot in arrival order, and only the first in the queue polls or reclaims the lock. Each drops a ticket in `$BUILD_SLOT_QUEUE` (default `$BUILD_SLOT_LOCK.queue`), touches it on every poll, and only the first fresh ticket tries the lock; a ticket untouched for `BUILD_SLOT_TICKET_TTL` seconds (default 30) is skipped. The lock itself is unchanged, so an older copy still interoperates and just does not queue. Holder liveness is read with `ps -p`, because `kill -0` on a pid of another user fails and a live CI build read as dead; a lock that cannot be reclaimed (lock dir of another user in sticky `/tmp`) is polled every 5 s where it used to spin. `--help` prints the usage. Every account that runs builds on the box needs this version for the order to hold.
  - `build-slot` (1.10.16, #48): a dead lock of another user no longer blocks the queue. A caller that cannot move it keeps its place and polls; a queued caller that sees the same dead or stale lock on two passes (about 5 s apart) reclaims it out of turn and then waits its turn, so the lock owner's next call clears it and arrival order holds. A caller moves the lock only while it owns its user's claim, the O_EXCL file `$BUILD_SLOT_LOCK.claim.<uid>` with its pid; a claim older than `BUILD_SLOT_TICKET_TTL` seconds (its caller was killed or suspended) is removed, and a caller that lost its claim does not move the lock. A build older than `BUILD_SLOT_STALE` seconds (default 7200) is treated as abandoned, also by queued callers. A `ps` that fails to run no longer makes a live holder look dead. The account that owns the dead lock needs this version: a queued 1.10.15 call still waits behind the others.
  - `build-slot` (1.10.18, marketplace#21): `build-slot --priority <reason> <command...>` gets the slot before every normal caller that waits; priority callers run in their own arrival order. It is for release workflows and for what the operator names, and nothing else. It does not stop a running build. `<reason>` (`[A-Za-z0-9][A-Za-z0-9._-]*`, for example `release-0.7.1`) is written into the call's queue ticket, so anyone can see who queued with priority and why while that call waits; `--priority` is refused with `--worker-check`. The priority ticket is named `0<epoch>.<pid>`, so queued 1.10.15 and 1.10.16 calls give way too; copies older than that do not queue. In a release workflow, run `cargo fetch` before taking the slot, and set `timeout-minutes` with the queue wait in mind.
  - 0.1.14 (#15 #18 #21): `tier-gauge` adds `upgrade=advised` on a `source=bounce` DIGEST whose `risky` is at or above `thresholds.risky` below the top tier, so `dispatch-worker` stops until `--upgrade-reason` or `--keep-tier` exactly as for a hard brief (fresh briefs unchanged); a `timed out` agent start reads its own pane once (`herdr pane read --source visible`): a live agent there is neither retried nor closed (`[DISPATCH-FAILED: <pane>]`, exit 1), anything else (a `Restored session` line, a bare shell, an unreadable frame) closes it and retries once with `[DISPATCH-RETRY: <pane>, <why>]`, and a second timeout closes that split too and files `[DISPATCH-FAILED: <pane>]`, exit 1; the stop gate keys its backlog fingerprint on the count plus the newest unconsumed message id, so a message landing after an in-continuation consume blocks again. #17 (jev-questions wording) stays open: its acceptance needs a measured re-run on the labelled set.
  - 0.1.15 (#29): the start-timeout live-agent check in `dispatch-worker` counts only TUI row shapes (permission-mode footer incl. `⏵⏵ accept edits on`, `? for shortcuts`, spinner, banner, folder-trust dialog rows) and never a row of the shell's echo of the typed launch line, so a pointer naming those phrases no longer makes a bare shell read as an agent, and an accept-edits agent with its banner scrolled off or a trust dialog with No preselected is no longer retried over; real `herdr pane read` frames pinned in `tests/jev/fixtures/`.
  - 0.2.0: the role skills (served as herdr-orchestrator, herdr-worker, herdr-replacer, architect, herdr-fleet, herdr-control, herdr-org-audit: each dir is named after its frontmatter name) and the conduct harness move to skylence-org/rust-binary-org-relay and are served by org-relay 1.6.0 over MCP (`plugin_herdr-agent-org_relay:<name>`, e.g. `:herdr-orchestrator`); `relay-ctl` pins 1.6.0; `fleet-ctl` names the served orchestrator skill; CI reads the skills from the pinned release. herdr-setup stays here.
  - 1.10.0: the role skills move back into the plugin as `herdr-agent-org:herdr-orchestrator`, `:herdr-worker`, `:herdr-replacer`, `:architect`, `:herdr-fleet`, `:herdr-control` and `:herdr-org-audit` (text unchanged); the daemon stops serving skills (it no longer lists a skills capability or `skill://` resources); `fleet-ctl`'s conductor pointer names `herdr-agent-org:herdr-orchestrator`. The old `plugin_herdr-agent-org_relay:<name>` names go away with a daemon upgrade past 1.9.6.
  - 0.1.16 (#36): herdr-setup no longer needs `cargo`: `relay-ctl` downloads the pinned org-relay release binary from skylence-org/rust-binary-org-relay and verifies its checksum.
  - 1.10.12 (relay 1019): the short reply is the rule. Orchestrator chat is one line except a status table on request or at a merge, release or incident; an empty stop-gate sweep answers exactly `Sweep clean.`; workers close out in one fixed `[DONE]` format (`herdr-worker`).
  - 1.10.14: bulk lanes. One worker may take 2 to 5 small issues that share files or a test run, in one PR with no commit that mixes issues; Opus from three issues up when the worker still has to design; an issue that gets stuck leaves the bundle. Release, auth and data-integrity work keeps its own lane.
  - 1.10.19: a name herdr never listed is unknown, not dead, so its await counts as coverage in `relay_status` and `relay_send` (#39); `fleet-ctl spawn` delivers the conductor's full first prompt through `conduct <org> --orient` and waits until it has settled (#34); `dispatch-worker` returns once herdr lists the worker as working instead of waiting out `herdr agent start` (#36); `build-slot --worker-check --bounce N` takes the bounce's own number (#37); `dispatch-worker` claim/restore messages name the real cause and the filed restore command quotes the todo (#35); `build-slot` asks `ps` once for the holder and itself, so a `ps` that fails once no longer makes a live holder look dead, and reads `ps -e` where `ps` has no `-o` (Git Bash) (#50); `fleet-ctl spawn` answers the folder-trust dialog by the rules of `dispatch-worker --accept-trust` (one implementation, `scripts/pane-lib.sh`), exits 1 and names the pane when no agent is live there, when herdr's agent list cannot be read or when the rename fails, and refuses an agent name herdr does not take (`[a-z][a-z0-9_-]{0,31}`, so an org name over 27 characters needs `--name`, which must start with `orch`) before it creates anything; it also creates nothing when it cannot read that list before the start, so a second conductor never starts unseen (skylence-org/claudecode-jev-marketplace#19).
  - 1.10.20: session ids (marketplace#20, text part). The orchestrator records the session of every agent it starts on that agent's own todo, as a `session:` line, and resumes only that id. A lane without the line gets a replacer. The newest session file in a lane tree is often the reviewer's.
  - 1.10.21: in a GitHub job (`GITHUB_ACTIONS=true`) a `build-slot` call that waits leaves the queue once its job is gone: exit 5, the command never ran and the lane's `--worker-check` is not spent. A cancelled release job used to leave its waiter behind, at the head of the queue for everybody (marketplace#21). It watches every process from itself up to the runner's job process (`Runner.Worker`), so a step may start it through a script, make or a subshell; one that is detached and outlives its step leaves too. Without a `Runner.Worker` above it (a container job sees only its own processes) it watches its parent only, and a `ps` without `-o` (Git Bash, busybox) never gives a verdict. Outside a job nothing changes, a detached waiter keeps its place, and a build that holds the slot is never stopped. Also: a `ps -e` that dies halfway no longer makes a live holder look dead (#50); `fleet-ctl` and `dispatch-worker` find their own directory through a directory symlink followed by `..`, and `dispatch-worker` called through a symlink asks `tier-gauge` and `waker-ctl` as the direct call does (marketplace#19).
  - 1.11.0: a second device can use the relay (#52). A `remote.json` next to the database opens a second loopback port for a Cloudflare tunnel, with a token per device; a device acts as `<name>@<device>` and has six of the ten tools. The local port is unchanged, except that it refuses requests that come through Cloudflare. Setup: the crate's README.
  - `review-gate-check` measures the L10 review gate at accept (lines in code, surfaces by one Jev request)
  - `integration-gate` (0.1.8) is the L7 merged-state gate outside build-slot's Rust path: `--slug S --cwd TREE [--base origin/main] [--cmd "CMD" ...] [--known-fail REGEX ...] [--notify AGENT] [--comment]`. It fetches, detaches HEAD at the tip, and makes a local merge of `--base` there when the tip lacks it (repo hooks off; a conflict aborts, prints `MERGE-CONFLICT`, exits 3; a merge that fails without a conflict, or would overwrite an ignored lane file at a path `--base` added since the merge base, or would replace a lane file or symlink standing where `--base` adds a directory, prints `MERGE-FAILED` with the reason, exits 2; an ignored directory is no obstacle), runs each command (default: `.herdr-gate` lines, else `make check` then `make test`) with a log at `/tmp/gate_<slug>_<n>.log`, names the distinct `--- FAIL` / `FAIL` / `panic:` / `not ok` lines, and downgrades `--known-fail` matches, never for an rc of 126 or more (`known-only rc=N`) and never past a crash marker in the log, because make exits 2 for a crashed recipe. Crash markers print as `crash:` lines and live in `CRASH_RE` in the script: make's `*** [target]` report of any signal or of `Error 126-255` (measured on GNU make 3.81; the make 4 `[Makefile:N: target]` forms are tested as strings only), a shell's job report of a crashed child (`sh: line 1: <pid> Segmentation fault: 11  ./x`, dash's bare `Segmentation fault: 11` line; the Linux spellings `Aborted` and `Trace/breakpoint trap` as strings only), `(core dumped)`, CPython's `Fatal Python error:` line, and a runtime's signal tag. A test name that mentions a signal (`ok 4 - prints Abort trap`) is not a crash; a crash that leaves no such line in the log is not seen. Anchor the regex (`--known-fail 'TestFlaky \('`): a bare `TestFlaky` also hides `TestFlakyButRealRegression`. The gate owns the tree for its run: never gate a tree a live worker writes to. Gate commands run on a detached HEAD, so in them `git rev-parse --abbrev-ref HEAD` prints `HEAD`, `git symbolic-ref HEAD` fails, `git branch --show-current` prints nothing and `@{upstream}` does not resolve. On every exit, merged or in place, including HUP, INT and TERM, it puts HEAD, the branch, the index and tracked files back exactly as found; untracked files a command creates stay, and files it deletes do not come back. Restore keeps what it would discard first (tracked changes, a merge a command left in progress included, as `refs/integration-gate/<slug>/stash`, a stash-like commit for `git stash apply <ref>`, so the gate never writes `refs/stash`; a moved detached HEAD as `refs/integration-gate/<slug>/head`; a moved lane branch as `refs/integration-gate/<slug>/moved`, the branch then reset to its SHA; each ref's reflog keeps earlier runs), runs those ref writes with the lane's hooks off, and a verifier compares the result with the snapshot taken before anything ran: `RESTORED:` names what was found and kept only when the verifier confirms the put-back, otherwise `RESTORE MISMATCH:` names what differs and the command that puts the tree back, and the gate fails. It ends with `GATE-DONE <slug> tip=… merged=… restore=ok|mismatch failed=… known=…` (the `--notify` body and the `--comment` line carry `restore=` too); `--notify` wakes the orchestrator with `relay-ctl send --kind job`, on a signal too. Trust boundary: `.herdr-gate` and the Makefile come from the gated tree, the lane under review, and run through `sh -c` with your privileges, so a lane can choose its own gate; the gate warns when the tree's `.herdr-gate` differs from the base's (or the base has none), and `--cmd` gates with commands you chose. Exit 0 no unknown failure, 1 failures or `RESTORE MISMATCH`, 2 usage or `MERGE-FAILED`, 3 merge conflict, 128+signal on a signal
  - `review-package` (0.1.8) writes the L10 review package to one file: `--base B --head H` (whole PR: three dots on both diffs, two on the log) to `/tmp/<slug>_review.diff`, or `--from F --to T [--round N]` (delta after a bounce: two dots throughout) to `/tmp/<slug>_review<N>.diff` (N defaults to 2, so every round keeps its package); `--from` must be an ancestor of `--to` (after a rebase it is refused: use `git range-diff` or re-review the whole PR); an existing package is refused unless `--force`; `--out` overrides, and its directory must exist; refuses (exit 3) when the tree's HEAD is not the reviewed tip; prints the path and line count
    - 0.1.11: a delta whose range holds merges is packaged from the branch's first-parent non-merge commits under a `# MERGES IN RANGE` header line, and each merge is classified against `--base` (delta default `origin/main`; an explicit one that does not resolve is refused): a merge whose second parent is in the base has its commits listed and excluded, any other merge (a same-branch co-worker's `git pull`, or an unresolved default base) has its commits listed and included with `-p`, merges on that side with their remerge-diff (`--cc` on a git without it), so a merge nested on a co-worker's side keeps its resolution edits; every merge then shows its `git show --remerge-diff`. A coverage net names every path of `git diff --name-only F..T` that has no diff in the package: as excluded with a base merge, or as `# WARNING UNCOVERED PATHS` (also on stderr). A merge-free range is unchanged.
  - `jev` is the shared door to the TypeSafe API; `jev-questions.json` holds every question and threshold
  - `waker-ctl` is the org-side client of the org-waker herdr plugin (register, unregister, list, drain, doctor)
- **Hooks** (`hooks/hooks.json`, wired on install):
  - `org-lane-mark.sh` (PreToolUse on Bash and skyline_run) records one line per org event, `dispatch` or `wait`
  - `org-stop-gate.sh` (Stop) blocks a marked session's first stop after each org-state change with the anti-idle sweep, and asks for a one-line reply in chat
  - `org-conduct-refresh.sh` (SessionStart, matchers `startup|resume|compact`) primes the role-skill contract in fresh sessions and re-injects the re-read order after compaction
- **templates/claude-md.md**: worker guidance to paste into `~/.claude/CLAUDE.md` on a machine that runs lane workers.
- **templates/reviewer-brief.md**: the L10 reviewer-lane dispatch contract — two-stage verdict (spec compliance and artifact quality), severity-ranked findings, forced `READY:` verdict, review-package-as-file.
- **templates/reviewer-delta-brief.md** (0.1.8): the round-2 delta-review contract for a FRESH reviewer after a bounce: CONTEXT (round-1 findings, the ruling, CLOSED ids that stay closed without new evidence, `[MINOR-DEFERRED]`), the two-dot delta package, a FIX MAP stage, delta targeting (the new rule at every writer and consumer, consumers of the new state, mutation tests, docs against code), and the same conduct, verdict, report and NEVER lines as `reviewer-brief.md`. The placeholder list sits in a comment at the top. 0.1.11: it judges only the ids the delta adds or re-keys and reopens a closed id only in a named `REOPEN:` section; both reviewer templates require EVIDENCE LABELS (every "red"/"passes" claim executed or labelled `(by reading, unrun)`).

## Calibration

The tier criteria `tier-gauge` asks Jev about ship in `scripts/jev-questions.json` and change only by PR. Recalibrate them locally first, in the overlay, and promote a change only once it holds on more than one session's briefs.

- **Where the overlay lives.** `JEV_QUESTIONS_OVERLAY`, default `~/.claude/jev-questions.json`: the same shape as the shipped file, deep-merged over it, and ignored (never fatal) when it does not parse. `scripts/jev doctor` prints whether it was merged. Keep a `_calibration` note in it saying what changed, when, and on which sample.
- **Label briefs from outcomes, not from reading them.** For each finished lane, write `<todo-slug> <tier>` to a labels file, the tier being the one the lane turned out to need: `mechanical` when a transcription-grade brief landed first pass on the cheap tier; `hard` when it took an upgrade, a replacer, or two or more bounces for approach (not typos); `ordinary` otherwise. `tier-gauge --todo <slug> --show-brief` prints the exact text that was gauged (the body, or the latest `[BOUNCE]` DIGEST), so you label what was measured.
- **Compare runs.** Gauge every labelled slug twice, shipped criteria versus overlay, and count agreements per tier. The request checksum covers the questions, so a changed criterion is never answered from cache:

  ```bash
  export HERDR_ORG_ROOT=~/.herdr-org/<org>   # board (and so --todo) refuses to guess an org
  # tier=null in the output means ungauged: no key, no root, or no such todo
  while read -r slug label; do
    shipped=$(JEV_QUESTIONS_OVERLAY=/nonexistent tier-gauge --todo "$slug" --json | jq -r .tier)
    overlay=$(tier-gauge --todo "$slug" --json | jq -r .tier)
    echo "$slug label=$label shipped=$shipped overlay=$overlay"
  done < labels.txt
  ```

  Every call lands in `JEV_AUDIT_FILE` (default `~/.claude/jev-audit.jsonl`, one JSON object per line: `ts`, `set`, `model`, `request_sum`, and `answers`, plus `ms`/`tokens` on live calls, `cache` or `stub` otherwise). The history of a run reads back with `jq -c 'select(.set == "tier-gauge" and (.stub | not)) | {ts, request_sum, tier: .answers.tier.choice, conf: .answers.tier.confidence}' ~/.claude/jev-audit.jsonl`.
- **Promote** to `scripts/jev-questions.json` only when the overlay wins on labelled briefs from at least two sessions. 0.1.8's promotion of the first calibration did NOT meet that bar: it was an operator decision taken after two sessions. Session 1 (18 labelled briefs: tier match 11/18 shipped vs 13/18 overlay, worker briefs 1/4 → 4/4) compared the two; session 2 ran with the overlay active and compared no shipped run (`risky` tracked the real surface on four bounce briefs, 0.54 / 0.71 / 0.93 / 0.15, while `tier` read ordinary on all four and so missed both hard bounce briefs; on bounces read `risky` for surface risk). Both samples are small and session 1 tuned on its own set: re-read the audit after the next session before promoting again. An overlay equal to the shipped criteria is now a no-op; keep yours only for what you are still testing.

## Install

```
/plugin marketplace add skylence-org/claudecode-jev-marketplace
/plugin install herdr-agent-org@claudecode-jev-marketplace
```

Then start a session bound to one org. `conduct` is on the plugin's `scripts/`
dir; put that dir on your `PATH` once (see [Setup](skills/herdr-setup/SKILL.md) S3)
and the rest is one command:

```bash
# inside Herdr, in a pane:
conduct my-feature                 # creates the board if missing; injects the doctrinal defaults: --model opus --effort high --autocompact 1m, advisor off
conduct my-feature --model fable   # an explicit --model/--effort/--autocompact/--advisor wins over the injected default
CONDUCT_EFFORT= conduct my-feature    # an empty CONDUCT_MODEL / CONDUCT_EFFORT / CONDUCT_AUTOCOMPACT suppresses that injection; CONDUCT_ADVISOR=<m> turns an advisor on
conduct my-feature --resume        # resume the last session instead of a new one
conduct my-feature --orient        # new session whose first prompt is the orchestrator pointer (what fleet-ctl spawn types)
```

### conduct reference (formerly `orgclaude`; a deprecated shim with the old name forwards until the next minor)

```
conduct <org-name> [--orient] [claude args ...]
```

| Parameter | Required | Rules |
|---|---|---|
| `<org-name>` | yes, first argument | Letters, digits, `.` `_` `-` only. Rejected before anything touches disk: empty, leading `-`, any `/`, `.`, `..`, whitespace or other characters. Resolves to `~/.herdr-org/<name>`; a missing board is created, an invalid name creates nothing. |
| `--orient` | no, any position after the org name | Taken out by conduct, never passed to `claude`: the new session's first prompt is the orchestrator pointer. Refused (exit 2) together with `--resume` or `--continue`. |
| everything else | no | Passed to `claude` unchanged, plus injected defaults: `--model opus --effort high --autocompact 1m` are prepended UNLESS the args already carry that flag (explicit wins), with `CONDUCT_MODEL` / `CONDUCT_EFFORT` / `CONDUCT_AUTOCOMPACT` overriding a default and an EMPTY value suppressing the injection. Code Mode is off for the conductor (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=0`, 1.9.2) so Remote Control works on it; `CONDUCT_CODE_MODE=1` turns it on, an empty value leaves the box setting, and a pre-1.9.2 Code Mode session resumes only with `CONDUCT_CODE_MODE=1`. An injected window is also exported as `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (1.9.1), the one place a mod such as the status-bar HUD can read it. With no `--advisor` in the args and no `CONDUCT_ADVISOR`, the session gets `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1`, so the box's `advisorModel` does not reach the conductor. Any claude flag works: `--resume`, `--permission-mode bypassPermissions`, … |

Order matters: the first argument is always consumed as the org name, so
`conduct --resume my-feature` is rejected with exit 2 rather than creating a
board named `--resume` (which is exactly what the unvalidated 1.4.0 did).

Exit codes: `2` usage error, invalid name, or `--orient` with `--resume` /
`--continue`, `1` board creation failed, `127`
claude not on PATH. Otherwise conduct `exec`s claude, so the exit code you see
is claude's own. Run with no arguments to print usage plus the existing orgs.

Windows (1.9.4): PowerShell and cmd cannot run an sh script, so `scripts/windows/`
ships a launcher pair, `conduct.cmd` and `conduct`. Copied once to a folder on
`PATH`, it runs this `conduct` under Git Bash from the newest installed plugin
version; [Setup](skills/herdr-setup/SKILL.md) S3 has the commands. It exits `127`
as well when Git Bash or the plugin is missing.

Windows (1.9.5): the plugin also ships `bin/org-relay-windows-x64.exe` (x64,
static C runtime), and `bin/org-relay` picks it under Git Bash. Nothing
installs or supervises the relay there; [Setup](skills/herdr-setup/SKILL.md)
S2 has the commands to start it by hand.

`conduct` exports `HERDR_ORG_ROOT`, puts `scripts/` on `PATH`, creates the board
when it is missing, and then `exec`s claude. It is a script rather than a shell
function on purpose: those two variables only need to reach the CLAUDE PROCESS —
claude forwards them to workers itself, and `dispatch-worker` reads them from its
own env — so `exec` from a script is sufficient and nothing has to leak back into
your interactive shell.

The equivalent by hand, if you are not using `conduct`:

```bash
export HERDR_ORG_ROOT="$HOME/.herdr-org/my-feature"
export PATH="<plugin-root>/scripts:$PATH"   # board, dispatch-worker, waker-ctl
board init "$HERDR_ORG_ROOT"
claude
```

Split panes do NOT inherit the requester's environment: they get the herdr server's env (measured on herdr 0.7.5, 2026-07-28). `dispatch-worker` therefore passes `--env HERDR_ORG_ROOT=...` and `--env PATH=...` on the split itself; a hand-rolled `pane split` must do the same or the worker resolves neither the board nor the org scripts.

## Two Claude-specific facts that shape the doctrine

**Pane reads are frames; the board is what survives.** `--source visible` (or `--source detection`) shows the current frame. `recent` and `recent-unwrapped` reach back through the pane's host scrollback, and on the Claude Code build measured here that scrollback does carry committed transcript, so a bigger `--lines` really does recover past turns. Two limits still bind: a worker mid-turn has scrolled nothing yet, so `recent` equals `visible` until it commits output; and scrollback dies with the pane, so reaping an agent (L4) takes its history with it. Hence the board comment trail is the record, and every brief orders milestone comments at phase boundaries rather than one summary at the end. Note that Herdr's docs state alternate-screen rows never enter host scrollback and count Claude Code as a full-screen agent. That is not what this build did (measured 2026-07-23 on herdr 0.7.5, two independent panes), so re-check with `herdr pane read <pane> --source recent --lines 300` before trusting either statement.

**Claude Code is not authoritative for its own state.** `herdr integration install claude` installs a session-identity hook so Herdr can restore the pane after a server restart. It does not install lifecycle hooks, so state still comes from Herdr's screen-manifest detection, and `blocked` is reported only when a known approval or permission UI is on screen. `herdr agent wait` is a good-enough settle signal, not a contract; `herdr agent explain <target>` diagnoses a state that looks wrong.

A third practical point: a Claude worker started with no arguments stops at its first permission prompt and parks in `blocked`. Dispatch full-auto lane workers explicitly.

```bash
dispatch-worker --name impl-a --todo impl-a --cwd /abs/lane-tree \
  -- --permission-mode bypassPermissions
```

`dispatch-worker` fills in the doctrinal default itself (`--model sonnet` at `--effort high` for a Claude worker, haiku at `medium` for a mechanical brief, opus at `high` for a reviewer) when you pass none, so silence at dispatch cannot resolve to whatever the box is installed at. Going above that default requires `--upgrade-reason "<why>"`, which the script refuses to skip and files on the lane todo as `[MODEL: ...]` or `[EFFORT: ...]`. A bare `herdr agent start` has no such protection, so pass the setting yourself there. Both rules come from [issue #32](https://github.com/skylence-org/multi-llm-marketplace/issues/32).

A brief `tier-gauge` reads as HARD below the top tier (`upgrade=advised`) stops the dispatch before any pane exists: pass `-- --model opus --upgrade-reason "<why>"` or `--keep-tier "<why>"`, filed as `[TIER-KEPT: model=<m> brief_tier=<tier>, <why>]`. To change a just-started worker's model, `dispatch-worker --relaunch <name> --model <m>` (with `--upgrade-reason` or `--keep-tier`) closes its pane and starts the same name in the same lane tree with the same todo, filing `[RELAUNCH: <old pane> -> <new pane>, <why>]`.

## The Herdr substrate at a glance

| Concern | herdr-agent-org |
| --- | --- |
| Board and todos | Filesystem board (`scripts/board`) |
| Worker PTYs | `herdr pane split` plus `agent start` |
| Read and steer | `herdr agent read` / `SendMessage` ping and `relay_send`; never the composer (L11) |
| Wake with lanes in flight | org-relay `relay_await` (task-backed), armed as the turn's last call; fallback `herdr agent wait` |
| Idle wake | nothing armed: a native `SendMessage` ping (pointer plus relay id) or the nudge net starts the turn; `relay_send` returns `live_await`, ping only when it is false or absent (older daemon) (a sender whose turn ends with the send, a worker's doorbell, pings once regardless) |
| Agent state | Herdr semantic states plus sidebar |
| MCP required | org-relay for messaging; the board itself is CLI only |
| Run location | **Must** be `HERDR_ENV=1` |
| Peer discovery | `herdr session list` plus per-session agent list |

## Typical flow

1. Operator: "you're the conductor", which invokes the `orchestrator` skill.
2. Orchestrator initializes or reads the board and plans the program itself (L3: no planner agent exists in this org).
3. Dispatch: `dispatch-worker --name <lane> --kind claude --todo <slug> --cwd <lane-tree> -- --permission-mode bypassPermissions`.
4. The worker invokes `herdr-worker` and reports milestones via `board comment`.
5. The orchestrator arms `herdr agent wait`, verifies claims by re-running them, gates the build once, and merges. Workers never compile, except the L7 AMENDMENT check (one `build-slot --worker-check` per lane and round; 0.1.11 proposal).

## Notes

- Hook markers live at `/tmp/claude-herdr-org-lanes-<session_id>`, one file per session.
- The stop gate follows two rules, both field-driven (2026-07-21): the premise follows recorded evidence (a session that only armed waits is not told it dispatched workers), and an answered sweep settles until org state actually moves. Since 0.1.10, with nothing in flight and a known relay backlog of 0, new lifecycle `wait` lines alone are not a move (at a backlog above 0 they still re-block); the in-flight-to-done edge, a new dispatch line and any backlog change still block once.
- Prefer `${HERDR_BIN_PATH:-herdr}`; Herdr injects that variable inside managed panes.
- Pair with `starter@xve-claude-marketplace` (`/starter:setup`) for the baseline guidelines and judge-hook, and with `skyline-claude` for hash-guarded edits.
- `tests/conduct/` pressure-tests the role skills' conduct clauses on a live model (superpowers-style RED/GREEN doctrine testing): `sh tests/conduct/run-conduct.sh` is BILLED; `--self-test` (stubbed, free) runs in CI; `--without-skill` captures baseline rationalizations to close in the skills' tables.
