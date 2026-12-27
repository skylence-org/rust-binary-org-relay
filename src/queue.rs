//! Data plane: the SQLite queue, observability streams, awaiter registry,
//! and the tool operations themselves. Ported intact from the 0.5.x
//! hand-rolled server; the transport moved to rmcp (server.rs) but every
//! queue semantic here is unchanged: explicit consume, second-precision ISO
//! stamps, WAL, one box-wide db resolved by `db_path()`.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rusqlite::Connection;
use serde_json::{json, Value};
use tokio::sync::Semaphore;

/// What the work for other devices may take of what this process shares with
/// everybody on this machine.
pub struct Bounds {
    /// Looks at the database at one time.
    pub slots: Semaphore,
    /// Messages in one answer, and bytes of it.
    pub messages: usize,
    pub bytes: usize,
}

pub const AWAIT_MAX_S: u64 = 3600;
/// Long by default: the await is armed as the LAST call of a turn. A client
/// with the tasks extension gets a task handle back immediately; a client
/// without it holds the call open (Claude Code >= 2.1.212 auto-backgrounds
/// the held call at ~2 minutes into a native background task, freeing the
/// turn — the result then arrives as a task notification). The old 50s
/// default existed only for the hand-rolled transport whose silent holds the
/// 2026-08-03 client aborted at ~60s; that ceiling is retired with it.
pub const AWAIT_DEFAULT_S: u64 = 1800;

// ── Nudge watchdog constants (semantics unchanged from 0.5.0) ───────────────
pub const NUDGE_POLL_S: u64 = 20;
pub const NUDGE_GRACE_S: i64 = 90;
pub const NUDGE_COOLDOWN_S: u64 = 300;
pub const NUDGE_NOAGENT_COOLDOWN_S: u64 = 1200;

// ── Observability ───────────────────────────────────────────────────────────
pub const AUDIT_DEFAULT_ON: bool = true;
pub const ACCESS_DEFAULT_ON: bool = false;
pub const MAX_LOG_BYTES: u64 = 10_000_000;
pub const MAX_BACKUPS: u32 = 1;

// ── Awaiter registry ────────────────────────────────────────────────────────
// Recipients with a live await in this process — in-call holds AND task-backed
// holds both register (the guard lives inside the spawned task future). Each
// hold records its start instant so status can expose hold AGE: a ghost hold
// (client died mid-hold; measured 2026-08-05, survives to full timeout) is
// indistinguishable from live coverage by name alone, but an old hold plus a
// quiet client is the shape to distrust. The nudge watchdog reads this; the
// in-call progress-tick liveness probe (server.rs) bounds ghost lifetime to
// ~90s for token-bearing clients.
fn awaiters() -> &'static Mutex<HashMap<String, Vec<Instant>>> {
    static A: OnceLock<Mutex<HashMap<String, Vec<Instant>>>> = OnceLock::new();
    A.get_or_init(|| Mutex::new(HashMap::new()))
}

/// RAII guard so an await that returns, times out, errors, is cancelled, or
/// panics always deregisters; a leaked entry would silently disable the nudge
/// for that name.
pub struct AwaitGuard {
    agent: String,
    at: Instant,
}
impl AwaitGuard {
    pub fn new(agent: &str) -> Self {
        let at = Instant::now();
        awaiters()
            .lock()
            .unwrap()
            .entry(agent.to_string())
            .or_default()
            .push(at);
        AwaitGuard {
            agent: agent.to_string(),
            at,
        }
    }
}
impl Drop for AwaitGuard {
    fn drop(&mut self) {
        let mut m = awaiters().lock().unwrap();
        if let Some(v) = m.get_mut(&self.agent) {
            if let Some(i) = v.iter().position(|t| *t == self.at) {
                v.remove(i);
            } else {
                v.pop();
            }
            if v.is_empty() {
                m.remove(&self.agent);
            }
        }
    }
}

// ── Last-seen registry (1.5.0) ──────────────────────────────────────────────
// When this daemon last heard from an agent: relay_inbox / relay_consume /
// relay_await by `agent`, relay_send by `sender`. relay_status puts it next
// to each queue so an orphaned queue (a recipient nobody has been since) is
// visible. In-memory on purpose: it resets when the daemon restarts.
fn seen() -> &'static Mutex<HashMap<String, Instant>> {
    static S: OnceLock<Mutex<HashMap<String, Instant>>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Names on other devices in this registry, and names somebody waits for or
/// waited for in the next one. A device can make up as many as it likes.
const MADE_UP_NAMES: usize = 1000;

pub fn mark_seen(agent: &str) {
    let mut seen = seen().lock().unwrap();
    seen.insert(agent.to_string(), Instant::now());
    if !agent.contains('@') {
        return;
    }
    let elsewhere = || seen.iter().filter(|(name, _)| name.contains('@'));
    if elsewhere().count() > MADE_UP_NAMES {
        let oldest = elsewhere().min_by_key(|(_, at)| **at);
        if let Some(name) = oldest.map(|(name, _)| name.clone()) {
            seen.remove(&name);
        }
    }
}

/// Seconds since this daemon last heard from `agent`; None = not since start.
pub fn last_seen_s(agent: &str) -> Option<u64> {
    seen()
        .lock()
        .unwrap()
        .get(agent)
        .map(|t| t.elapsed().as_secs())
}

// ── Task-backed coverage (SEP-2663 holds) ───────────────────────────────────
// A task-backed hold runs SERVER-side: the client session that spawned it can
// die while the task keeps waiting, and a dead session must not suppress the
// nudge for its recipient. Coverage from a task therefore requires liveness:
// the task counts as a listener only while tasks/get polls keep arriving
// (within TASK_POLL_LIVENESS_S of the last one). In-call holds need no such
// check — a dead caller tears the HTTP request down and the guard drops.
pub const TASK_POLL_LIVENESS_S: u64 = 120;

struct TaskCover {
    agent: String,
    last_poll: Instant,
}

fn task_covers() -> &'static Mutex<HashMap<String, TaskCover>> {
    static T: OnceLock<Mutex<HashMap<String, TaskCover>>> = OnceLock::new();
    T.get_or_init(|| Mutex::new(HashMap::new()))
}

/// RAII cover for one task-backed hold; dropped when the task future settles
/// (result, timeout, cancellation, panic), removing the entry.
pub struct TaskCoverGuard(String);
impl TaskCoverGuard {
    pub fn new(task_id: &str, agent: &str) -> Self {
        task_covers().lock().unwrap().insert(
            task_id.to_string(),
            TaskCover {
                agent: agent.to_string(),
                last_poll: Instant::now(),
            },
        );
        TaskCoverGuard(task_id.to_string())
    }
}
impl Drop for TaskCoverGuard {
    fn drop(&mut self) {
        task_covers().lock().unwrap().remove(&self.0);
    }
}

/// Called from the tasks/get handler: a poll proves the client behind the
/// task is still alive and listening.
pub fn touch_task_cover(task_id: &str) {
    if let Some(c) = task_covers().lock().unwrap().get_mut(task_id) {
        c.last_poll = Instant::now();
    }
}

fn task_cover_alive(c: &TaskCover) -> bool {
    c.last_poll.elapsed().as_secs() <= TASK_POLL_LIVENESS_S
}

// ── Live-agent snapshot (the ghost filter) ──────────────────────────────────
// Ghost holds cannot be detected from inside the handler: rmcp neither
// cancels a request future on client disconnect (session resumability) nor
// surfaces notification-send failures (fire-and-forget sink) — both measured
// 2026-08-05 (ghost smokes v1/v2). What the daemon CAN observe is herdr: the
// watchdog publishes the live agent set each tick, and every coverage view
// filters holds whose agent is provably gone. The orphan future itself runs
// to timeout invisibly. A stale or absent snapshot (herdr down, watchdog
// disabled) filters NOTHING — coverage is never dropped on missing evidence.
const LIVE_SNAPSHOT_FRESH_S: u64 = 90;

#[allow(clippy::type_complexity)]
fn live_agents() -> &'static Mutex<Option<(std::collections::HashSet<String>, Instant)>> {
    static L: OnceLock<Mutex<Option<(std::collections::HashSet<String>, Instant)>>> =
        OnceLock::new();
    L.get_or_init(|| Mutex::new(None))
}

// Every name a snapshot has listed since the daemon started. Absence proves
// death only for these: a session herdr has no agent name for never shows up,
// and neither does an agent of another user's herdr.
fn listed_agents() -> &'static Mutex<std::collections::HashSet<String>> {
    static L: OnceLock<Mutex<std::collections::HashSet<String>>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(std::collections::HashSet::new()))
}

/// Publish the watchdog's herdr view. `None` (herdr unreachable) clears the
/// snapshot so filtering stops rather than acting on stale data; the names
/// listed so far are kept.
pub fn set_live_agents(names: Option<std::collections::HashSet<String>>) {
    if let Some(s) = &names {
        listed_agents().lock().unwrap().extend(s.iter().cloned());
    }
    *live_agents().lock().unwrap() = names.map(|s| (s, Instant::now()));
}

/// Some(true): the fresh snapshot lists the name. Some(false): it does not,
/// and an earlier one did. None: no evidence (no fresh snapshot, or a name
/// herdr never listed, or name@device: herdr here cannot know that one).
pub fn agent_is_live(name: &str) -> Option<bool> {
    if name.contains('@') {
        return None;
    }
    let live = live_agents()
        .lock()
        .unwrap()
        .as_ref()
        .filter(|(_, at)| at.elapsed().as_secs() <= LIVE_SNAPSHOT_FRESH_S)
        .map(|(s, _)| s.contains(name))?;
    (live || listed_agents().lock().unwrap().contains(name)).then_some(live)
}

/// Coverage for the nudge and status: a hold or live task cover exists AND
/// the fresh snapshot does not prove the agent dead.
pub fn awaiter_active(agent: &str) -> bool {
    let held = awaiters().lock().unwrap().contains_key(agent)
        || task_covers()
            .lock()
            .unwrap()
            .values()
            .any(|c| c.agent == agent && task_cover_alive(c));
    held && agent_is_live(agent) != Some(false)
}

pub fn awaiting_names() -> Vec<String> {
    let mut v: Vec<String> = awaiters().lock().unwrap().keys().cloned().collect();
    v.extend(
        task_covers()
            .lock()
            .unwrap()
            .values()
            .filter(|c| task_cover_alive(c))
            .map(|c| c.agent.clone()),
    );
    v.retain(|n| agent_is_live(n) != Some(false));
    v.sort();
    v.dedup();
    v
}

/// Per-name hold detail for relay_status: hold count, oldest hold age, and
/// what the live-agent snapshot says (null = unknown, see agent_is_live). Ghosts show
/// here with `agent_live: false` for forensics even though the filtered
/// `awaiting` list excludes them.
pub fn awaiting_detail() -> Vec<Value> {
    let mut out: Vec<Value> = awaiters()
        .lock()
        .unwrap()
        .iter()
        .map(|(agent, holds)| {
            let oldest = holds
                .iter()
                .map(|t| t.elapsed().as_secs())
                .max()
                .unwrap_or(0);
            json!({"agent": agent, "holds": holds.len(), "kind": "hold",
                "oldest_age_s": oldest, "agent_live": agent_is_live(agent)})
        })
        .collect();
    for c in task_covers().lock().unwrap().values() {
        if task_cover_alive(c) {
            out.push(json!({"agent": c.agent, "holds": 1, "kind": "task",
                "oldest_age_s": c.last_poll.elapsed().as_secs(),
                "agent_live": agent_is_live(&c.agent)}));
        }
    }
    out.sort_by(|a, b| a["agent"].as_str().cmp(&b["agent"].as_str()));
    out
}

// ── In-process send notification ────────────────────────────────────────────
// relay_send pings the recipient's Notify so a live awaiter wakes in
// microseconds instead of on its next poll. The 2s poll fallback still covers
// writers that bypass this daemon (sqlite3 CLI, tests).
fn notifiers() -> &'static Mutex<HashMap<String, Arc<tokio::sync::Notify>>> {
    static N: OnceLock<Mutex<HashMap<String, Arc<tokio::sync::Notify>>>> = OnceLock::new();
    N.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn notifier_for(agent: &str) -> Arc<tokio::sync::Notify> {
    let mut all = notifiers().lock().unwrap();
    if all.len() > MADE_UP_NAMES {
        // Whoever waits holds the other one. Handing out takes this lock too.
        all.retain(|_, n| Arc::strong_count(n) > 1);
    }
    all.entry(agent.to_string())
        .or_insert_with(|| Arc::new(tokio::sync::Notify::new()))
        .clone()
}

pub fn notify_recipient(agent: &str) {
    if let Some(n) = notifiers().lock().unwrap().get(agent) {
        n.notify_waiters();
    }
}

pub fn now_iso() -> String {
    fmt_iso(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs(),
    )
}

/// Format an epoch-seconds instant as the second-precision ISO-8601 shape
/// every row in this db uses. Pure so the prune cutoff can reuse it.
pub fn fmt_iso(secs: u64) -> String {
    let days = secs / 86400;
    let (mut y, mut rem) = (1970i64, days as i64);
    loop {
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
        let len = if leap { 366 } else { 365 };
        if rem < len {
            break;
        }
        rem -= len;
        y += 1;
    }
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;
    let ml = [
        31,
        if leap { 29 } else { 28 },
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    let mut m = 0usize;
    while rem >= ml[m] {
        rem -= ml[m];
        m += 1;
    }
    let t = secs % 86400;
    format!(
        "{y:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        m + 1,
        rem + 1,
        t / 3600,
        (t % 3600) / 60,
        t % 60
    )
}

pub fn db_path() -> String {
    if let Ok(p) = std::env::var("ORG_RELAY_DB") {
        return p;
    }
    let root = std::env::var("HERDR_ORG_ROOT").unwrap_or_else(|_| {
        format!(
            "{}/.herdr-org/default",
            std::env::var("HOME").unwrap_or_default()
        )
    });
    format!("{root}/relay.db")
}

/// The file that `db_path` leads to. SQLite puts -wal and -shm next to that one
/// when `db_path` is a link, also a link to a file that is not there yet.
#[cfg(unix)]
fn db_file() -> std::path::PathBuf {
    let mut path = std::path::PathBuf::from(db_path());
    // Links can go round in a circle; the kernel gives up after 32 or 40.
    for _ in 0..40 {
        if let Ok(file) = std::fs::canonicalize(&path) {
            return file;
        }
        let Ok(to) = std::fs::read_link(&path) else {
            break;
        };
        // From the folder of the link, unless it is a whole path.
        path.pop();
        path.push(to);
    }
    path
}
#[cfg(not(unix))]
use db_path as db_file;

/// For a file that only this user may read, from its first moment on.
#[cfg_attr(windows, allow(unused_mut))]
fn private() -> std::fs::OpenOptions {
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options
}

/// The files of this daemon that an older version, or something else, left open
/// to other users: 0600. By path and not through a handle, because closing one on
/// the database drops the locks that SQLite has on it in this process.
#[cfg(unix)]
pub fn make_private() {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let mut files = vec![cfg_path()];
    files.extend(["", "-wal", "-shm"].map(|end| {
        let mut file = db_file().into_os_string();
        file.push(end);
        std::path::PathBuf::from(file)
    }));
    for stream in ["audit", "access", "nudge"] {
        files.push(obs_dir().join(format!("{stream}.jsonl")));
        // Rotation moves the last backup one further.
        files.extend((1..=MAX_BACKUPS + 1).map(|i| obs_dir().join(format!("{stream}.jsonl.{i}"))));
    }
    for path in files {
        let Ok(is) = std::fs::metadata(&path) else {
            continue;
        };
        let ours = is.is_file() && is.uid() == crate::sys::euid();
        if !ours || is.mode() & 0o7777 & !0o600 == 0 {
            continue;
        }
        if let Err(e) = std::fs::set_permissions(&path, PermissionsExt::from_mode(0o600)) {
            eprintln!(
                "org-relay: {} stays readable by others: {e}",
                path.display()
            );
        }
    }
}
#[cfg(not(unix))]
pub fn make_private() {}

pub fn open_db() -> rusqlite::Result<Connection> {
    // SQLite makes a new database as the umask says, and gives -wal and -shm the
    // mode of the database. So a new one is made here. It stays open: see
    // make_private for what closing it would do.
    let file = db_file();
    #[cfg(unix)]
    if let Ok(new) = private().write(true).create_new(true).open(&file) {
        std::mem::forget(new);
    }
    let conn = Connection::open(file)?;
    conn.busy_timeout(Duration::from_secs(5))?;
    // WAL: concurrent readers during a writer (async handlers + watchdog).
    let _ = conn.pragma_update(None, "journal_mode", "WAL");
    init_schema(&conn)?;
    Ok(conn)
}

/// The table, its inbox index, and (1.5.0) a nullable `delivered_at` stamp,
/// added only when missing. A 1.4 daemon sharing the db keeps working: every
/// statement it runs names its columns, so an appended nullable column is
/// invisible to it. Split from open_db so tests can use an in-memory db.
pub fn init_schema(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts TEXT NOT NULL,
            sender TEXT NOT NULL,
            recipient TEXT NOT NULL,
            lane TEXT,
            kind TEXT NOT NULL,
            body TEXT NOT NULL,
            consumed_at TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_inbox ON messages(recipient, consumed_at);",
    )?;
    let has_delivered = conn
        .prepare("SELECT 1 FROM pragma_table_info('messages') WHERE name = 'delivered_at'")?
        .exists([])?;
    if !has_delivered {
        // Two openers can race here; only the loser's "duplicate column" is
        // benign. Anything else is reported, still non-fatal: the bus works
        // without the column, relay_stats just counts no deliveries.
        if let Err(e) = conn.execute_batch("ALTER TABLE messages ADD COLUMN delivered_at TEXT") {
            if !e.to_string().contains("duplicate column") {
                eprintln!("org-relay: adding messages.delivered_at failed (relay_stats will count no deliveries): {e}");
            }
        }
    }
    Ok(())
}

/// relay_inbox. A read by the recipient itself marks it seen and stamps first
/// delivery; `peek` (triage of another agent's queue, e.g. an orphan) does
/// neither, so inspecting a queue never makes it read as alive in
/// relay_status or as delivered in relay_stats.
pub fn inbox_read(
    conn: &Connection,
    agent: &str,
    include_consumed: bool,
    peek: bool,
) -> rusqlite::Result<Vec<Value>> {
    let msgs = inbox(conn, agent, include_consumed)?;
    if !peek {
        mark_read(conn, agent, &msgs);
    }
    Ok(msgs)
}

fn mark_read(conn: &Connection, agent: &str, msgs: &[Value]) {
    mark_seen(agent);
    let fresh: Vec<i64> = msgs
        .iter()
        .filter(|m| m.get("consumed_at").is_some_and(|v| v.is_null()))
        .filter_map(|m| m.get("id").and_then(|v| v.as_i64()))
        .collect();
    let _ = mark_delivered(conn, &fresh);
}

/// relay_inbox for a device: the oldest messages that fit in one answer, and how
/// many are left.
pub fn inbox_page(args: &Value, bounds: &Bounds) -> Result<Value, OpError> {
    let agent = req_str(args, "agent")?;
    let is = |key: &str| args.get(key).and_then(Value::as_bool).unwrap_or(false);
    let (all, peek) = (is("include_consumed"), is("peek"));
    let conn = open_for_op()?;
    let (msgs, left) = page(&conn, &agent, all, 0, bounds)?;
    if !peek {
        mark_read(&conn, &agent, &msgs);
    }
    let mut out = json!({"agent": agent, "count": msgs.len(), "messages": msgs,
        "peek": peek, "remaining": left});
    if left > 0 {
        out["note"] = json!(if all {
            "one answer holds only the oldest; without include_consumed it holds the oldest that are not consumed"
        } else {
            MORE_WAITING
        });
    }
    Ok(out)
}

const MORE_WAITING: &str = "one answer holds only the oldest messages: act on these, relay_consume their ids, then read again for the next";

/// relay_await's optional after_id: absent or null means 0 (any unconsumed
/// message); anything that is not an integer is an error, never a silent 0.
pub fn parse_after_id(args: &Value) -> Result<i64, String> {
    match args.get("after_id") {
        None | Some(Value::Null) => Ok(0),
        Some(v) => v
            .as_i64()
            .map(|n| n.max(0))
            .ok_or_else(|| format!("after_id must be an integer message id, got {v}")),
    }
}

/// Stamp the first hand-over of each row to its recipient (relay_inbox, or a
/// relay_await that wakes with it), for relay_stats' delivered count and
/// send-to-deliver latency. Only rows actually returned are stamped, once.
pub fn mark_delivered(conn: &Connection, ids: &[i64]) -> rusqlite::Result<usize> {
    let now = now_iso();
    let mut n = 0;
    for id in ids {
        n += conn.execute(
            "UPDATE messages SET delivered_at = ?1 WHERE id = ?2 AND delivered_at IS NULL",
            rusqlite::params![now, id],
        )?;
    }
    Ok(n)
}

/// `since` for relay_stats: "" (everything the db retains), an ISO stamp in
/// the db's own shape, or a relative Ns|Nm|Nh|Nd back from now.
pub fn parse_since(s: &str) -> Result<String, String> {
    if s.is_empty() {
        return Ok(String::new());
    }
    let bad =
        || format!("since must be an ISO stamp (2026-10-31T06:00:00Z) or Ns|Nm|Nh|Nd, got {s:?}");
    if !s.is_ascii() {
        return Err(bad());
    }
    let (num, unit) = s.split_at(s.len() - 1);
    let mult: u64 = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        "d" => 86_400,
        _ => 0,
    };
    if mult > 0 {
        if let Ok(n) = num.parse::<u64>() {
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|e| e.to_string())?
                .as_secs();
            return Ok(fmt_iso(now.saturating_sub(n.saturating_mul(mult))));
        }
    }
    if age_ms_since(s).is_some() {
        return Ok(s.to_string());
    }
    Err(bad())
}

/// Median and max of an ascending list of second counts; nulls when empty.
pub fn latency_summary(sorted: &[i64]) -> Value {
    let n = sorted.len();
    if n == 0 {
        return json!({"n": 0, "median": null, "max": null});
    }
    let median = if n % 2 == 1 {
        sorted[n / 2] as f64
    } else {
        (sorted[n / 2 - 1] + sorted[n / 2]) as f64 / 2.0
    };
    json!({"n": n, "median": median, "max": sorted[n - 1]})
}

/// relay_stats: for messages TO `agent` (every recipient when None) stamped
/// at or after `since` ("" = all retained): counts by kind, delivered vs
/// consumed, and send-to-deliver / send-to-consume latency in seconds. The
/// arithmetic is SQL over the stored stamps, so it is exact, not sampled.
pub fn stats(conn: &Connection, agent: Option<&str>, since: &str) -> rusqlite::Result<Value> {
    let mut by_kind = serde_json::Map::new();
    let (mut total, mut delivered, mut consumed) = (0i64, 0i64, 0i64);
    {
        let mut stmt = conn.prepare(
            "SELECT kind, COUNT(*), SUM(delivered_at IS NOT NULL), SUM(consumed_at IS NOT NULL)
             FROM messages WHERE (?1 IS NULL OR recipient = ?1) AND ts >= ?2
             GROUP BY kind ORDER BY kind",
        )?;
        let rows = stmt.query_map(rusqlite::params![agent, since], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, Option<i64>>(2)?.unwrap_or(0),
                r.get::<_, Option<i64>>(3)?.unwrap_or(0),
            ))
        })?;
        for row in rows {
            let (kind, n, d, c) = row?;
            total += n;
            delivered += d;
            consumed += c;
            by_kind.insert(
                kind,
                json!({"sent": n, "delivered": d, "consumed": c, "unconsumed": n - c}),
            );
        }
    }
    let latency = |col: &str| -> rusqlite::Result<Value> {
        let sql = format!(
            "SELECT CAST(strftime('%s', {col}) AS INTEGER) - CAST(strftime('%s', ts) AS INTEGER)
             FROM messages WHERE (?1 IS NULL OR recipient = ?1) AND ts >= ?2 AND {col} IS NOT NULL
             ORDER BY 1"
        );
        let mut stmt = conn.prepare(&sql)?;
        let secs: Vec<i64> = stmt
            .query_map(rusqlite::params![agent, since], |r| r.get::<_, i64>(0))?
            .collect::<rusqlite::Result<Vec<i64>>>()?;
        Ok(latency_summary(&secs))
    };
    let to_deliver = latency("delivered_at")?;
    let to_consume = latency("consumed_at")?;
    Ok(json!({
        "agent": agent,
        "since": if since.is_empty() { Value::Null } else { json!(since) },
        "total": total, "delivered": delivered, "consumed": consumed,
        "unconsumed": total - consumed,
        "by_kind": by_kind,
        "send_to_deliver_s": to_deliver,
        "send_to_consume_s": to_consume,
        "note": "delivered = handed over by relay_inbox or a waking relay_await (stamped from 1.5.0 on); consumed rows older than ORG_RELAY_RETAIN_DAYS (default 7) are pruned, so the window is what the db still holds"
    }))
}

fn row_json(r: &rusqlite::Row) -> rusqlite::Result<Value> {
    Ok(json!({
        "id": r.get::<_, i64>(0)?,
        "ts": r.get::<_, String>(1)?,
        "sender": r.get::<_, String>(2)?,
        "recipient": r.get::<_, String>(3)?,
        "lane": r.get::<_, Option<String>>(4)?,
        "kind": r.get::<_, String>(5)?,
        "body": r.get::<_, String>(6)?,
        "consumed_at": r.get::<_, Option<String>>(7)?,
    }))
}

pub fn inbox(
    conn: &Connection,
    agent: &str,
    include_consumed: bool,
) -> rusqlite::Result<Vec<Value>> {
    let sql = if include_consumed {
        "SELECT id, ts, sender, recipient, lane, kind, body, consumed_at FROM messages
         WHERE recipient = ?1 ORDER BY id"
    } else {
        "SELECT id, ts, sender, recipient, lane, kind, body, consumed_at FROM messages
         WHERE recipient = ?1 AND consumed_at IS NULL ORDER BY id"
    };
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map([agent], row_json)?;
    rows.collect()
}

/// The oldest messages for `agent` with an id above `after_id`, as many as fit
/// but at least one, and how many there are after those.
fn page(
    conn: &Connection,
    agent: &str,
    all: bool,
    after_id: i64,
    bounds: &Bounds,
) -> rusqlite::Result<(Vec<Value>, usize)> {
    // The ids come out of the index. Sorting whole rows would read every body.
    let which = if all { "" } else { "AND consumed_at IS NULL" };
    let ids: Vec<i64> = conn
        .prepare(&format!(
            "SELECT id FROM messages WHERE recipient = ?1 AND id > ?2 {which} ORDER BY id"
        ))?
        .query_map(rusqlite::params![agent, after_id], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut row = conn.prepare(
        "SELECT id, ts, sender, recipient, lane, kind, body, consumed_at FROM messages
         WHERE id = ?1",
    )?;
    let (mut msgs, mut bytes) = (Vec::new(), 0);
    for id in ids.iter().take(bounds.messages) {
        let msg = row.query_row([id], row_json)?;
        // The answer holds it twice: as JSON, and as text with that JSON in it.
        let json = msg.to_string();
        bytes += json.len() + Value::from(json).to_string().len();
        if bytes > bounds.bytes && !msgs.is_empty() {
            break;
        }
        msgs.push(msg);
    }
    let left = ids.len() - msgs.len();
    Ok((msgs, left))
}

pub fn req_str(args: &Value, key: &str) -> Result<String, String> {
    args.get(key)
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("missing required string argument: {key}"))
}

// ── Retention ───────────────────────────────────────────────────────────────
// Consumed rows are history, not state: the audit stream already carries the
// lifecycle, so the queue only needs them long enough for forensics. ISO
// second-precision strings compare lexicographically in timestamp order, so
// the cutoff is a plain string comparison.
pub fn prune_consumed(retain_days: u64) -> Result<usize, String> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|e| e.to_string())?
        .as_secs();
    let cutoff = fmt_iso(now.saturating_sub(retain_days.saturating_mul(86_400)));
    let conn = open_db().map_err(|e| e.to_string())?;
    conn.execute(
        "DELETE FROM messages WHERE consumed_at IS NOT NULL AND consumed_at < ?1",
        rusqlite::params![cutoff],
    )
    .map_err(|e| e.to_string())
}

// ── Observability streams ───────────────────────────────────────────────────

pub fn obs_dir() -> std::path::PathBuf {
    std::path::Path::new(&db_path())
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| std::path::PathBuf::from("."))
}

fn cfg_path() -> std::path::PathBuf {
    obs_dir().join("relay-observability.json")
}

pub fn cfg_path_string() -> String {
    cfg_path().to_string_lossy().into_owned()
}

/// Effective on/off for a stream. Precedence: env override, then the config
/// file a runtime toggle writes, then the compiled default.
pub fn stream_enabled(stream: &str) -> bool {
    let env_key = format!("ORG_RELAY_{}", stream.to_uppercase());
    if let Ok(v) = std::env::var(&env_key) {
        let v = v.trim().to_ascii_lowercase();
        return matches!(v.as_str(), "1" | "on" | "true" | "yes");
    }
    if let Ok(txt) = std::fs::read_to_string(cfg_path()) {
        if let Ok(cfg) = serde_json::from_str::<Value>(&txt) {
            if let Some(b) = cfg.get(stream).and_then(|v| v.as_bool()) {
                return b;
            }
        }
    }
    match stream {
        "audit" => AUDIT_DEFAULT_ON,
        "access" => ACCESS_DEFAULT_ON,
        // Cheap, bounded, and the only record of turn-starter activity: ON.
        "nudge" => true,
        _ => false,
    }
}

pub fn set_stream(stream: &str, enabled: bool) -> Result<(), String> {
    let p = cfg_path();
    let mut cfg: Value = std::fs::read_to_string(&p)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
        .unwrap_or_else(|| json!({}));
    cfg[stream] = json!(enabled);
    if let Some(d) = p.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    use std::io::Write;
    let file = private().write(true).create(true).truncate(true).open(&p);
    file.and_then(|mut f| f.write_all(cfg.to_string().as_bytes()))
        .map_err(|e| e.to_string())
}

/// Append one JSONL record, rotating at MAX_LOG_BYTES. Never fails a tool
/// call: observability that can break the bus is worse than no observability.
pub fn log_event(stream: &str, mut ev: Value) {
    if !stream_enabled(stream) {
        return;
    }
    let path = obs_dir().join(format!("{stream}.jsonl"));
    if let Ok(md) = std::fs::metadata(&path) {
        if md.len() >= MAX_LOG_BYTES {
            for i in (1..=MAX_BACKUPS).rev() {
                let _ = std::fs::rename(
                    obs_dir().join(format!("{stream}.jsonl.{i}")),
                    obs_dir().join(format!("{stream}.jsonl.{}", i + 1)),
                );
            }
            let _ = std::fs::rename(&path, obs_dir().join(format!("{stream}.jsonl.1")));
        }
    }
    if let Some(o) = ev.as_object_mut() {
        o.insert("ts".into(), json!(now_iso()));
    }
    if let Some(d) = path.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    use std::io::Write;
    if let Ok(mut f) = private().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{ev}");
    }
}

pub fn tail_stream(stream: &str, limit: usize) -> Vec<Value> {
    let path = obs_dir().join(format!("{stream}.jsonl"));
    let txt = std::fs::read_to_string(path).unwrap_or_default();
    let lines: Vec<&str> = txt.lines().filter(|l| !l.trim().is_empty()).collect();
    lines
        .iter()
        .rev()
        .take(limit)
        .rev()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .collect()
}

/// Milliseconds since an ISO-8601 second-precision stamp this server wrote.
pub fn age_ms_since(ts: &str) -> Option<i64> {
    let p: Vec<&str> = ts.trim_end_matches('Z').split(['-', 'T', ':']).collect();
    if p.len() < 6 {
        return None;
    }
    let n = |i: usize| p[i].parse::<i64>().ok();
    let (y, mo, d, h, mi, s) = (n(0)?, n(1)?, n(2)?, n(3)?, n(4)?, n(5)?);
    // days-from-civil (Howard Hinnant's algorithm), valid for any Gregorian date.
    let yy = if mo <= 2 { y - 1 } else { y };
    let era = if yy >= 0 { yy } else { yy - 399 } / 400;
    let yoe = yy - era * 400;
    let mp = (mo + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let then = days * 86400 + h * 3600 + mi * 60 + s;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs() as i64;
    Some((now - then) * 1000)
}

/// Why an operation did not happen. The local listener shows either text as it
/// is. A device sees only Refused: Internal can name paths on this machine.
#[derive(Debug)]
pub enum OpError {
    Refused(String),
    Internal(String),
}

impl std::fmt::Display for OpError {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let (OpError::Refused(text) | OpError::Internal(text)) = self;
        f.write_str(text)
    }
}

impl From<String> for OpError {
    fn from(text: String) -> Self {
        OpError::Refused(text)
    }
}

impl From<&str> for OpError {
    fn from(text: &str) -> Self {
        OpError::Refused(text.into())
    }
}

impl From<rusqlite::Error> for OpError {
    fn from(e: rusqlite::Error) -> Self {
        OpError::Internal(e.to_string())
    }
}

/// What the db holds of the senders whose name ends in `suffix`.
pub struct Held {
    /// Messages that nobody has consumed yet, and bytes in their bodies.
    pub unconsumed: usize,
    pub unconsumed_bytes: usize,
    /// Bytes of all of them, consumed or not, about as the file has them: a page
    /// more than its text for each message, for its row, its place in the index
    /// and what stays empty behind it.
    pub bytes: usize,
}

/// What messages take in the database. octet_length does not read the text.
const HELD_BYTES: &str = "COALESCE(SUM(4096 + octet_length(body) + octet_length(sender)
    + octet_length(recipient) + octet_length(kind) + COALESCE(octet_length(lane), 0)), 0)";

pub fn held_from(suffix: &str) -> Result<Held, OpError> {
    let sql = format!(
        "SELECT COUNT(*) FILTER (WHERE consumed_at IS NULL),
            COALESCE(SUM(octet_length(body)) FILTER (WHERE consumed_at IS NULL), 0),
            {HELD_BYTES}
         FROM messages WHERE substr(sender, -length(?1)) = ?1"
    );
    let row = |r: &rusqlite::Row| {
        Ok(Held {
            unconsumed: r.get(0)?,
            unconsumed_bytes: r.get(1)?,
            bytes: r.get(2)?,
        })
    };
    Ok(open_for_op()?.query_row(&sql, [suffix], row)?)
}

/// Who has the most of what held_from counts for these senders, and how much:
/// of the unconsumed messages their number, or the bytes of their bodies, and
/// of all messages what they take.
pub enum Most {
    Unconsumed,
    UnconsumedBytes,
    Bytes,
}

pub fn most_from(suffix: &str, most: Most) -> Result<(String, usize), OpError> {
    let (sum, which) = match most {
        Most::Unconsumed => ("COUNT(*)", "AND consumed_at IS NULL"),
        Most::UnconsumedBytes => ("SUM(octet_length(body))", "AND consumed_at IS NULL"),
        Most::Bytes => (HELD_BYTES, ""),
    };
    let sql = format!(
        "SELECT recipient, {sum} FROM messages
         WHERE substr(sender, -length(?1)) = ?1 {which}
         GROUP BY recipient ORDER BY 2 DESC LIMIT 1"
    );
    let row = |r: &rusqlite::Row| Ok((r.get(0)?, r.get(1)?));
    Ok(open_for_op()?.query_row(&sql, [suffix], row)?)
}

fn open_for_op() -> Result<Connection, OpError> {
    open_db().map_err(|e| OpError::Internal(format!("db open failed: {e}")))
}

// ── Synchronous tool operations (everything except the await) ───────────────
// Called from server.rs via spawn_blocking; Ok(payload) or Err(why).

/// What relay_send hands back: the durable id plus whether the recipient
/// held live await coverage when the row committed (`live`: `awaiter_active`
/// sampled BEFORE `notify_recipient`, so a hold that is already waking still
/// counts). `false` means this enqueue woke nobody — the sender follows it
/// with ONE native ping carrying a pointer; `true` means the awaiter wakes
/// in-process and a ping would only cost the recipient a second turn
/// (marketplace#1).
pub fn send_result(id: i64, to: &str, live: bool) -> Value {
    json!({"id": id, "queued_for": to, "live_await": live})
}

pub fn op_sync(name: &str, args: &Value) -> Result<Value, OpError> {
    let conn = open_for_op()?;
    match name {
        "relay_send" => {
            let sender = req_str(args, "sender")?;
            let to = req_str(args, "to")?;
            let kind = req_str(args, "kind")?;
            let body = req_str(args, "body")?;
            let lane = args
                .get("lane")
                .and_then(|v| v.as_str())
                .map(str::to_string);
            conn.execute(
                "INSERT INTO messages (ts, sender, recipient, lane, kind, body) VALUES (?1,?2,?3,?4,?5,?6)",
                rusqlite::params![now_iso(), sender, to, lane, kind, body],
            )?;
            let id = conn.last_insert_rowid();
            mark_seen(&sender);
            log_event(
                "audit",
                json!({"event":"send","id":id,"sender":sender,"recipient":to,
                "lane":lane,"kind":kind,"body_bytes":body.len()}),
            );
            let live = awaiter_active(&to);
            notify_recipient(&to);
            Ok(send_result(id, &to, live))
        }
        "relay_inbox" => {
            let agent = req_str(args, "agent")?;
            let all = args
                .get("include_consumed")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let peek = args.get("peek").and_then(|v| v.as_bool()).unwrap_or(false);
            let msgs = inbox_read(&conn, &agent, all, peek)?;
            Ok(json!({"agent": agent, "count": msgs.len(), "messages": msgs, "peek": peek}))
        }
        "relay_consume" => {
            let agent = req_str(args, "agent")?;
            mark_seen(&agent);
            let ids: Vec<i64> = args
                .get("ids")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|v| v.as_i64()).collect())
                .unwrap_or_default();
            if ids.is_empty() {
                return Err("ids must be a non-empty array of message ids".into());
            }
            let mut n = 0usize;
            for id in &ids {
                n += conn
                    .execute(
                        "UPDATE messages SET consumed_at = ?1 WHERE id = ?2 AND recipient = ?3 AND consumed_at IS NULL",
                        rusqlite::params![now_iso(), id, agent],
                    )?;
            }
            // Of a name on another device only the first ids: with 1000 in a line
            // its calls would soon push everybody's history out of the log.
            let listed = if agent.contains('@') { 20 } else { ids.len() };
            log_event(
                "audit",
                json!({"event":"consume","agent":agent,"ids":ids.iter().take(listed).collect::<Vec<_>>(),
                "consumed":n,"requested":ids.len()}),
            );
            Ok(json!({"consumed": n, "of": ids.len()}))
        }
        "relay_status" => {
            // Per queue: how old its oldest unconsumed message is, whether the
            // recipient is covered right now, whether herdr lists it, and when
            // this daemon last heard from it. An old queue with no coverage,
            // agent_live not true and no recent sighting is the orphan shape (a
            // peer org's agent, a reaped lane): purge it with relay-ctl purge,
            // never automatically.
            let mut stmt = conn
                .prepare(
                    "SELECT recipient, COUNT(*), MIN(ts) FROM messages WHERE consumed_at IS NULL GROUP BY recipient",
                )?;
            let rows: Vec<Value> = stmt
                .query_map([], |r| {
                    let recipient: String = r.get(0)?;
                    let unconsumed: i64 = r.get(1)?;
                    let oldest: String = r.get(2)?;
                    let oldest_age_s = age_ms_since(&oldest).map(|ms| ms / 1000);
                    let awaiting = awaiter_active(&recipient);
                    let agent_live = agent_is_live(&recipient);
                    let seen_s = last_seen_s(&recipient);
                    Ok(json!({"recipient": recipient, "unconsumed": unconsumed,
                        "oldest_ts": oldest, "oldest_age_s": oldest_age_s,
                        "awaiting": awaiting, "agent_live": agent_live,
                        "last_seen_s": seen_s}))
                })?
                .filter_map(Result::ok)
                .collect();
            Ok(
                json!({"db": db_path(), "queues": rows, "awaiting": awaiting_names(),
                      "awaiting_detail": awaiting_detail(),
                      "build": crate::build_info(),
                      "nudge": crate::nudge::nudge_status()}),
            )
        }
        "relay_stats" => {
            let agent = args
                .get("agent")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let since = parse_since(
                args.get("since")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .unwrap_or(""),
            )?;
            Ok(stats(&conn, agent.as_deref(), &since)?)
        }
        "relay_audit_tail" => {
            let stream = args
                .get("stream")
                .and_then(|v| v.as_str())
                .unwrap_or("audit")
                .to_string();
            if stream != "audit" && stream != "access" && stream != "nudge" {
                return Err("stream must be \"audit\", \"access\", or \"nudge\"".into());
            }
            let limit = args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(50)
                .clamp(1, 1000) as usize;
            let ev = tail_stream(&stream, limit);
            Ok(json!({"stream": stream, "enabled": stream_enabled(&stream),
                      "count": ev.len(), "events": ev}))
        }
        "relay_observability_set" => {
            let stream = req_str(args, "stream")?;
            if stream != "audit" && stream != "access" && stream != "nudge" {
                return Err("stream must be \"audit\", \"access\", or \"nudge\"".into());
            }
            let enabled = args
                .get("enabled")
                .and_then(|v| v.as_bool())
                .ok_or("enabled must be a boolean")?;
            set_stream(&stream, enabled).map_err(OpError::Internal)?;
            Ok(json!({"stream": stream, "enabled": stream_enabled(&stream),
                      "config": cfg_path_string(),
                      "note": "an ORG_RELAY_<STREAM> env var, if set, overrides this file"}))
        }
        "relay_observability_status" => {
            let f = |s: &str| {
                json!({"enabled": stream_enabled(s),
                "path": obs_dir().join(format!("{s}.jsonl")).to_string_lossy(),
                "bytes": std::fs::metadata(obs_dir().join(format!("{s}.jsonl"))).map(|m| m.len()).unwrap_or(0)})
            };
            Ok(
                json!({"audit": f("audit"), "access": f("access"), "nudge": f("nudge"),
                      "config": cfg_path_string(),
                      "max_log_bytes": MAX_LOG_BYTES, "max_backups": MAX_BACKUPS}),
            )
        }
        other => Err(format!("unknown tool: {other}").into()),
    }
}

/// DEFER WITHOUT CONSUMING (1.5.0): a caller that must not act on queued
/// messages yet (a verify job still running) passes `after_id` = the highest
/// id it has already seen; the await then wakes only for newer ids, and the
/// deferred rows stay unconsumed, visible to relay_inbox, and protected by
/// consume-after-acting. Returns the newer rows and how many were held back.
pub fn filter_after(msgs: Vec<Value>, after_id: i64) -> (Vec<Value>, usize) {
    let total = msgs.len();
    let kept: Vec<Value> = msgs
        .into_iter()
        .filter(|m| m.get("id").and_then(|v| v.as_i64()).unwrap_or(0) > after_id)
        .collect();
    let deferred = total - kept.len();
    (kept, deferred)
}

/// The await: hold until a message lands for `agent`, a timeout passes, or the
/// caller goes away. Runs as an in-call hold (`direct_cover: true` — the
/// AwaitGuard held here registers coverage) or as the future backing a task
/// (`direct_cover: false` — the caller holds a TaskCoverGuard keyed by task
/// id, so coverage tracks tasks/get poll liveness instead of this future's
/// mere existence). Only ids above `after_id` (default 0: all) wake it. With
/// `bounds`, each look at the database takes one of the slots, and the answer is
/// one page.
pub async fn op_await(
    args: &Value,
    direct_cover: bool,
    bounds: Option<&'static Bounds>,
) -> Result<Value, OpError> {
    let agent = req_str(args, "agent")?;
    let timeout_s = args
        .get("timeout_s")
        .and_then(|v| v.as_u64())
        .unwrap_or(AWAIT_DEFAULT_S)
        .clamp(1, AWAIT_MAX_S);
    let after_id = parse_after_id(args)?;
    let _guard = direct_cover.then(|| AwaitGuard::new(&agent));
    mark_seen(&agent);
    log_event(
        "audit",
        json!({"event":"await_start","agent":agent,"timeout_s":timeout_s,
        "after_id":after_id, "mode": if direct_cover { "hold" } else { "task" }}),
    );
    let notify = notifier_for(&agent);
    let started = Instant::now();
    let deadline = started + Duration::from_secs(timeout_s);
    loop {
        // Arm the listener BEFORE the poll so a send landing between the poll
        // and the select cannot be missed (notified() buffers one permit).
        let notified = notify.notified();
        let a = agent.clone();
        let slot = match bounds {
            Some(bounds) => Some(bounds.slots.acquire().await.expect("never closed")),
            None => None,
        };
        type Polled = (Vec<Value>, usize, Option<usize>);
        let polled = tokio::task::spawn_blocking(move || -> Result<Polled, OpError> {
            let _slot = slot;
            let c = open_for_op()?;
            let (kept, deferred, left) = match bounds {
                Some(bounds) => {
                    let (kept, left) = page(&c, &a, false, after_id, bounds)?;
                    let sql = "SELECT COUNT(*) FROM messages
                             WHERE recipient = ?1 AND consumed_at IS NULL AND id <= ?2";
                    let seen = (&a, after_id);
                    (kept, c.query_row(sql, seen, |r| r.get(0))?, Some(left))
                }
                None => {
                    let (kept, deferred) = filter_after(inbox(&c, &a, false)?, after_id);
                    (kept, deferred, None)
                }
            };
            let ids: Vec<i64> = kept
                .iter()
                .filter_map(|m| m.get("id").and_then(|v| v.as_i64()))
                .collect();
            let _ = mark_delivered(&c, &ids);
            Ok((kept, deferred, left))
        })
        .await
        .map_err(|e| OpError::Internal(format!("await poll task failed: {e}")))??;
        let (msgs, deferred, left) = polled;
        if !msgs.is_empty() {
            // Wake LATENCY: how long this agent was covered, and how old the
            // oldest delivered message was.
            let oldest_age = msgs
                .first()
                .and_then(|m| m.get("ts"))
                .and_then(|v| v.as_str())
                .and_then(age_ms_since);
            log_event(
                "audit",
                json!({"event":"await_wake","agent":agent,
                "waited_ms":started.elapsed().as_millis() as u64,
                "count":msgs.len(),
                "ids": msgs.iter().filter_map(|m| m.get("id").cloned()).collect::<Vec<_>>(),
                "oldest_msg_age_ms": oldest_age, "after_id": after_id, "deferred": deferred}),
            );
            let mut out = json!({
                "agent": agent, "count": msgs.len(), "messages": msgs,
                "after_id": after_id, "deferred": deferred,
                "note": "messages are NOT auto-consumed; act, then relay_consume the ids"
            });
            if let Some(left) = left {
                out["remaining"] = json!(left);
                if left > 0 {
                    out["note"] = json!(MORE_WAITING);
                }
            }
            return Ok(out);
        }
        let now = Instant::now();
        if now >= deadline {
            log_event(
                "audit",
                json!({"event":"await_timeout","agent":agent,
                "waited_ms":started.elapsed().as_millis() as u64,"timeout_s":timeout_s}),
            );
            return Ok(json!({"agent": agent, "count": 0, "messages": [],
                "timed_out": true, "retry": true, "after_id": after_id, "deferred": deferred,
                "note": "no messages within timeout_s; re-arm one long relay_await as the last call of this turn"}));
        }
        let poll_in = std::cmp::min(deadline - now, Duration::from_secs(2));
        tokio::select! {
            _ = notified => {}
            _ = tokio::time::sleep(poll_in) => {}
        }
    }
}

/// Shared serialization lock for tests that touch the process-global
/// live-agent snapshot. A fresh `Some(...)` snapshot makes every name outside
/// it read as dead (LIVE_SNAPSHOT_FRESH_S = 90s), so any test reading
/// `awaiter_active` must hold this while a snapshot-setting test runs, or it
/// flakes on the interleave. Crate-visible so nudge.rs tests share the one lock.
#[cfg(test)]
pub(crate) fn snapshot_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn await_guard_registers_and_clears() {
        let _serial = snapshot_lock().lock().unwrap();
        set_live_agents(None);
        assert!(!awaiter_active("guard-test"));
        {
            let _g = AwaitGuard::new("guard-test");
            assert!(awaiter_active("guard-test"));
            {
                let _h = AwaitGuard::new("guard-test");
            }
            assert!(awaiter_active("guard-test"));
        }
        assert!(!awaiter_active("guard-test"));
    }

    #[test]
    fn task_cover_tracks_poll_liveness() {
        let _serial = snapshot_lock().lock().unwrap();
        set_live_agents(None);
        assert!(!awaiter_active("task-agent"));
        {
            let _c = TaskCoverGuard::new("task-1", "task-agent");
            assert!(awaiter_active("task-agent"), "fresh task cover counts");
            assert!(awaiting_names().contains(&"task-agent".to_string()));
            touch_task_cover("task-1");
            assert!(awaiter_active("task-agent"), "touched cover still counts");
        }
        assert!(!awaiter_active("task-agent"), "dropped cover deregisters");
    }

    // (snapshot_lock is defined at module scope above so nudge.rs tests,
    // which also read the live-agent snapshot, can share the same lock.)

    fn publish_names(names: &[&str]) {
        set_live_agents(Some(names.iter().map(|n| n.to_string()).collect()));
    }

    #[test]
    fn ghost_filter_drops_dead_names_and_never_filters_without_evidence() {
        let _serial = snapshot_lock().lock().unwrap();
        let _g = AwaitGuard::new("ghost-filter-probe");
        // Listed once, so a later snapshot without it means dead.
        publish_names(&["ghost-filter-probe"]);
        // No snapshot: no evidence, coverage stands.
        set_live_agents(None);
        assert!(
            awaiter_active("ghost-filter-probe"),
            "no snapshot must not filter"
        );
        assert!(awaiting_names().contains(&"ghost-filter-probe".to_string()));
        // Fresh snapshot without the name: provably dead, filtered everywhere.
        let mut s = std::collections::HashSet::new();
        s.insert("someone-else".to_string());
        set_live_agents(Some(s));
        assert!(
            !awaiter_active("ghost-filter-probe"),
            "dead name must not count as coverage"
        );
        assert!(!awaiting_names().contains(&"ghost-filter-probe".to_string()));
        let detail = awaiting_detail();
        let row = detail
            .iter()
            .find(|r| r["agent"] == "ghost-filter-probe")
            .expect("detail keeps the ghost for forensics");
        assert_eq!(row["agent_live"], false);
        // Fresh snapshot WITH the name: coverage restored.
        let mut s = std::collections::HashSet::new();
        s.insert("ghost-filter-probe".to_string());
        set_live_agents(Some(s));
        assert!(awaiter_active("ghost-filter-probe"));
        // Clear so parallel tests never see a filtering snapshot.
        set_live_agents(None);
    }

    #[test]
    fn never_listed_name_is_unknown_not_dead() {
        let _serial = snapshot_lock().lock().unwrap();
        let _g = AwaitGuard::new("never-listed-probe");
        publish_names(&["someone-else"]);
        let live = awaiter_active("never-listed-probe");
        assert!(live, "a name herdr never listed is not proven dead");
        assert!(awaiting_names().contains(&"never-listed-probe".to_string()));
        let sent = send_result(11, "never-listed-probe", live);
        assert_eq!(sent["live_await"], true);
        let detail = awaiting_detail();
        let row = detail
            .iter()
            .find(|r| r["agent"] == "never-listed-probe")
            .expect("detail lists the hold");
        assert!(row["agent_live"].is_null(), "unknown reads as null");
        set_live_agents(None);
    }

    #[test]
    fn a_name_on_another_device_is_unknown_whatever_herdr_says() {
        let _serial = snapshot_lock().lock().unwrap();
        publish_names(&["i52-orch@laptop"]);
        assert_eq!(agent_is_live("i52-orch@laptop"), None);
        publish_names(&["i52-other"]);
        assert_eq!(agent_is_live("i52-orch@laptop"), None);
        let _g = AwaitGuard::new("i52-orch@laptop");
        assert!(awaiter_active("i52-orch@laptop"));
        set_live_agents(None);
    }

    #[test]
    fn listed_name_is_still_known_after_a_snapshot_gap() {
        let _serial = snapshot_lock().lock().unwrap();
        publish_names(&["gap-probe"]);
        set_live_agents(None);
        assert_eq!(agent_is_live("gap-probe"), None, "no snapshot, no verdict");
        publish_names(&["someone-else"]);
        assert_eq!(agent_is_live("gap-probe"), Some(false));
        set_live_agents(None);
    }

    #[test]
    fn peek_reads_leave_no_seen_and_no_delivery_stamp() {
        let c = Connection::open_in_memory().unwrap();
        init_schema(&c).unwrap();
        c.execute_batch("INSERT INTO messages (ts, sender, recipient, kind, body) VALUES ('2026-10-31T10:00:00Z','peer','peek-orphan','doorbell','x');")
            .unwrap();
        let delivered = |c: &Connection| -> Option<String> {
            c.query_row("SELECT delivered_at FROM messages WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap()
        };
        assert_eq!(inbox_read(&c, "peek-orphan", false, true).unwrap().len(), 1);
        assert_eq!(last_seen_s("peek-orphan"), None, "a peek is not a sighting");
        assert_eq!(delivered(&c), None, "a peek is not a delivery");
        assert_eq!(
            inbox_read(&c, "peek-orphan", false, false).unwrap().len(),
            1
        );
        assert!(last_seen_s("peek-orphan").is_some());
        assert!(delivered(&c).is_some());
    }

    #[test]
    fn parse_after_id_defaults_and_rejects_non_integers() {
        assert_eq!(parse_after_id(&json!({})).unwrap(), 0);
        assert_eq!(parse_after_id(&json!({"after_id": null})).unwrap(), 0);
        assert_eq!(parse_after_id(&json!({"after_id": 41})).unwrap(), 41);
        assert_eq!(parse_after_id(&json!({"after_id": -3})).unwrap(), 0);
        assert!(parse_after_id(&json!({"after_id": "41"})).is_err());
        assert!(parse_after_id(&json!({"after_id": 4.5})).is_err());
    }

    #[test]
    fn init_schema_adds_delivered_at_once_and_is_idempotent() {
        let c = Connection::open_in_memory().unwrap();
        init_schema(&c).unwrap();
        init_schema(&c).unwrap();
        let cols: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('messages') WHERE name = 'delivered_at'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cols, 1);
    }

    #[test]
    fn mark_delivered_stamps_each_row_once() {
        let c = Connection::open_in_memory().unwrap();
        init_schema(&c).unwrap();
        c.execute_batch("INSERT INTO messages (ts, sender, recipient, kind, body) VALUES ('2026-10-31T10:00:00Z','w','orch','doorbell','a');")
            .unwrap();
        assert_eq!(mark_delivered(&c, &[1]).unwrap(), 1);
        assert_eq!(
            mark_delivered(&c, &[1]).unwrap(),
            0,
            "the first hand-over is the stamp"
        );
    }

    #[test]
    fn stats_counts_kinds_delivery_and_latency() {
        let c = Connection::open_in_memory().unwrap();
        init_schema(&c).unwrap();
        c.execute_batch(
            "INSERT INTO messages (ts, sender, recipient, kind, body, delivered_at, consumed_at) VALUES
             ('2026-10-31T10:00:00Z','w','orch','doorbell','a','2026-10-31T10:00:10Z','2026-10-31T10:01:00Z'),
             ('2026-10-31T10:00:00Z','w','orch','doorbell','b','2026-10-31T10:00:30Z',NULL),
             ('2026-10-31T10:00:00Z','j','orch','job','c',NULL,NULL),
             ('2026-10-31T10:00:00Z','w','other','doorbell','d','2026-10-31T10:00:05Z','2026-10-31T10:00:20Z');",
        )
        .unwrap();
        let s = stats(&c, Some("orch"), "").unwrap();
        assert_eq!(s["total"], 3);
        assert_eq!(s["delivered"], 2);
        assert_eq!(s["consumed"], 1);
        assert_eq!(s["unconsumed"], 2);
        assert_eq!(s["by_kind"]["doorbell"]["sent"], 2);
        assert_eq!(s["by_kind"]["job"]["unconsumed"], 1);
        assert_eq!(s["send_to_deliver_s"]["n"], 2);
        assert_eq!(s["send_to_deliver_s"]["median"], 20.0);
        assert_eq!(s["send_to_deliver_s"]["max"], 30);
        assert_eq!(s["send_to_consume_s"]["max"], 60);
        assert_eq!(stats(&c, None, "").unwrap()["total"], 4);
        assert_eq!(stats(&c, None, "2026-11-01T00:00:00Z").unwrap()["total"], 0);
        assert_eq!(
            stats(&c, Some("nobody"), "").unwrap()["send_to_consume_s"]["median"],
            Value::Null
        );
    }

    #[test]
    fn latency_summary_median_odd_even_empty() {
        assert_eq!(latency_summary(&[1, 5, 9])["median"], 5.0);
        assert_eq!(latency_summary(&[1, 3])["median"], 2.0);
        assert_eq!(latency_summary(&[])["n"], 0);
    }

    #[test]
    fn parse_since_accepts_iso_and_relative_and_rejects_the_rest() {
        assert_eq!(parse_since("").unwrap(), "");
        assert_eq!(
            parse_since("2026-10-31T06:00:00Z").unwrap(),
            "2026-10-31T06:00:00Z"
        );
        let rel = parse_since("2h").unwrap();
        assert_eq!(rel.len(), 20, "an ISO stamp in the db's shape: {rel}");
        assert!(parse_since("bogus").is_err());
        assert!(
            parse_since("5\u{e9}").is_err(),
            "non-ascii never panics on split_at"
        );
        assert!(parse_since("2026-10-31").is_err());
    }

    #[test]
    fn last_seen_records_and_unknown_is_none() {
        assert_eq!(
            last_seen_s("seen-never-probe"),
            None,
            "not seen since start"
        );
        mark_seen("seen-probe");
        assert!(last_seen_s("seen-probe").is_some_and(|s| s <= 1));
    }

    #[test]
    fn made_up_names_do_not_pile_up() {
        mark_seen("cap-probe-here");
        for n in 0..=MADE_UP_NAMES {
            mark_seen(&format!("cap-probe-{n}@laptop"));
        }
        assert_eq!(last_seen_s("cap-probe-0@laptop"), None, "the oldest");
        assert!(last_seen_s("cap-probe-1@laptop").is_some());
        assert!(last_seen_s("cap-probe-here").is_some(), "a name here stays");

        let waiting = notifier_for("cap-probe-waiting");
        for n in 0..3 * MADE_UP_NAMES {
            notifier_for(&format!("cap-probe-{n}"));
        }
        assert!(notifiers().lock().unwrap().len() <= MADE_UP_NAMES + 1);
        assert!(Arc::ptr_eq(&waiting, &notifier_for("cap-probe-waiting")));
    }

    #[test]
    fn filter_after_keeps_only_ids_above_after_id() {
        let msgs = vec![json!({"id": 3}), json!({"id": 5}), json!({"id": 9})];
        let (kept, deferred) = filter_after(msgs.clone(), 5);
        assert_eq!(deferred, 2, "ids 3 and 5 are held back, not consumed");
        assert_eq!(kept, vec![json!({"id": 9})]);
        let (all, none) = filter_after(msgs, 0);
        assert_eq!((all.len(), none), (3, 0), "after_id 0 is the 1.4 behaviour");
    }

    #[test]
    fn send_result_reports_live_coverage() {
        let _serial = snapshot_lock().lock().unwrap();
        // Listed once, so a later snapshot without it means dead.
        publish_names(&["send-probe"]);
        set_live_agents(None);
        let cold = send_result(7, "send-probe", awaiter_active("send-probe"));
        assert_eq!(cold["id"], 7);
        assert_eq!(cold["queued_for"], "send-probe");
        assert_eq!(cold["live_await"], false, "no hold: the sender must ping");
        let _g = AwaitGuard::new("send-probe");
        assert_eq!(
            send_result(8, "send-probe", awaiter_active("send-probe"))["live_await"],
            true,
            "a hold: no ping needed"
        );
        let _t = TaskCoverGuard::new("task-probe", "task-probe");
        assert_eq!(
            send_result(9, "task-probe", awaiter_active("task-probe"))["live_await"],
            true,
            "a polled task cover counts as coverage"
        );
        set_live_agents(Some(["someone-else".to_string()].into_iter().collect()));
        assert_eq!(
            send_result(10, "send-probe", awaiter_active("send-probe"))["live_await"],
            false,
            "a hold whose agent the live snapshot proves dead is no coverage"
        );
        set_live_agents(None);
    }
}
