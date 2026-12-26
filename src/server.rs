//! The rmcp server surface: per-session `RelayServer` (guide gate state),
//! ServerHandler impl (instructions, relay://guide resource, tool dispatch),
//! and SEP-2663 task wiring. Transport is rmcp streamable HTTP behind axum
//! (see main.rs), the same stack binary-skyline ships.
//!
//! Guide gate and transport statefulness: rmcp keeps ONE RelayServer per
//! session only for the legacy lifecycle (protocol < 2026-07-28, client
//! echoes Mcp-Session-Id). SEP-2567 (2026-07-28) removed sessions; rmcp then
//! serves every POST statelessly through a FRESH RelayServer from the
//! factory, so a per-session "guide read" flag can never be observed set and
//! the gate would refuse forever (field-reproduced 2026-08-17: relay_guide ok,
//! then 5x "has not read relay://guide"). The gate therefore applies ONLY to
//! session-routed requests; a stateless client is trusted to follow the
//! server instructions and read the guide first.
//!
//! Wake plane in one paragraph: `relay_await` from a tasks-capable client
//! returns a task handle IMMEDIATELY (CreateTaskResult) and the hold runs as
//! a task; from any other client it holds in-call (Claude Code >= 2.1.212
//! auto-backgrounds the held call at ~2 min into a native background task).
//! Both paths run the same `queue::op_await` future, which registers the
//! recipient in the awaiter registry for its whole lifetime — that registry
//! is what the nudge watchdog and relay_status read.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use rmcp::model::{
    CacheScope, CallToolRequestParams, CallToolResponse, CallToolResult, CancelTaskParams,
    ContentBlock, CreateTaskResult, GetTaskParams, GetTaskResult, Implementation,
    ListResourcesResult, ListToolsResult, PaginatedRequestParams, ProgressNotificationParam,
    ReadResourceRequestParams, ReadResourceResponse, ReadResourceResult, Resource,
    ResourceContents, ServerCapabilities, ServerConfig, Tool, UpdateTaskParams,
};
use rmcp::service::RequestContext;
use rmcp::task_manager::{TaskExit, TaskManager, TaskOptions};
use rmcp::transport::common::http_header::HEADER_SESSION_ID;
use rmcp::{ErrorData, RoleServer, ServerHandler};
use serde_json::{json, Value};

use crate::devices::{self, Device, Open, Remote};
use crate::guide::{
    guide_hash, GUIDE_GATE_REFUSAL, GUIDE_RESOURCE, GUIDE_URI, SERVER_INSTRUCTIONS,
};
use crate::queue::{self, OpError, TaskCoverGuard, AWAIT_MAX_S};

/// Tools that refuse until the session has read relay://guide. The guide is
/// the wake-plane contract; status/observability tools stay ungated so a
/// health probe never needs a guide read.
const GATED_TOOLS: &[&str] = &["relay_send", "relay_inbox", "relay_consume", "relay_await"];

/// Process-global task manager: tasks/get must resolve a task id no matter
/// which HTTP session polls it, and the awaiter registry it feeds is global.
fn tasks() -> &'static TaskManager {
    static T: OnceLock<TaskManager> = OnceLock::new();
    T.get_or_init(TaskManager::new)
}

/// The longest possible hold plus an hour of result retention.
const TASK_TTL_MS: u64 = (AWAIT_MAX_S + 3600) * 1000;
/// The task manager keeps a task for its TTL and the result for one more; a
/// minute on top, so that a record never goes before its task.
const TASK_OWNER_KEPT: Duration = Duration::from_millis(2 * TASK_TTL_MS + 60_000);

/// Task id -> the device that created it. Only device tasks are here. A record
/// goes by its age: asking the task manager would make it walk all its tasks,
/// once per record.
#[derive(Default)]
struct TaskOwners {
    by_id: HashMap<String, TaskOwner>,
    by_age: VecDeque<(Instant, String)>,
    /// Device -> the bytes of all its records.
    kept: HashMap<String, usize>,
}

struct TaskOwner {
    device: String,
    /// The task manager holds on to a result until the task expires, and has no
    /// way to drop one sooner. So it is counted.
    bytes: usize,
}

/// What a task costs without a result, rounded up.
const TASK_BYTES: usize = 1024;

impl TaskOwners {
    /// Drop the records whose task is gone. Returns how many it looked at:
    /// those, and one.
    fn forget_old(&mut self, now: Instant) -> usize {
        let mut looked = 0;
        while let Some((at, id)) = self.by_age.front() {
            looked += 1;
            if now.duration_since(*at) < TASK_OWNER_KEPT {
                break;
            }
            if let Some(old) = self.by_id.remove(id) {
                if let Some(kept) = self.kept.get_mut(&old.device) {
                    *kept -= old.bytes;
                }
            }
            self.by_age.pop_front();
        }
        looked
    }

    fn add(&mut self, task_id: &str, device: &str, now: Instant) -> usize {
        let looked = self.forget_old(now);
        let owner = TaskOwner {
            device: device.to_string(),
            bytes: TASK_BYTES,
        };
        self.by_id.insert(task_id.to_string(), owner);
        self.by_age.push_back((now, task_id.to_string()));
        *self.kept.entry(device.to_string()).or_default() += TASK_BYTES;
        looked
    }

    fn full(&mut self, device: &str, now: Instant) -> bool {
        self.forget_old(now);
        self.kept
            .get(device)
            .is_some_and(|kept| *kept >= devices::BYTES_PER_DEVICE)
    }

    /// Whether the device has room for this task's result; counted if so.
    fn settle(&mut self, task_id: &str, bytes: usize) -> bool {
        let Some(owner) = self.by_id.get_mut(task_id) else {
            return false;
        };
        let kept = self.kept.entry(owner.device.clone()).or_default();
        if *kept + bytes > devices::BYTES_PER_DEVICE {
            return false;
        }
        owner.bytes += bytes;
        *kept += bytes;
        true
    }
}

/// The result as the task keeps it. One too big for its device becomes a
/// pointer to the inbox, where the mail still is.
fn keep_result(result: CallToolResult, owner: &Option<String>, task_id: &str) -> CallToolResult {
    if owner.is_none() {
        return result;
    }
    let bytes = serde_json::to_string(&result).map_or(usize::MAX, |s| s.len());
    let fits =
        bytes <= devices::BYTES_PER_DEVICE && task_owners().lock().unwrap().settle(task_id, bytes);
    if fits {
        return result;
    }
    err_result("mail is waiting, but it is too much for a task to keep: read relay_inbox".into())
}

fn task_owners() -> &'static Mutex<TaskOwners> {
    static O: OnceLock<Mutex<TaskOwners>> = OnceLock::new();
    O.get_or_init(Mutex::default)
}

pub struct RelayServer {
    /// GUIDE-GATE condition: set once relay://guide has been read this
    /// session (resource read or relay_guide tool). One RelayServer exists
    /// per HTTP session (LocalSessionManager builds them via the closure in
    /// main.rs) — and one per REQUEST on the stateless path, where this flag
    /// is meaningless and the gate is skipped (see module doc).
    guide_read: AtomicBool,
    /// Set on the listener for other devices, None on the local one.
    remote: Option<Arc<Remote>>,
}

/// Whether the request rides an rmcp session: the transport injects the
/// http request Parts into extensions, and session-routed requests always
/// carry Mcp-Session-Id (a legacy-lifecycle request without it is rejected
/// before dispatch unless it is `initialize`). Stateless SEP-2567 requests
/// never carry it.
fn extensions_carry_session(ext: &rmcp::model::Extensions) -> bool {
    ext.get::<axum::http::request::Parts>()
        .is_some_and(|p| p.headers.contains_key(HEADER_SESSION_ID))
}

impl RelayServer {
    pub fn new() -> Self {
        RelayServer {
            guide_read: AtomicBool::new(false),
            remote: None,
        }
    }

    pub fn for_devices(remote: Arc<Remote>) -> Self {
        RelayServer {
            remote: Some(remote),
            ..RelayServer::new()
        }
    }

    /// The device behind this request, None on the local listener. Read from
    /// the request every time and never kept: one server answers many
    /// requests. No device on the remote listener is a refusal.
    fn device(&self, ext: &rmcp::model::Extensions) -> Result<Option<Device>, String> {
        if self.remote.is_none() {
            return Ok(None);
        }
        ext.get::<axum::http::request::Parts>()
            .and_then(|p| p.extensions.get::<Device>())
            .cloned()
            .map(Some)
            .ok_or_else(|| "no device behind this request".to_string())
    }

    /// A device reaches only the tasks it created. The answer for any other
    /// task is the task manager's own for an id it does not know.
    fn check_task(&self, id: &str, ext: &rmcp::model::Extensions) -> Result<(), ErrorData> {
        let unknown = || ErrorData::invalid_params(format!("unknown task: {id}"), None);
        let Some(device) = self.device(ext).map_err(|_| unknown())? else {
            return Ok(());
        };
        match task_owners().lock().unwrap().by_id.get(id) {
            Some(owner) if owner.device == device.name => Ok(()),
            _ => Err(unknown()),
        }
    }

    fn on_guide_read(&self) {
        self.guide_read.store(true, Ordering::Relaxed);
    }

    /// Refusal for gated tools while the guide is unread. Stateless: an
    /// identical retry after the read succeeds. `sessionful` false means the
    /// request has no session to remember a read in, so no gate applies.
    fn guide_gate(&self, tool: &str, sessionful: bool) -> Option<CallToolResult> {
        if sessionful && GATED_TOOLS.contains(&tool) && !self.guide_read.load(Ordering::Relaxed) {
            return Some(CallToolResult::error(vec![ContentBlock::text(
                GUIDE_GATE_REFUSAL,
            )]));
        }
        None
    }
}

fn ok_result(v: Value) -> CallToolResult {
    let mut r = CallToolResult::success(vec![ContentBlock::text(v.to_string())]);
    r.structured_content = Some(v);
    r
}

fn err_result(e: String) -> CallToolResult {
    CallToolResult::error(vec![ContentBlock::text(e)])
}

/// One access-stream record per tool call (off by default, same as 0.5.x).
fn log_access(name: &str, args: &Value, started: std::time::Instant, out: &CallToolResult) {
    if !queue::stream_enabled("access") {
        return;
    }
    let is_err = out.is_error.unwrap_or(false);
    let bytes: usize = out
        .content
        .iter()
        .filter_map(|c| c.as_text().map(|t| t.text.len()))
        .sum();
    queue::log_event(
        "access",
        json!({"tool": name, "status": if is_err {"error"} else {"ok"},
            "duration_ms": started.elapsed().as_millis() as u64, "result_bytes": bytes,
            "agent": args.get("agent").or_else(|| args.get("sender")).cloned()}),
    );
}

fn tool_defs() -> Value {
    let s = |d: &str| json!({"type": "string", "description": d});
    // outputSchema (SEP-2106) mirrors what dispatch actually returns per
    // tool; results also arrive as structuredContent so consumers never
    // string-parse the text block.
    let msg_schema = json!({"type": "object", "properties": {
        "id": {"type": "integer"}, "ts": {"type": "string"},
        "sender": {"type": "string"}, "recipient": {"type": "string"},
        "lane": {"type": ["string", "null"]}, "kind": {"type": "string"},
        "body": {"type": "string"}, "consumed_at": {"type": ["string", "null"]}}});
    let inbox_out = json!({"type": "object", "properties": {
        "agent": {"type": "string"}, "count": {"type": "integer"},
        "messages": {"type": "array", "items": msg_schema},
        "timed_out": {"type": "boolean"}, "note": {"type": "string"},
        "after_id": {"type": "integer"}, "deferred": {"type": "integer"},
        "remaining": {"type": "integer", "description": "only for another device: messages that did not fit in this answer"}}});
    json!([
        {"name": "relay_guide",
         "description": "The relay guide (same text as resource relay://guide). Reading it unlocks the messaging tools for this session: the guide is the wake-plane contract (task-backed awaiting, arm-as-last-call, inbox-first turn entry, consume-after-acting).",
         "inputSchema": {"type": "object", "properties": {}},
         "outputSchema": {"type": "object", "properties": {
             "guide": {"type": "string"}, "guide_hash": {"type": "string"}}}},
        {"name": "relay_send",
         "description": "Queue a durable message for another org agent (replaces doorbell/ring). Enqueue is not delivery: the recipient's relay_await (in-call or task-backed) or the nudge net turns it into a read. A live awaiter wakes in-process the moment this returns, and the result says so: live_await true means no ping is needed; live_await false means nobody is listening right now — follow with ONE native SendMessage ping carrying a pointer and this id, never with a second relay_send. A result without live_await (an older daemon) counts as false. true is a prediction, not a receipt: a sender that stays awake pings once more if relay_status still shows the message queued ~2 minutes later; a sender whose turn ends with this call (a worker's doorbell or blocker) pings once whatever the value, it can never re-check.",
         "inputSchema": {"type": "object", "required": ["sender", "to", "kind", "body"], "properties": {
             "sender": s("your agent name"),
             "to": s("recipient agent name (e.g. orch-<feature>)"),
             "lane": s("optional lane/todo slug for context"),
             "kind": s("doorbell | ring | blocker | incident | peer | operator | question | answer | job | other"),
             "body": s("the message; stored verbatim, no shell interpolation hazards")}},
         "outputSchema": {"type": "object", "properties": {
             "id": {"type": "integer"}, "queued_for": {"type": "string"},
             "live_await": {"type": "boolean"}}}},
        {"name": "relay_inbox",
         "description": "List messages queued for an agent (unconsumed only unless include_consumed). The first bus action of any turn entered while lanes are in flight.",
         "inputSchema": {"type": "object", "required": ["agent"], "properties": {
             "agent": s("agent name"),
             "include_consumed": {"type": "boolean", "description": "default false"},
             "peek": {"type": "boolean", "description": "default false; true when reading ANOTHER agent's queue (triage of an orphan): it then neither counts as that agent being seen nor stamps delivery"}}},
         "outputSchema": inbox_out},
        {"name": "relay_consume",
         "description": "Mark handled message ids consumed, AFTER acting on them. Explicit on purpose: a crash between reading and acting loses nothing.",
         "inputSchema": {"type": "object", "required": ["agent", "ids"], "properties": {
             "agent": s("agent name"),
             "ids": {"type": "array", "items": {"type": "integer"}, "description": "message ids from inbox/await"}}},
         "outputSchema": {"type": "object", "properties": {
             "consumed": {"type": "integer"}, "of": {"type": "integer"}}}},
        {"name": "relay_await",
         "description": "Task-backed coverage: wait until a message arrives for agent, then return the unconsumed inbox. Arm it ONLY while you expect a message (an orchestrator with lanes in flight, a worker with a blocker pending), ONE await with a LONG timeout as the LAST call of the turn; an idle role arms nothing and is woken by a native ping or the nudge net (marketplace#1: every timeout of an idle await is a wasted turn). Clients declaring the MCP tasks extension (io.modelcontextprotocol/tasks) get a task handle back immediately and poll tasks/get; other clients hold the call open (Claude Code >= 2.1.212 auto-backgrounds the held call at ~2 minutes into a native background task, freeing the turn — the result arrives as a task notification). timeout_s default 1800, max 3600; a timeout returns cleanly with retry:true — re-arm one new await only if you still expect a message, never a tight loop. after_id (optional): wake only for message ids above it; pass the highest id you have already seen to DEFER queued messages you cannot act on yet (a verify job still running) without consuming them — they stay in relay_inbox, and `deferred` counts them.",
         "inputSchema": {"type": "object", "required": ["agent"], "properties": {
             "agent": s("agent name"),
             "timeout_s": {"type": "integer", "description": "1..3600, default 1800; one long await per idle period"},
             "after_id": {"type": "integer", "description": "optional; only ids above this wake the await (default 0: any unconsumed message)"}}},
         "outputSchema": inbox_out},
        {"name": "relay_audit_tail",
         "description": "Last N events from an observability stream. audit = message lifecycle (send / await_start / await_wake with waited_ms and oldest_msg_age_ms / await_timeout / consume). access = one record per MCP tool call. nudge = one record per watchdog turn-starter ring (recipient, outcome, backlog age).",
         "inputSchema": {"type": "object", "properties": {
             "stream": s("audit (default) | access | nudge"),
             "limit": {"type": "integer", "description": "1..1000, default 50"}}},
         "outputSchema": {"type": "object", "properties": {
             "stream": {"type": "string"}, "enabled": {"type": "boolean"},
             "count": {"type": "integer"}, "events": {"type": "array", "items": {"type": "object"}}}}},
        {"name": "relay_observability_set",
         "description": "Turn a stream on or off at runtime; persists to relay-observability.json next to the db. An ORG_RELAY_AUDIT / ORG_RELAY_ACCESS / ORG_RELAY_NUDGE env var overrides the file. Defaults: audit ON, access OFF, nudge ON.",
         "inputSchema": {"type": "object", "required": ["stream", "enabled"], "properties": {
             "stream": s("audit | access | nudge"),
             "enabled": {"type": "boolean", "description": "true to record, false to stop"}}},
         "outputSchema": {"type": "object", "properties": {
             "stream": {"type": "string"}, "enabled": {"type": "boolean"}, "config": {"type": "string"}}}},
        {"name": "relay_observability_status",
         "description": "Per-stream enabled flag, log path, current size, plus rotation settings.",
         "inputSchema": {"type": "object", "properties": {}},
         "outputSchema": {"type": "object", "properties": {
             "audit": {"type": "object"}, "access": {"type": "object"},
             "max_log_bytes": {"type": "integer"}}}},
        {"name": "relay_stats",
         "description": "Session numbers for retrospectives, read-only and never guide-gated: for messages TO agent (all recipients when omitted) stamped at or after since (an ISO stamp or Ns|Nm|Nh|Nd; omitted = everything the db still holds), the total, counts by kind (sent / delivered / consumed / unconsumed), and send-to-deliver and send-to-consume latency in seconds (n, median, max). delivered = handed over by relay_inbox or a waking relay_await, stamped from 1.5.0 on; consumed rows older than ORG_RELAY_RETAIN_DAYS (default 7) are pruned.",
         "inputSchema": {"type": "object", "properties": {
             "agent": s("optional recipient to scope to"),
             "since": s("optional ISO stamp (2026-10-31T06:00:00Z) or relative Ns|Nm|Nh|Nd")}},
         "outputSchema": {"type": "object", "properties": {
             "agent": {"type": ["string", "null"]}, "since": {"type": ["string", "null"]},
             "total": {"type": "integer"}, "delivered": {"type": "integer"},
             "consumed": {"type": "integer"}, "unconsumed": {"type": "integer"},
             "by_kind": {"type": "object"},
             "send_to_deliver_s": {"type": "object"}, "send_to_consume_s": {"type": "object"},
             "note": {"type": "string"}}}},
        {"name": "relay_status",
         "description": "Per recipient queue: unconsumed count, oldest message stamp and age (oldest_age_s), whether that recipient holds live await coverage right now (awaiting), whether the herdr live-agent snapshot lists it (agent_live; null = unknown: no fresh snapshot, or herdr has not listed that name since this daemon started), and seconds since this daemon last heard from it (last_seen_s; in-memory, null since a restart). Plus the db path, the awaiting list (in-call and task-backed holds both count), the nudge watchdog state, and the daemon's own build (version, git sha, dirty flag, origin remote, source dir) so an installed binary can be matched to the repo that built it. Non-empty queues with an empty awaiting list is the deaf-org shape the nudge watchdog exists for; an old queue with awaiting false, agent_live not true and no recent last_seen_s is an orphan (relay-ctl purge, operator-only). Never guide-gated.",
         "inputSchema": {"type": "object", "properties": {}},
         "outputSchema": {"type": "object", "properties": {
             "db": {"type": "string"},
             "queues": {"type": "array", "items": {"type": "object", "properties": {
                 "recipient": {"type": "string"}, "unconsumed": {"type": "integer"},
                 "oldest_ts": {"type": "string"}, "oldest_age_s": {"type": ["integer", "null"]},
                 "awaiting": {"type": "boolean"}, "agent_live": {"type": ["boolean", "null"]},
                 "last_seen_s": {"type": ["integer", "null"]}}}},
             "awaiting": {"type": "array", "items": {"type": "string"}},
             "build": {"type": "object", "properties": {
                 "version": {"type": "string"}, "sha": {"type": "string"},
                 "dirty": {"type": "boolean"}, "built_at": {"type": "string"},
                 "remote": {"type": "string"}, "source_dir": {"type": "string"}}},
             "nudge": {"type": "object", "properties": {
                 "enabled": {"type": "boolean"}, "helper": {"type": ["string", "null"]},
                 "error": {"type": ["string", "null"]}}}}}}
    ])
}

pub fn build_tools() -> Vec<Tool> {
    serde_json::from_value(tool_defs()).expect("tool_defs must deserialize into Vec<Tool>")
}

impl ServerHandler for RelayServer {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(
            ServerCapabilities::builder()
                .enable_tools()
                .enable_resources()
                .enable_tasks()
                .build(),
        )
        .with_server_info(Implementation::new("org-relay", env!("CARGO_PKG_VERSION")))
        .with_instructions(SERVER_INSTRUCTIONS)
    }

    async fn list_resources(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListResourcesResult, ErrorData> {
        let guide = Resource::new(GUIDE_URI, "org-relay guide")
            .with_title("org-relay guide")
            .with_description(
                "The wake-plane contract: task-backed awaiting, arm-as-last-call, \
                 inbox-first turn entry, consume-after-acting, the nudge net. \
                 Reading it unlocks the messaging tools for this session.",
            )
            .with_mime_type("text/markdown");
        Ok(ListResourcesResult::with_all_items(vec![guide])
            .with_ttl_ms(3_600_000)
            .with_cache_scope(CacheScope::Private))
    }

    async fn read_resource(
        &self,
        request: ReadResourceRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<ReadResourceResponse, ErrorData> {
        if request.uri == GUIDE_URI {
            self.on_guide_read();
            Ok(
                ReadResourceResult::new(vec![ResourceContents::TextResourceContents {
                    uri: GUIDE_URI.to_owned(),
                    mime_type: Some("text/markdown".to_owned()),
                    text: GUIDE_RESOURCE.to_owned(),
                    meta: None,
                }])
                .with_ttl_ms(3_600_000)
                .with_cache_scope(CacheScope::Private)
                .into(),
            )
        } else {
            Err(ErrorData::resource_not_found(
                format!("unknown resource: {}", request.uri),
                None,
            ))
        }
    }

    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, ErrorData> {
        let mut tools = build_tools();
        if self.remote.is_some() {
            tools.retain(|t| devices::TOOLS.contains(&t.name.as_ref()));
        }
        Ok(ListToolsResult::with_all_items(tools)
            .with_ttl_ms(3_600_000)
            .with_cache_scope(CacheScope::Private))
    }

    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, ErrorData> {
        let started = std::time::Instant::now();
        let name = request.name.to_string();
        let mut args: Value = request
            .arguments
            .map(Value::Object)
            .unwrap_or_else(|| json!({}));
        let device = match self.device(&context.extensions) {
            Ok(device) => device,
            Err(e) => return Ok(err_result(e).into()),
        };
        let qualified = device.as_ref().map(|d| d.qualify(&name, &mut args));
        if let Some(Err(e)) = qualified {
            let refusal = err_result(e);
            log_access(&name, &args, started, &refusal);
            return Ok(refusal.into());
        }
        let error_text: fn(OpError) -> String = match device {
            Some(_) => devices::error_text,
            None => |e: OpError| e.to_string(),
        };
        // Guide gate: strictly per-session and in-memory. No persisted ack —
        // the client token (clientInfo name/version) is shared by every
        // session of the same client build, so a durable ledger would let the
        // first reader of the day unlock the bus for sessions that never saw
        // the contract. A reconnect re-reads; the guide is short on purpose.
        // Stateless (SEP-2567) requests have no session: no gate (module doc).
        let sessionful = extensions_carry_session(&context.extensions);
        if let Some(refusal) = self.guide_gate(&name, sessionful) {
            log_access(&name, &args, started, &refusal);
            return Ok(refusal.into());
        }

        // A device whose settled tasks fill their 8 MiB gets a call that waits.
        let full = |d: &Device| {
            let mut owners = task_owners().lock().unwrap();
            owners.full(&d.name, Instant::now())
        };
        let as_task = name == "relay_await"
            && context
                .client_capabilities()
                .is_some_and(|caps| caps.supports_tasks())
            && !device.as_ref().is_some_and(full);
        // A device's place for this call, or for the task it becomes.
        let mut ticket = None;
        if let (Some(remote), Some(device)) = (&self.remote, &device) {
            let kind = if as_task { Open::Task } else { Open::Call };
            ticket = remote.enter(kind, device);
            if ticket.is_none() {
                let refusal = err_result(format!(
                    "this device has {} calls or tasks open, the most it may have: wait until one ends",
                    devices::OPEN_PER_DEVICE
                ));
                log_access(&name, &args, started, &refusal);
                return Ok(refusal.into());
            }
        }
        let bounds = device.as_ref().map(|_| &devices::BOUNDS);

        match name.as_str() {
            "relay_guide" => {
                self.on_guide_read();
                let out = ok_result(json!({"guide": GUIDE_RESOURCE, "guide_hash": guide_hash()}));
                log_access(&name, &args, started, &out);
                Ok(out.into())
            }
            "relay_await" => {
                if as_task {
                    let owner = device.map(|d| d.name);
                    // SEP-2663 path: materialize the hold as a task and hand
                    // back the handle immediately.
                    let status = args
                        .get("agent")
                        .and_then(|v| v.as_str())
                        .map(|a| format!("awaiting relay messages for {a}"))
                        .unwrap_or_else(|| "awaiting relay messages".to_owned());
                    let task = tasks().spawn(
                        TaskOptions::new()
                            .with_ttl_ms(TASK_TTL_MS)
                            .with_poll_interval_ms(2_000)
                            .with_status_message(status),
                        move |ctx| {
                            if let Some(device) = &owner {
                                let mut owners = task_owners().lock().unwrap();
                                owners.add(ctx.task_id(), device, Instant::now());
                            }
                            Box::pin(async move {
                                // Coverage for a task-backed hold is the
                                // TaskCoverGuard, alive only while tasks/get
                                // polls arrive — a dead session's orphan task
                                // must not suppress the nudge (queue.rs).
                                let _cover = args
                                    .get("agent")
                                    .and_then(|v| v.as_str())
                                    .map(|a| TaskCoverGuard::new(ctx.task_id(), a));
                                tokio::select! {
                                    out = queue::op_await(&args, false, bounds) => match out {
                                        Ok(v) => Ok(keep_result(ok_result(v), &owner, ctx.task_id())),
                                        Err(e) => Ok(err_result(error_text(e))),
                                    },
                                    _ = ctx.cancelled() => Err(TaskExit::Cancelled),
                                    why = devices::ended(&mut ticket) => {
                                        Ok(err_result(why.to_string()))
                                    }
                                }
                            })
                        },
                    );
                    return Ok(CallToolResponse::Task(CreateTaskResult::new(task)));
                }
                // In-call hold: the client (or its harness) owns backgrounding.
                // PROGRESS KEEPALIVE (probe-measured 2026-08-05): Claude Code
                // idle-aborts a silent call at ~300s even after backgrounding
                // it — rmcp's SSE keepalives do not reset its idle timer, but
                // progress notifications do. Tick every 45s when the request
                // carries a progressToken; without one, the client-side
                // CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT export is the only
                // defense (bootstrap doctrine).
                let hold = async {
                    match context.meta.get_progress_token() {
                        Some(token) => {
                            let peer = context.peer.clone();
                            let hold = queue::op_await(&args, true, bounds);
                            tokio::pin!(hold);
                            // 20s cadence: resets the client's MCP idle timer well
                            // inside its 300s bound. NOT a liveness probe: rmcp's
                            // notification sink is fire-and-forget (`let _ =
                            // try_send`), so a dead client's sends never surface an
                            // error here — measured twice, 2026-08-05 (ghost
                            // smokes v1/v2: 45s and 20s cadences, 150s and 420s
                            // horizons, zero observable failures). Ghost holds are
                            // instead filtered OUT of coverage views by the
                            // watchdog's live-agent snapshot (queue.rs).
                            let mut tick =
                                tokio::time::interval(std::time::Duration::from_secs(20));
                            tick.tick().await; // discard the immediate first tick
                            let mut beats = 0f64;
                            loop {
                                tokio::select! {
                                    out = &mut hold => break out,
                                    _ = tick.tick() => {
                                        beats += 1.0;
                                        let _ = peer
                                            .notify_progress(ProgressNotificationParam::new(
                                                token.clone(),
                                                beats,
                                            ))
                                            .await;
                                    }
                                }
                            }
                        }
                        None => queue::op_await(&args, true, bounds).await,
                    }
                };
                let held = tokio::select! {
                    out = hold => out.map_err(error_text),
                    why = devices::ended(&mut ticket) => Err(why.to_string()),
                    // Nobody reads the answer any more, so a device gets its
                    // place back. On the local listener the wait runs on.
                    _ = context.ct.cancelled(), if device.is_some() => {
                        Err("cancelled".to_string())
                    }
                };
                // The wait may have outlived the device's token.
                let out = match (&self.remote, &device) {
                    (Some(remote), Some(d)) => remote.locked_out(d),
                    _ => None,
                };
                let held = match out {
                    Some(why) => Err(why.to_string()),
                    None => held,
                };
                let out = match held {
                    Ok(v) => ok_result(v),
                    Err(e) => err_result(e),
                };
                log_access(&name, &args, started, &out);
                Ok(out.into())
            }
            _ => {
                let (n, a) = (name.clone(), args.clone());
                let out = match &device {
                    Some(device) => devices::run(device, &n, a).await,
                    None => tokio::task::spawn_blocking(move || queue::op_sync(&n, &a))
                        .await
                        .map_err(|e| {
                            ErrorData::internal_error(format!("tool task failed: {e}"), None)
                        })?
                        .map_err(error_text),
                };
                let out = match out {
                    Ok(mut v) => {
                        if device.is_some() && name == "relay_status" {
                            devices::trim_status(&mut v);
                        }
                        ok_result(v)
                    }
                    Err(e) => err_result(e),
                };
                log_access(&name, &args, started, &out);
                Ok(out.into())
            }
        }
    }

    async fn get_task(
        &self,
        request: GetTaskParams,
        context: RequestContext<RoleServer>,
    ) -> Result<GetTaskResult, ErrorData> {
        self.check_task(&request.task_id, &context.extensions)?;
        // A poll is proof of life: it keeps the task's coverage entry fresh
        // so the nudge watchdog treats this recipient as listened-for.
        queue::touch_task_cover(&request.task_id);
        tasks().get_task(&request.task_id).map(GetTaskResult::new)
    }

    async fn update_task(
        &self,
        request: UpdateTaskParams,
        context: RequestContext<RoleServer>,
    ) -> Result<(), ErrorData> {
        self.check_task(&request.task_id, &context.extensions)?;
        tasks().update_task(&request.task_id, request.input_responses)
    }

    async fn cancel_task(
        &self,
        request: CancelTaskParams,
        context: RequestContext<RoleServer>,
    ) -> Result<(), ErrorData> {
        self.check_task(&request.task_id, &context.extensions)?;
        tasks().cancel_task(&request.task_id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL_GATED: &[&str] = &["relay_send", "relay_inbox", "relay_consume", "relay_await"];
    const NEVER_GATED: &[&str] = &[
        "relay_guide",
        "relay_status",
        "relay_audit_tail",
        "relay_observability_set",
        "relay_observability_status",
        "relay_stats",
    ];

    #[test]
    fn tool_defs_deserialize_into_rmcp_tools() {
        let tools = build_tools();
        assert_eq!(tools.len(), 10);
        assert!(tools.iter().any(|t| t.name == "relay_stats"));
        assert!(tools.iter().any(|t| t.name == "relay_guide"));
    }

    fn parts_with_headers(headers: &[(&str, &str)]) -> axum::http::request::Parts {
        let mut b = axum::http::Request::builder();
        for (k, v) in headers {
            b = b.header(*k, *v);
        }
        b.body(()).unwrap().into_parts().0
    }

    #[test]
    fn session_detection_reads_mcp_session_id_from_injected_parts() {
        let mut with = rmcp::model::Extensions::new();
        with.insert(parts_with_headers(&[("mcp-session-id", "abc")]));
        assert!(extensions_carry_session(&with));

        let mut without = rmcp::model::Extensions::new();
        without.insert(parts_with_headers(&[(
            "mcp-protocol-version",
            "2026-07-28",
        )]));
        assert!(
            !extensions_carry_session(&without),
            "stateless request has no session"
        );

        assert!(
            !extensions_carry_session(&rmcp::model::Extensions::new()),
            "no parts, no session"
        );
    }

    #[test]
    fn the_device_comes_from_each_request_and_none_is_a_refusal() {
        use crate::devices::tests::{device, remote};
        let srv = RelayServer::for_devices(Arc::new(remote(Arc::default())));
        for name in ["laptop", "phone"] {
            let mut parts = parts_with_headers(&[("mcp-session-id", "the same one")]);
            parts.extensions.insert(device(name));
            let mut ext = rmcp::model::Extensions::new();
            ext.insert(parts);
            assert_eq!(srv.device(&ext).ok().flatten().unwrap().name, name);
        }
        let mut anonymous = rmcp::model::Extensions::new();
        assert!(srv.device(&anonymous).is_err());
        anonymous.insert(parts_with_headers(&[]));
        assert!(srv.device(&anonymous).is_err());
        assert!(srv.check_task("any", &anonymous).is_err());
        assert!(RelayServer::new()
            .device(&anonymous)
            .is_ok_and(|d| d.is_none()));
    }

    #[test]
    fn the_kinds_of_a_device_are_those_of_the_description_without_operator() {
        let tools = tool_defs();
        let send = &tools[1]["inputSchema"]["properties"]["kind"]["description"];
        let listed = send.as_str().unwrap().split(" | ");
        let listed: Vec<&str> = listed.filter(|k| *k != "operator").collect();
        assert_eq!(listed, devices::KINDS);
    }

    #[test]
    fn a_new_task_costs_the_same_after_2000_others() {
        let mut owners = TaskOwners::default();
        let start = Instant::now();
        for n in 0..=2000 {
            let looked = owners.add(&format!("task-{n}"), "laptop", start);
            assert!(looked <= 1, "task {n} looked at {looked} older ones");
        }
        // Until a record is old enough, its task may still be asked for.
        owners.add(
            "before",
            "laptop",
            start + 2 * Duration::from_millis(TASK_TTL_MS),
        );
        assert_eq!(owners.by_id.len(), 2002);
        owners.add("after", "laptop", start + TASK_OWNER_KEPT);
        let mut left: Vec<&String> = owners.by_id.keys().collect();
        left.sort();
        assert_eq!(left, ["after", "before"]);
        assert_eq!(owners.by_age.len(), 2);
        assert_eq!(owners.kept["laptop"], 2 * TASK_BYTES);
    }

    #[test]
    fn what_the_tasks_of_a_device_keep_has_a_limit() {
        let mut owners = TaskOwners::default();
        let start = Instant::now();
        let half = devices::BYTES_PER_DEVICE / 2;
        for id in ["one", "two"] {
            owners.add(id, "laptop", start);
        }
        assert!(owners.settle("one", half));
        assert!(!owners.settle("two", half), "one KiB each is counted too");
        assert!(owners.settle("two", half - 2 * TASK_BYTES));
        assert!(owners.full("laptop", start) && !owners.full("phone", start));
        let almost = start + TASK_OWNER_KEPT - Duration::from_secs(1);
        assert!(owners.full("laptop", almost));
        // Nobody has to add a task for the old ones to go.
        assert!(!owners.full("laptop", start + TASK_OWNER_KEPT));
        assert!(owners.by_id.is_empty());
    }

    #[test]
    fn guide_gate_refuses_each_messaging_tool_when_unread() {
        let srv = RelayServer::new();
        for tool in ALL_GATED {
            let r = srv.guide_gate(tool, true);
            assert!(r.is_some(), "guide_gate must refuse {tool}");
            assert_eq!(r.unwrap().is_error, Some(true));
        }
    }

    #[test]
    fn guide_gate_never_blocks_status_or_observability() {
        let srv = RelayServer::new();
        for tool in NEVER_GATED {
            assert!(
                srv.guide_gate(tool, true).is_none(),
                "{tool} must never be gated"
            );
        }
    }

    #[test]
    fn guide_gate_opens_after_read_and_refusal_is_stateless() {
        let srv = RelayServer::new();
        assert!(
            srv.guide_gate("relay_send", true).is_some(),
            "first call unread"
        );
        assert!(
            srv.guide_gate("relay_send", true).is_some(),
            "second call unread"
        );
        srv.on_guide_read();
        for tool in ALL_GATED {
            assert!(
                srv.guide_gate(tool, true).is_none(),
                "gate must open for {tool}"
            );
        }
    }

    #[test]
    fn guide_gate_skipped_for_stateless_requests() {
        // SEP-2567: a fresh RelayServer per request, guide never observed
        // read — the gate must not apply or it refuses forever.
        let srv = RelayServer::new();
        for tool in ALL_GATED {
            assert!(
                srv.guide_gate(tool, false).is_none(),
                "{tool} must pass without a session"
            );
        }
    }

    #[test]
    fn refusal_text_pinned_verbatim() {
        assert_eq!(
            GUIDE_GATE_REFUSAL,
            "guide-gate: this session has not read relay://guide. Call relay_guide (or resources/read uri relay://guide; server name is usually `relay`), then retry this exact call. Why: the wake plane is task-backed now (ONE long relay_await armed as the LAST call of a turn — never a 50s re-arm loop), turn entry is inbox-first, and consume comes only after acting; using the bus without this contract re-creates the 3h23m deaf-org stall. (the gate is per-session and in-memory by design — every session, and every reconnect, reads the short guide once)",
            "GUIDE_GATE_REFUSAL drifted from pinned text"
        );
    }
}
