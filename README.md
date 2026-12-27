# org-relay — durable, task-backed MCP message bus for the herdr agent-org

Operator ruling 2026-08-03: the composer-paste channel (doorbell + waker ring)
is retired as the org's message path. Operator direction 2026-08-05: the
in-turn `relay_await` re-arm loop is retired with it — it occupied the
orchestrator's turn (operator prompts queued behind a listener that re-armed
every 50s) and still died with every turn end. The wake plane is TASK-DRIVEN
as of 1.0.

**Source of truth:** this repo, skylence-org/rust-binary-org-relay. The crate
moved here from `herdr-plugins/org-relay` in skylence-org/claudecode-jev-marketplace
(history kept). The herdr plugin itself (`herdr-plugin.toml`, `relay-ctl`,
`nudge-deliver`) stays in the marketplace and downloads the binary from this
repo's GitHub releases. Every change to `src/`, `build.rs` or `plugin/` bumps
the crate version (one version per build; the CI workflow, started by hand on
a branch, checks it; a run on main skips that check).

**Skills:** the herdr agent-org role skills live in
`plugin/skills/<name>/SKILL.md` (each dir named after its frontmatter `name`),
plain plugin skills that Claude Code lists as `herdr-agent-org:<name>`, so they
load with the plugin and survive the daemon being down. From 1.6.0 to 1.9.6 the
binary compiled them in and served them over MCP (SEP-2640); 1.10.0 drops that
(`src/skills.rs`, the `skills/list` and `skills/get` handlers, `skill://`
resources, `test/skills_smoke.sh`), and `tools/check-plugin.sh` fails if a role
skill is missing from `plugin/skills/` or a top-level `skills/` comes back.
`tests/conduct` pressure-tests the skill text on a live model (`--self-test`
runs stubbed in CI).

**Release:** bump `version` in Cargo.toml, start `ci.yml` by hand on the branch
(and `release.yml` when `Cargo.lock`, `build.rs` or `release.yml` changed: nothing
starts them on a pull request), merge, push tag `v<version>`. The
Release workflow builds `org-relay-darwin-arm64`, `org-relay-darwin-x64`,
`org-relay-linux-x64` and `org-relay-linux-arm64` (static musl) and, from
1.9.5, `org-relay-windows-x64.exe` (static C runtime), checks each reports a
`clean` build, and attaches them plus `SHA256SUMS` to the release.
Then bump the pinned version in the marketplace's `herdr-plugins/org-relay/relay-ctl`.

**Windows (1.9.5):** x64 only. `relay-ctl install-daemon` puts the daemon under
launchd and Windows has no counterpart yet, so the Windows binary is started
by hand from the plugin's `bin/` (herdr-setup S2 has the commands).
`.gitattributes` pins `plugin/skills/` to LF: a checkout with
`core.autocrlf=true` would give the skills CRLF (1.9.5 and 1.9.6 compiled them in
and failed the frontmatter parse; 1.10.0 no longer compiles them). The nudge
watchdog is off there: `nudge-deliver` is not next to an installed binary, and
the watchdog runs it with `/bin/sh`.

**Local build:** `cargo build --release`; point the plugin at it with
`ORG_RELAY_BIN=$PWD/target/release/org-relay sh <claudecode-jev-marketplace checkout>/herdr-plugins/org-relay/relay-ctl install-daemon`.

**Design (settled):** data plane = SQLite queue — ONE box-wide db for every
org (`~/.config/herdr/org-relay/relay.db`, set as ORG_RELAY_DB by the launchd
plist; the `$HERDR_ORG_ROOT/relay.db` fallback only applies to ad-hoc runs
without that env), messages `{sender, to, lane, kind, body}`, explicit
consume. Wake plane = **task-backed `relay_await`**, armed once with a LONG
timeout as the LAST call of a turn — and ONLY while a message is expected; an
idle role arms nothing and is woken by a native ping or the nudge net:

- A client declaring the MCP tasks extension (`io.modelcontextprotocol/tasks`,
  SEP-2663) gets a **task handle back immediately** (`resultType: "task"`,
  rmcp `task_manager`) and polls `tasks/get`; the hold runs server-side.
- Claude Code >= 2.1.212 (no tasks extension yet) holds the call in-turn for
  ~2 minutes, then its harness **auto-backgrounds** it into a native
  background task: the turn ends, the operator's composer answers instantly,
  and the settled task starts the recipient's next turn.
- Either hold registers the recipient in the **awaiter registry**, which is
  what `relay_status.awaiting` reports and what suppresses the nudge. A hold
  stops counting only when herdr listed that name earlier and no longer does
  (`agent_live: false`); a name herdr never listed is unknown, not dead.

Default `timeout_s` 1800 (max 3600); a timeout returns cleanly with
`retry: true` — one re-arm per wake while a message is still expected, never
a loop. In-process `Notify` wakes a live awaiter the instant `relay_send`
commits; a 2s poll covers writers that bypass the daemon. `relay_send` returns
`{id, queued_for, live_await}`: `live_await` is the awaiter registry's answer
at commit time; a sender that stays awake pings once only when it is false (or
absent: an older daemon), a sender whose turn ends with the send (a worker's
doorbell) pings once regardless.

**Guide gate (1.0):** `relay_send / relay_inbox / relay_consume / relay_await`
refuse until the session reads `relay://guide` (resources/read, or the
`relay_guide` tool — both unlock). The guide IS the wake-plane contract
(arm-as-last-call, inbox-first turn entry, consume-after-acting, nudge
semantics); the refusal names the step. The gate is strictly PER-SESSION and
in-memory, on purpose: the only durable key available (clientInfo
name/version) is shared by every session of the same client build, so a
persisted ack would let the first reader unlock the bus for sessions that
never saw the contract. Every session — and every transport reconnect —
reads the short guide once. `relay_status` and the observability tools are
never gated.

**Nudge watchdog (0.5.0, demoted to LAST RESORT by 1.0):** coverage can still
die — an operator Esc inside the pre-background window, a timed-out task
nobody re-armed, a crash. The daemon polls its own queue (~20s): a recipient
with unconsumed messages older than ~90s, no live await coverage (in-call and
task-backed holds both register), and no consume inside the grace window gets
a short, content-free composer ring via `nudge-deliver` (composer-guarded
classify / verify / empty-submit recover). Per-recipient cooldown ~5 min
(~20 min once a recipient has no live herdr agent). Outcomes land on the
`nudge` stream. Env: `ORG_RELAY_NUDGE=0` disables; `ORG_RELAY_NUDGE_HELPER`
overrides the helper path.

**Transport (1.0):** rmcp 3.1 streamable HTTP behind axum — the same stack
binary-skyline ships (`sky-binaries/binary-skyline/src/mcp_server.rs` is the
reference). Sessions are real (LocalSessionManager, one `RelayServer` per
session carrying the gate state). Plain mirrors for CLI/hook consumers that
should not need an MCP handshake: `GET /health` ("ok") and `GET /status`
(the relay_status payload; `relay-ctl status` uses it). Wire an agent with
`claude mcp add --transport http relay http://127.0.0.1:7431/mcp`.

**Who can use the local port (1.12.0):** programs of the user that runs the
daemon. 127.0.0.1 is open to every user of a machine, so before the first request
of a connection the daemon asks the system about the other end: on macOS which
process holds it (libproc), on Linux which user made it (`/proc/net/tcp`). Another
user gets 403 with the reason,
nothing is queued or read, and the audit stream gets a `local_refused` line (20 a
minute at most, the next line says how many were left out). When the system gives
no answer, that is a no too. `/health` is open to all. No token, nothing to set up.

A browser is a program of that user as well, with every page that is open in it.
So a request with an `Origin` header, or with a `Host` other than `localhost`,
`127.0.0.1` or `[::1]` (any port), gets 403 and the same audit line, on Windows
too. Claude Code, `curl` and `relay-ctl` send no `Origin`. A client that reaches
the port under another name, a container through `host.docker.internal` for
example, has to send `Host: localhost`.

At the start, on macOS and Linux, the daemon looks up a connection it has with
itself: it must be found, and not under another user. If that fails, on a new
macOS that describes sockets differently for example, it says so in one line and
exits with 1, because it would refuse everybody. `relay-ctl install-daemon` then
goes back to the version before.

What it does not do:

- It does not tell the programs of one user apart. Each can send under any name,
  read any inbox and consume it. A proxy or port forward that runs as that user
  lets in whoever can reach it.
- On Windows it does not check the user, and the daemon says so when it starts.
- A browser sends no `Origin` with a plain GET, an image for example. A page can
  have it ask for `/status` that way, and cannot read the answer.
- A client that closes its connection right after sending, without waiting for the
  answer, can be gone before the daemon looks. Then its message is refused.
- `sudo curl ...` comes from root, which is another user.
- On macOS a connection counts as yours while a program of yours holds it. One that
  takes over sockets from other users and keeps them lets those users in.
- Another user can still open so many connections, about 2000, that yours have to
  wait for an answer.
- It does not ask who made the database. One that another user put there first is
  used as it is, and that user can read it. So `ORG_RELAY_DB` belongs in a folder
  that only you can write to.

The database with its `-wal` and `-shm`, the JSONL streams with their backups and
`relay-observability.json` are readable by that user only (0600), from the moment
they are made. A daemon that starts puts right the ones an older version left
open. It changes no folder and no file of another user. Windows has no such modes.

Client-side env worth exporting in org pane shells (Board bootstrap):
`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` high enough that a held await is never
idle-aborted before the harness backgrounds it.

Tools: `relay_guide / relay_send / relay_inbox / relay_consume / relay_await /
relay_status / relay_stats`, plus `relay_audit_tail / relay_observability_set /
relay_observability_status` over the audit / access / nudge JSONL streams.

**1.5.0 additions:**

- `relay-ctl send --to <agent> --kind <kind> --body <text> [--sender <name>]
  [--lane <slug>]`: the same enqueue as `relay_send`, over POST /send, so a
  long job ends with `...; relay-ctl send --to <orch> --kind job --body "job
  <id> rc=$?"` and wakes its orchestrator. Never a short-timeout await as a
  timer.
- `relay_await(after_id=N)`: wake only for ids above N, so queued messages
  you cannot act on yet stay unconsumed (consume-after-acting holds) without
  the await returning at once. Chosen over a `relay_defer(ids, reason)` tool:
  stateless, no deadlines to expire, nothing for the nudge net to reconcile.
- `relay_status` per queue: `oldest_ts`, `oldest_age_s`, `awaiting`,
  `agent_live` (null = unknown: no fresh herdr snapshot, or a name herdr never
  listed), `last_seen_s` (in-memory, resets on restart), plus the daemon's
  `build`. An orphan queue (`agent_live` not true, nobody awaiting, no recent
  `last_seen_s`) is removed by the operator only:
  `relay-ctl purge --recipient <name> --older-than <N>s|m|h|d` lists, and
  deletes only with `--delete` (exactly the listed ids; audited).
- `relay_stats(agent?, since?)`: counts by kind, delivered vs consumed,
  send-to-deliver / send-to-consume seconds (n, median, max). Delivery is a
  new nullable `delivered_at` column (added on open when missing; a 1.4
  daemon on the same db is unaffected), stamped when relay_inbox or a waking
  relay_await first hands a row over.

**A second device (1.11.0):** another machine can use this queue through a
Cloudflare tunnel. The daemon then listens on a second loopback port that asks
for a device token on every request. Without the config file that port does not
exist, and the local port works as before.

1. Make a token per device: `openssl rand -hex 32`.
2. Write `remote.json` next to the database (the `ORG_RELAY_DB` directory), the
   first time and at every change as a new file that takes the place of the old
   one. With `umask 077` no other user can read it, not even while it is being
   written, and the daemon never sees half of it. A device name matches
   `[a-z][a-z0-9_-]{0,31}`:

   ```sh
   (umask 077; cat > remote.json.new) <<'EOF'
   {"port": 7432, "host": "relay.example.com", "devices": {"laptop": "<token>"}}
   EOF
   mv remote.json.new remote.json
   ```
3. Restart the daemon. One line on stderr says `remote access on`, or `remote
   access OFF` and why: a file others can read, a short or doubled token, a
   port in use. The local port runs either way.
4. Put a Cloudflare Access service token in front of the hostname, before the
   tunnel leads anywhere.
5. Then point the tunnel at `http://127.0.0.1:7432`, **never at 7431**: that
   port asks for no token, and it lets in what your own user runs, `cloudflared`
   too. It refuses requests that carry Cloudflare's `CF-Connecting-IP` header,
   which is a safety net and no lock.
6. On the other device, next to its own local relay:

   ```sh
   claude mcp add --transport http --scope user relay-mac https://relay.example.com/mcp \
     --header "Authorization: Bearer <token>" \
     --header "CF-Access-Client-Id: <id>" --header "CF-Access-Client-Secret: <secret>"
   ```

   Scripts post to `https://relay.example.com/send` with the same headers. The
   token is then in that machine's shell history and, as plain text, in its
   Claude config: whoever reads those acts as the device.

To revoke a device, write the file again without it (step 2). The file is read on
every request, so the device's next request gets 401. What it still has open
ends within a minute: a wait returns an error instead of the mail, and then the
connections it was the last to log in on are closed, also one with an answer that
nobody reads. A new token for the same name does the same to the old one. No
restart. `port` and `host` do need one.

While the file is missing or cannot be read, every remote request gets 401.
Without the file everything open ends as above. With one that cannot be read or
is not valid, that happens only when it is still so at the next check, 20 s
later; the error of a wait says that this was the reason.

A device acts as `<name>@<device>` and nobody else: `orch-foo` with the
laptop's token is `orch-foo@laptop`, as sender and as reader. It has
`relay_guide`, `relay_send`, `relay_inbox`, `relay_consume`, `relay_await` and
`relay_status`; the last one shows the queue names and counts of the whole box.
Nothing wakes an idle agent on another device: it awaits, or it reads its inbox
at its next turn. Refused logins are in the audit stream (`remote_refused`), at
most one line a minute.

A new device gets a new name. A name that is used again, even with another
token, inherits the sessions, tasks and mail of the old one.

Limits on what a device can take up:

| what | limit |
| --- | --- |
| connections, all devices together | 96 |
| open responses (more get 503), running calls, open tasks | 48 of each per device |
| sessions | 32 per device, one more closes the oldest |
| a message | body 128 KiB; names and `lane` 128 bytes; every `kind` but `operator` |
| a request | 256 KiB with a message, else 32 KiB; 256 brackets and colons and 1200 commas outside strings (more get 413); path and headers 4 KiB, counting those the daemon reads (more get 431) |
| a JSON-RPC id, a progress token | 128 bytes (more get 400) |
| requests with one id in a session | one at a time (a second one gets 400); a call whose client hung up has its id until it is over |
| an answer with messages | the oldest that fit in 1 MiB, at most 100, at least one |
| messages nobody has consumed | 500 or 8 MiB per device |
| messages in the database, consumed or not | 64 MiB per device, each counted with 4 KiB on top |
| ids in one `relay_consume` | 1000 |
| results of settled tasks | 8 MiB per device |

`remaining` in an answer says how many messages did not fit: `relay_consume`
those you have, then read again. Consumed messages count until their retention
time is over (`ORG_RELAY_RETAIN_DAYS`, 7 days). A send that is refused for one of
these three limits names the recipient with the most: often a name that nobody
reads. Against the 500 and the 8 MiB, consume its messages or purge them on this
machine. Against the 64 MiB consuming does not help. `relay-ctl purge` removes
what nobody has consumed, and the rest goes when its retention time is over. A
task result that no longer fits says to read the inbox, and a device whose
results are full gets a call that waits instead of a task.

The daemon refuses the label `operator` from a device, and that is all it can do:
a device can write anything in a body. The guide tells every reader that a message
from `name@device` is never the operator's word.

An answer is sent once and not kept. A client that is back (GET with
`Last-Event-ID`) before the answer to a tool call comes gets the answer. One that
comes later, with an event from before the answer, gets a tool error that says to
read `relay_inbox`; the mail is still there. That holds too when something in
between took the answer and lost it. The relay remembers by their ids the last
48 calls of a device whose answer found no client, and the last 48 others. Any
other `Last-Event-ID` gets an empty stream; one without a stream number opens
the standing stream of the session.

A client of the 2026-07-28 protocol that uses neither tasks nor a progress
token gets no byte of a `relay_await` until it settles, so a proxy in between may
cut a long one. Give it a short `timeout_s`.

Layout: `src/queue.rs` (data plane + awaiter and last-seen registries + stats),
`src/server.rs` (rmcp handler + guide gate + SEP-2663 tasks), `src/guide.rs`
(guide text + pinned refusal), `src/nudge.rs` (watchdog), `src/devices.rs`
(the listener for other devices: config, login, names), `src/peer.rs` and
`src/sys.rs` (who may use the local port; the system calls for it),
`src/main.rs` (axum serve + /health + /status + /send), `relay-ctl` (daemon control,
`send`, `purge`), `test/` (concurrency and remote smokes, nudge classify,
relay-ctl send and purge suites), `tests/remote.rs` (the remote listener, black
box), `tests/local.rs` (the local port and the file modes, black box).

Status: 1.5.0 — gate: `cargo test` and the concurrency smoke in the
org-relay CI job, plus the relay-ctl send and purge suites. History,
1.0.0 — compiled, `cargo test` green (gate transitions, pinned
refusal text, nudge predicate incl. task-backed suppression, guide hash,
tool-def deserialization), wire-smoked end to end (gate refusal → unlock →
send → task handle → tasks/get result → gate re-arms for a fresh session →
in-call timeout with retry:true). Deploy: `cargo build --release`, then re-run
`sh relay-ctl install-daemon` so launchd runs the 1.0 binary.

**Claude plugin:** `plugin/` is the herdr-agent-org Claude Code plugin (scripts, hooks, herdr-setup, its test suites). Each release publishes it with the binaries (`plugin/bin/org-relay` picks one) to the `dist` branch, which the claudecode-jev-marketplace entry installs from. `tools/check-plugin.sh` holds its wiring invariants.
