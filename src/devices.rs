//! Access for a second device (#52): a listener of its own on 127.0.0.1 that a
//! Cloudflare tunnel points at. It exists only when remote.json is next to the
//! database. The tunnel's connector runs on this machine, so its requests come
//! from loopback like everybody's; what tells them apart is the port, and on
//! this port every request needs a device token.
//!
//! Who is asking is decided per REQUEST: `gate` puts the Device into the request's
//! extensions, and both /send and the MCP handler (server.rs) read it there.
//! `Device::qualify` then rewrites the caller's own name to name@device, the one
//! place where names change.
//!
//! Whatever happens on this port, the local one keeps working. So everything
//! a device or a stranger can pile up here has a limit: connections, open
//! responses, running calls, tasks, sessions, database files in use at one time,
//! and the bytes of requests, answers and stored messages. The constants below
//! are all of them. rmcp keeps the stream of a request in a session until its
//! answer went out, so no two requests there may have the same id (Asked).

use std::collections::{BTreeMap, HashMap};
use std::future::{poll_fn, Future};
use std::io;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use axum::body::{Body, Bytes, HttpBody};
use axum::extract::connect_info::{ConnectInfo, Connected};
use axum::extract::{Request, State};
use axum::http::uri::Authority;
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::middleware::{from_fn_with_state, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::serve::IncomingStream;
use axum::Extension;
use http_body::{Frame, SizeHint};
use rmcp::transport::common::http_header::HEADER_SESSION_ID;
use rmcp::transport::streamable_http_server::{
    session::{local::LocalSessionManager, SessionManager},
    StreamableHttpServerConfig, StreamableHttpService,
};
use serde_json::{json, Value};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot, OwnedSemaphorePermit, Semaphore};
use tokio::task::AbortHandle;

use crate::queue::{self, Bounds, Most, OpError};
use crate::server::RelayServer;

/// The tools a device may use. The audit log, the statistics and the logging
/// switches stay on this machine.
pub const TOOLS: &[&str] = &[
    "relay_guide",
    "relay_send",
    "relay_inbox",
    "relay_consume",
    "relay_await",
    "relay_status",
];

/// The kinds of message a device may send: those the description of relay_send
/// lists, without operator. The label is all this is about. A device can still
/// write anything in a body; the guide tells the reader what to make of it.
pub const KINDS: &[&str] = &[
    "doorbell", "ring", "blocker", "incident", "peer", "question", "answer", "job", "other",
];

const MIN_TOKEN_LEN: usize = 32;
const REFUSAL_LOG_S: u64 = 60;

/// Connections on this listener, of everybody together, logged in or not. The
/// local listener shares the process's files, 256 of them under launchd.
const CONNECTIONS: usize = 96;
/// What one device has open of each kind in Open.
pub const OPEN_PER_DEVICE: usize = 48;
/// Database operations of all devices together at one time. Each one opens up to
/// three files, and one message can wake every wait of a device at once.
const DB_AT_ONCE: usize = 8;
/// Bytes of one answer with messages, on the wire. One message that is longer
/// still goes, alone.
const ANSWER_BYTES: usize = 1024 * 1024;
pub static BOUNDS: Bounds = Bounds {
    slots: Semaphore::const_new(DB_AT_ONCE),
    // A short message takes about 1 KB here, most of it for its names.
    messages: 100,
    // What is around the messages takes less than 2 KiB.
    bytes: ANSWER_BYTES - 2048,
};
/// Bytes in a message from a device.
const MAX_BODY: usize = 128 * 1024;
/// Bytes in a request that sends a message, and in any other. A body can be
/// longer in JSON than it is.
const SEND_REQUEST: usize = 256 * 1024;
const OTHER_REQUEST: usize = 32 * 1024;
/// Brackets and colons in the JSON of a request, and commas, both outside its
/// strings. An object of 8 bytes takes some 700 here, and rmcp keeps what a
/// client says of itself for the life of the session.
const MAX_BRANCHES: usize = 256;
const MAX_COMMAS: usize = 1200;
/// Bytes in the headers that go on to rmcp, and in the path.
const MAX_HEAD: usize = 4096;
/// Bytes in a JSON-RPC id and in a progress token.
const MAX_ID: usize = 128;
/// Calls of one device that are over, remembered by their id: so many whose
/// answer found no client, and so many others.
const OVER_PER_DEVICE: usize = 48;
/// Bytes that may wait for a slow client when one more event comes.
const WAITING_BYTES: usize = 64 * 1024;
/// Sessions of one device. One more closes its oldest: a client that restarts
/// often must not lock itself out.
const SESSIONS_PER_DEVICE: usize = 32;
/// Messages of one device that nobody has consumed yet.
const UNCONSUMED_PER_DEVICE: usize = 500;
/// Bytes in the bodies of those messages, and in the device's settled tasks.
pub const BYTES_PER_DEVICE: usize = 8 * 1024 * 1024;
/// Bytes of everything the database holds from one device, consumed or not.
/// Consumed messages stay for the retention time.
const HELD_PER_DEVICE: usize = 64 * 1024 * 1024;
/// Bytes in a name or label from a device: they come back in relay_status and in
/// every audit line.
const MAX_LABEL: usize = 128;
/// Ids in one relay_consume from a device: each is an UPDATE of its own.
const MAX_IDS: usize = 1000;
/// How often the open responses are held against the devices in the file.
const CHECK_S: u64 = 20;
/// From ending a device's waits to ending its responses, which carry the error.
const LAST_WORDS: Duration = Duration::from_secs(2);
/// Why something of a device ends: it is not in the file any more, or the file
/// cannot be read, which says nothing about the device.
const NO_ACCESS: &str = "this device no longer has access";
const UNREADABLE: &str =
    "the relay cannot read its list of devices now, so nobody has access; the messages are kept";

/// A time a test can shorten through the environment. Only a debug build looks.
fn seconds(var: &str, default: u64) -> Duration {
    let own = cfg!(debug_assertions).then(|| std::env::var(var).ok());
    let own = own.flatten().and_then(|v| v.parse().ok());
    Duration::from_secs(own.unwrap_or(default))
}

/// A device whose token came with this request. No Debug on purpose: it holds
/// the token.
#[derive(Clone)]
pub struct Device {
    pub name: String,
    token: String,
}

impl Device {
    fn is(&self, other: &Device) -> bool {
        self.name == other.name && self.token == other.token
    }

    /// Refuse a tool that is not for devices, and make the caller's own name
    /// (`sender`, `agent`) name@device. `to` stays as it is: without a suffix it is
    /// a name on this machine. A missing name is left to the tool to report.
    pub fn qualify(&self, tool: &str, args: &mut Value) -> Result<(), String> {
        if !TOOLS.contains(&tool) {
            return Err(format!("{tool} is not available to a remote device"));
        }
        if tool == "relay_send" {
            let body = args.get("body").and_then(Value::as_str);
            if body.is_some_and(|b| b.len() > MAX_BODY) {
                return Err("a body from a device may have 128 KiB, and this one is longer".into());
            }
            for key in ["to", "lane"] {
                let value = args.get(key).and_then(Value::as_str);
                if value.is_some_and(|v| v.len() > MAX_LABEL) {
                    return Err(format!("{key} is longer than {MAX_LABEL} bytes"));
                }
            }
            let kind = args.get("kind").and_then(Value::as_str).map(str::trim);
            if kind.is_some_and(|k| !k.is_empty() && !KINDS.contains(&k)) {
                return Err(format!(
                    "a device sends one of these kinds: {}",
                    KINDS.join(", ")
                ));
            }
        }
        let ids = args.get("ids").and_then(Value::as_array);
        if tool == "relay_consume" && ids.is_some_and(|ids| ids.len() > MAX_IDS) {
            return Err(format!(
                "a device consumes at most {MAX_IDS} ids in one call"
            ));
        }
        let key = match tool {
            "relay_send" => "sender",
            "relay_inbox" | "relay_consume" | "relay_await" => "agent",
            _ => return Ok(()),
        };
        let Some(given) = args.get(key).and_then(Value::as_str).map(str::trim) else {
            return Ok(());
        };
        if given.is_empty() {
            return Ok(());
        }
        let suffix = format!("@{}", self.name);
        let bare = given.strip_suffix(&suffix).unwrap_or(given);
        if bare.len() + suffix.len() > MAX_LABEL {
            return Err(format!(
                "{key} is longer than {MAX_LABEL} bytes, {suffix} included"
            ));
        }
        if bare.is_empty() || !bare.bytes().all(|b| b.is_ascii_graphic() && b != b'@') {
            return Err(format!(
                "{key} {given:?} is not a name on this device: use name or name{suffix}"
            ));
        }
        let name = format!("{bare}{suffix}");
        args[key] = json!(name);
        Ok(())
    }
}

/// One send at a time, from the count to the insert.
static SENDING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// A tool that works on the database, for a device. The arguments come from
/// qualify.
pub async fn run(device: &Device, tool: &str, args: Value) -> Result<Value, String> {
    let tool = tool.to_string();
    let suffix = format!("@{}", device.name);
    // Before the slot: a send that waits for its turn must not hold one.
    let sending = match tool.as_str() {
        "relay_send" => Some(SENDING.lock().await),
        _ => None,
    };
    let slot = BOUNDS.slots.acquire().await.expect("never closed");
    let work = move || -> Result<Value, OpError> {
        let _held = (slot, sending);
        if tool == "relay_inbox" {
            return queue::inbox_page(&args, &BOUNDS);
        }
        if tool != "relay_send" {
            return queue::op_sync(&tool, &args);
        }
        let body = args.get("body").and_then(Value::as_str).unwrap_or_default();
        let held = queue::held_from(&suffix)?;
        // Often it is one name that nobody reads.
        if held.unconsumed_bytes + body.len() > BYTES_PER_DEVICE {
            let (who, bytes) = queue::most_from(&suffix, Most::UnconsumedBytes)?;
            return Err(OpError::Refused(format!(
                "messages from this device that are not consumed yet may have 8 MiB together, and this one would pass that; {who} has the most of it, {bytes} bytes"
            )));
        }
        if held.bytes + body.len() > HELD_PER_DEVICE {
            let (who, bytes) = queue::most_from(&suffix, Most::Bytes)?;
            return Err(OpError::Refused(format!(
                "the relay holds 64 MiB of messages from this device, consumed ones included, the most it may have; {who} has the most of it, {bytes} bytes; a consumed message goes when its retention time is over (7 days unless the relay is set otherwise)"
            )));
        }
        if held.unconsumed >= UNCONSUMED_PER_DEVICE {
            let (who, count) = queue::most_from(&suffix, Most::Unconsumed)?;
            return Err(OpError::Refused(format!(
                "{UNCONSUMED_PER_DEVICE} messages from this device are not consumed yet, the most it may have; {who} has the most of them, {count}"
            )));
        }
        queue::op_sync(&tool, &args)
    };
    tokio::task::spawn_blocking(work)
        .await
        .unwrap_or_else(|e| Err(OpError::Internal(e.to_string())))
        .map_err(error_text)
}

/// What a device reads of an error. What went wrong inside goes to the audit
/// stream: it can name paths on this machine.
pub fn error_text(e: OpError) -> String {
    match e {
        OpError::Refused(text) => text,
        OpError::Internal(text) => {
            queue::log_event("audit", json!({"event": "remote_error", "error": text}));
            "the relay could not do this; its audit log says why".into()
        }
    }
}

struct Config {
    port: u16,
    host: String,
    devices: Vec<Device>,
}

/// Ok(None): no file, so no remote access. No message here quotes a token, nor
/// a device name, which may be a token written in the wrong place.
fn load(path: &Path, local_port: u16) -> Result<Option<Config>, String> {
    let meta = match std::fs::metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.to_string()),
    };
    // Opening a pipe would block the daemon.
    if !meta.is_file() {
        return Err("not a regular file".into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return Err("group or others have access to it (chmod 600)".into());
        }
    }
    let text = std::fs::read_to_string(path).map_err(|e| e.to_string())?;
    parse(&text, local_port).map(Some)
}

fn parse(text: &str, local_port: u16) -> Result<Config, String> {
    // A serde_json syntax error names a position, never the text.
    let v: Value = serde_json::from_str(text).map_err(|e| format!("not JSON: {e}"))?;
    let port = v["port"]
        .as_u64()
        .and_then(|p| u16::try_from(p).ok())
        .filter(|p| *p != 0)
        .ok_or("port must be a number from 1 to 65535")?;
    if port == local_port {
        return Err("port is the local listener's own".into());
    }
    let host = v["host"].as_str().unwrap_or_default();
    if !Authority::try_from(host).is_ok_and(|a| a.host() == host) {
        return Err("host must be the tunnel's hostname, without scheme or port".into());
    }
    let mut devices: Vec<Device> = Vec::new();
    for (name, token) in v["devices"].as_object().into_iter().flatten() {
        if !valid_device_name(name) {
            return Err("a device name must match [a-z][a-z0-9_-]{0,31}".into());
        }
        let token = token
            .as_str()
            .filter(|t| t.len() >= MIN_TOKEN_LEN && t.bytes().all(|b| b.is_ascii_graphic()))
            .ok_or("a token must be 32 or more visible ASCII characters")?;
        if devices.iter().any(|d| d.token == token) {
            return Err("two devices have the same token".into());
        }
        devices.push(Device {
            name: name.clone(),
            token: token.to_string(),
        });
    }
    if devices.is_empty() {
        return Err("no devices".into());
    }
    Ok(Config {
        port,
        host: host.to_string(),
        devices,
    })
}

fn valid_device_name(name: &str) -> bool {
    name.len() <= 32
        && name.starts_with(|c: char| c.is_ascii_lowercase())
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

/// The token of the one Authorization header; None for none, two, or another
/// scheme.
fn bearer(headers: &HeaderMap) -> Option<&[u8]> {
    let mut values = headers.get_all(header::AUTHORIZATION).iter();
    let (Some(value), None) = (values.next(), values.next()) else {
        return None;
    };
    let (scheme, token) = value.as_bytes().split_at_checked("Bearer ".len())?;
    (scheme.eq_ignore_ascii_case(b"Bearer ") && !token.is_empty()).then_some(token)
}

/// Compare without an early exit. The time depends on the length of what was
/// presented, which the caller knows.
fn same_token(presented: &[u8], token: &[u8]) -> bool {
    let mut diff = u8::from(presented.len() != token.len());
    for (i, b) in presented.iter().enumerate() {
        diff = std::hint::black_box(diff | (b ^ token[i % token.len()]));
    }
    diff == 0
}

/// The rule rmcp applies to /mcp (allowed_hosts), for every route.
pub fn host_matches(headers: &HeaderMap, host: &str) -> bool {
    let mut values = headers.get_all(header::HOST).iter();
    let (Some(value), None) = (values.next(), values.next()) else {
        return false;
    };
    value
        .to_str()
        .ok()
        .and_then(|v| Authority::try_from(v).ok())
        .is_some_and(|a| a.host().eq_ignore_ascii_case(host))
}

/// What is open here. What a device has of each has a limit of its own, but for
/// the connections, which have one for everybody.
#[derive(Clone, Copy, PartialEq)]
pub enum Open {
    /// Of the device that last logged in on it. The tunnel sends the requests
    /// of all devices over the same few connections.
    Connection,
    /// From the login until the last byte of the answer.
    Response,
    /// A tool call at work. In a session it goes on when its response is gone.
    Call,
    /// A task that has not settled.
    Task,
}

struct OpenEntry {
    kind: Open,
    /// None on a connection where nobody has logged in.
    device: Option<Device>,
    /// Tells the ticket why it ends.
    end: oneshot::Sender<&'static str>,
}

#[derive(Default)]
struct OpenEntries {
    next: u64,
    by_id: HashMap<u64, OpenEntry>,
    /// Whether Remote::watch runs.
    watched: bool,
}

/// A place among the things a device has open. Dropping it gives the place back.
pub struct Ticket {
    remote: Arc<Remote>,
    id: u64,
    ended: oneshot::Receiver<&'static str>,
}

impl Drop for Ticket {
    fn drop(&mut self) {
        self.remote.open.lock().unwrap().by_id.remove(&self.id);
    }
}

/// Resolves, once, with the reason when the device behind the ticket has lost
/// its access. Never without a ticket: that is the local listener.
pub async fn ended(ticket: &mut Option<Ticket>) -> &'static str {
    match ticket {
        Some(ticket) => (&mut ticket.ended).await.unwrap_or(NO_ACCESS),
        None => std::future::pending().await,
    }
}

/// A response body that holds its device's place.
struct TicketBody {
    body: Body,
    _ticket: Ticket,
}

impl HttpBody for TicketBody {
    type Data = Bytes;
    type Error = axum::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, axum::Error>>> {
        Pin::new(&mut self.body).poll_frame(cx)
    }

    fn is_end_stream(&self) -> bool {
        self.body.is_end_stream()
    }

    fn size_hint(&self) -> SizeHint {
        self.body.size_hint()
    }
}

/// Accepts a connection only with a free place for it. The others wait in the
/// kernel, where they cost this process no file.
struct Limited {
    listener: TcpListener,
    places: Arc<Semaphore>,
    remote: Arc<Remote>,
}

impl axum::serve::Listener for Limited {
    type Io = Connection;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Connection, SocketAddr) {
        let place = self.places.clone().acquire_owned().await;
        let _place = place.expect("never closed");
        let (stream, addr) = axum::serve::Listener::accept(&mut self.listener).await;
        let connection = Connection {
            stream,
            ticket: self.remote.connected(),
            ended: false,
            _place,
        };
        (connection, addr)
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        self.listener.local_addr()
    }
}

/// A connection that breaks when its device has lost its access, whatever it
/// was doing: idle, halfway a request, or with an answer nobody reads.
struct Connection {
    stream: TcpStream,
    ticket: Ticket,
    ended: bool,
    _place: OwnedSemaphorePermit,
}

impl Connection {
    /// The stream while the connection may go on. One task reads and writes, so
    /// it does not matter which of the two asked last.
    fn poll_stream(&mut self, cx: &mut Context<'_>) -> io::Result<Pin<&mut TcpStream>> {
        self.ended = self.ended || Pin::new(&mut self.ticket.ended).poll(cx).is_ready();
        if self.ended {
            return Err(io::ErrorKind::ConnectionAborted.into());
        }
        Ok(Pin::new(&mut self.stream))
    }
}

/// The ticket of the connection that a request came in on.
#[derive(Clone, Copy)]
struct Line(u64);

impl Connected<IncomingStream<'_, Limited>> for Line {
    fn connect_info(stream: IncomingStream<'_, Limited>) -> Self {
        Line(stream.io().ticket.id)
    }
}

impl AsyncRead for Connection {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        self.poll_stream(cx)?.poll_read(cx, buf)
    }
}

impl AsyncWrite for Connection {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.poll_stream(cx)?.poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        self.poll_stream(cx)?.poll_write_vectored(cx, bufs)
    }

    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }
}

/// A request in a session. Its id is in use until rmcp's stream for it has
/// ended: rmcp finds the stream of an answer by the id alone, so a second
/// request with the same id would leave the stream of the first one there for
/// the life of the session.
struct Asked {
    device: String,
    session: String,
    id: Value,
    /// Whether it is a tool call. Only those can take long.
    calls: bool,
    /// rmcp's number for the stream. Its first event tells it.
    stream: Option<u64>,
    /// The index of the last event of that stream that came; in the end that is
    /// the answer.
    seen: u64,
    /// How many read the stream. A client that comes back for it is one more,
    /// before rmcp ends the stream of the connection it lost.
    readers: usize,
    /// How many responses to a client there are.
    responses: usize,
    /// Whether the answer came.
    answered: bool,
    /// Whether it came and no response has brought it to its end.
    unread: bool,
}

impl Asked {
    /// What a client gets that comes back with this index when there is nothing
    /// to read any more: that the answer is lost, if its last event is older than
    /// that. A connection takes an answer also when nobody reads it any more, so
    /// what the client had counts, not what was sent.
    fn missed(&self, index: u64) -> String {
        match self.answered && self.calls && index < self.seen {
            true => lost_answer(&self.id),
            false => String::new(),
        }
    }
}

#[derive(Default)]
struct AskedAll {
    open: BTreeMap<u64, Asked>,
    /// Calls that are over, the last few of each device, oldest first. The
    /// answers themselves are gone.
    over: Vec<Asked>,
}

impl AskedAll {
    /// Change one, and take it out when nobody has to do with it any more.
    fn change(&mut self, key: u64, how: impl FnOnce(&mut Asked)) {
        let Some(asked) = self.open.get_mut(&key) else {
            return;
        };
        how(asked);
        if asked.readers + asked.responses > 0 {
            return;
        }
        let gone = self.open.remove(&key);
        if let Some(asked) = gone.filter(|a| a.answered && a.calls) {
            // Two lists in one: the many quick calls that went well must not
            // push out one whose answer found nobody.
            let own = |a: &Asked| a.device == asked.device && a.unread == asked.unread;
            if self.over.iter().filter(|a| own(a)).count() >= OVER_PER_DEVICE {
                let oldest = self.over.iter().position(own);
                oldest.map(|n| self.over.remove(n));
            }
            self.over.push(asked);
        }
    }
}

/// What a client gets that comes back for an answer that is gone.
fn lost_answer(id: &Value) -> String {
    let why = "the connection was lost when the answer to this call came, and the relay keeps no \
        answers. The call has run. Read relay_inbox: messages are still there";
    let result = json!({"content": [{"type": "text", "text": why}], "isError": true});
    format!("data: {{\"jsonrpc\":\"2.0\",\"id\":{id},\"result\":{result}}}\n\n")
}

/// One that reads the stream of a request. The last one to go frees the id.
struct Reader {
    remote: Arc<Remote>,
    key: u64,
    /// Whether the number of the stream is known. A request of the 2026-07-28
    /// protocol has none, also when it names a session: it stands alone, and
    /// ends when its client hangs up.
    numbered: bool,
}

impl Reader {
    fn note(&mut self, event: &[u8]) {
        let event = String::from_utf8_lossy(event);
        let id = event.lines().find_map(|l| l.strip_prefix("id: "));
        if let Some((index, Some(stream))) = id.and_then(event_id) {
            self.numbered = true;
            self.change(|asked| {
                asked.stream = Some(stream);
                // For a moment two can read it, one behind the other.
                asked.seen = asked.seen.max(index);
            });
        }
    }

    fn change(&self, how: impl FnOnce(&mut Asked)) {
        self.remote.asked.lock().unwrap().change(self.key, how);
    }

    /// For a stream that ended without the answer: what to tell the client, if
    /// the answer went to the connection before. That one may still be at it,
    /// for a moment.
    async fn lost(&self) -> Option<Bytes> {
        for _ in 0..50 {
            {
                let all = self.remote.asked.lock().unwrap();
                let asked = all.open.get(&self.key)?;
                if asked.readers == 1 {
                    let lost = asked.answered && asked.calls;
                    return lost.then(|| lost_answer(&asked.id).into());
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        None
    }

    /// The response to the client that this one reads for.
    fn response(&self) -> Responding {
        self.change(|asked| asked.responses += 1);
        Responding {
            remote: self.remote.clone(),
            key: self.key,
            brought: false,
        }
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        self.change(|asked| asked.readers -= 1);
    }
}

/// The response to a request in a session, as long as there is a client for it.
struct Responding {
    remote: Arc<Remote>,
    key: u64,
    /// Whether the answer went into it.
    brought: bool,
}

impl Responding {
    fn change(&self, how: impl FnOnce(&mut Asked)) {
        self.remote.asked.lock().unwrap().change(self.key, how);
    }
}

impl Drop for Responding {
    fn drop(&mut self) {
        self.change(|asked| asked.responses -= 1);
    }
}

/// The index and the stream in an event id of rmcp, which is "index/stream". The
/// standing stream of a session has no number, only an index.
fn event_id(id: &str) -> Option<(u64, Option<u64>)> {
    match id.split_once('/') {
        Some((index, stream)) => Some((index.parse().ok()?, Some(stream.parse().ok()?))),
        None => Some((id.parse().ok()?, None)),
    }
}

/// Whether this event is the answer to the request of its stream, the last one
/// there. This server asks its clients nothing, so what else comes has no id.
fn is_answer(event: &[u8]) -> bool {
    event.starts_with(br#"data: {"jsonrpc":"2.0","id":"#)
}

/// What the remote listener knows while it runs. `port` and `host` are those of
/// the start; the devices are read from the file on every request, so taking
/// one out works at once and without a restart.
pub struct Remote {
    path: PathBuf,
    local_port: u16,
    host: String,
    sessions: Arc<LocalSessionManager>,
    /// Session id -> the device that opened it.
    owners: Mutex<HashMap<String, String>>,
    /// The same session ids, oldest first.
    by_age: Mutex<Vec<String>>,
    /// Refused logins since the last audit line; None = no line in the last
    /// minute.
    refused: Mutex<Option<u64>>,
    open: Mutex<OpenEntries>,
    /// The requests in sessions.
    asked: Mutex<AskedAll>,
}

impl Remote {
    fn new(
        path: PathBuf,
        local_port: u16,
        host: String,
        sessions: Arc<LocalSessionManager>,
    ) -> Self {
        Remote {
            path,
            local_port,
            host,
            sessions,
            owners: Mutex::default(),
            by_age: Mutex::default(),
            refused: Mutex::default(),
            open: Mutex::default(),
            asked: Mutex::default(),
        }
    }

    /// A place for one more of this kind, None when the device has them all.
    pub fn enter(self: &Arc<Self>, kind: Open, device: &Device) -> Option<Ticket> {
        let mut open = self.open.lock().unwrap();
        let same = |e: &&OpenEntry| {
            e.kind == kind && e.device.as_ref().is_some_and(|d| d.name == device.name)
        };
        let fits = open.by_id.values().filter(same).count() < OPEN_PER_DEVICE;
        fits.then(|| self.add(&mut open, kind, Some(device.clone())))
    }

    /// The place of a connection; Limited sees to how many there are.
    fn connected(self: &Arc<Self>) -> Ticket {
        self.add(&mut self.open.lock().unwrap(), Open::Connection, None)
    }

    fn add(self: &Arc<Self>, open: &mut OpenEntries, kind: Open, device: Option<Device>) -> Ticket {
        let (end, ended) = oneshot::channel();
        let id = open.next;
        open.next += 1;
        open.by_id.insert(id, OpenEntry { kind, device, end });
        if !std::mem::replace(&mut open.watched, true) {
            tokio::spawn(self.clone().watch());
        }
        Ticket {
            remote: self.clone(),
            id,
            ended,
        }
    }

    fn logged_in(&self, line: Line, device: &Device) {
        if let Some(entry) = self.open.lock().unwrap().by_id.get_mut(&line.0) {
            entry.device = Some(device.clone());
        }
    }

    /// The one timer of the listener, there only while something is open: end
    /// what belongs to a device that is no longer in the file with that token.
    /// A file that cannot be read may be one somebody is writing, so that ends
    /// everybody only the second time in a row.
    async fn watch(self: Arc<Self>) {
        let interval = seconds("ORG_RELAY_TEST_CHECK_S", CHECK_S);
        let mut unreadable = false;
        loop {
            tokio::time::sleep(interval).await;
            {
                let mut open = self.open.lock().unwrap();
                if open.by_id.is_empty() {
                    open.watched = false;
                    return;
                }
            }
            let (mut strangers, why) = {
                // The lock first: who logged in before this is in both.
                let open = self.open.lock().unwrap();
                let devices = self.devices();
                let first = devices.is_err() && !unreadable;
                unreadable = devices.is_err();
                if first {
                    continue;
                }
                let why = if unreadable { UNREADABLE } else { NO_ACCESS };
                let known = devices.ok().flatten().unwrap_or_default();
                let mut strangers: Vec<Device> = Vec::new();
                for device in open.by_id.values().filter_map(|e| e.device.as_ref()) {
                    if !known.iter().chain(&strangers).any(|d| d.is(device)) {
                        strangers.push(device.clone());
                    }
                }
                (strangers, why)
            };
            if strangers.is_empty() {
                continue;
            }
            // A wait first, while its response can still carry the reason.
            self.end(&[Open::Call, Open::Task], &strangers, why);
            tokio::time::sleep(LAST_WORDS).await;
            // Who is back in the file by now keeps the connection.
            let known = self.devices().ok().flatten().unwrap_or_default();
            strangers.retain(|s| !known.iter().any(|d| d.is(s)));
            self.end(&[Open::Connection], &strangers, why);
        }
    }

    fn end(&self, kinds: &[Open], devices: &[Device], why: &'static str) {
        let mut open = self.open.lock().unwrap();
        let theirs = |e: &OpenEntry| {
            let device = e.device.as_ref();
            kinds.contains(&e.kind) && device.is_some_and(|d| devices.iter().any(|x| x.is(d)))
        };
        let of = open.by_id.iter().filter(|(_, e)| theirs(e));
        let ids: Vec<u64> = of.map(|(id, _)| *id).collect();
        for id in ids {
            if let Some(entry) = open.by_id.remove(&id) {
                let _ = entry.end.send(why);
            }
        }
    }

    /// The devices right now, None without a file. Nobody gets in while there
    /// is anything wrong with it.
    fn devices(&self) -> Result<Option<Vec<Device>>, String> {
        let config = load(&self.path, self.local_port)?;
        Ok(config.map(|c| c.devices))
    }

    fn login(&self, headers: &HeaderMap) -> Option<Device> {
        let presented = bearer(headers)?;
        let mut found = None;
        for device in self.devices().ok()?? {
            if same_token(presented, device.token.as_bytes()) {
                found = Some(device);
            }
        }
        found
    }

    /// Why this token no longer opens the door, None when it does. For an answer
    /// that was a long time coming: a wait can outlive the device's place in the
    /// file.
    pub fn locked_out(&self, device: &Device) -> Option<&'static str> {
        match self.devices() {
            Err(_) => Some(UNREADABLE),
            Ok(Some(all)) if all.iter().any(|d| d.is(device)) => None,
            Ok(_) => Some(NO_ACCESS),
        }
    }

    /// Drop the owners of sessions that ended or expired, then run `f` on the
    /// rest. The sessions lock is held throughout: a session opened meanwhile
    /// must not look ended.
    async fn with_owners<T>(&self, f: impl FnOnce(&mut HashMap<String, String>) -> T) -> T {
        let live = self.sessions.sessions.read().await;
        let mut owners = self.owners.lock().unwrap();
        owners.retain(|id, _| live.contains_key(id.as_str()));
        f(&mut owners)
    }

    /// Note who opened this session, and close the device's oldest ones over the
    /// limit.
    async fn opened(&self, id: &str, device: String) {
        let too_many = self
            .with_owners(|owners| {
                owners.insert(id.to_string(), device.clone());
                let mut by_age = self.by_age.lock().unwrap();
                by_age.retain(|id| owners.contains_key(id));
                by_age.push(id.to_string());
                let mut own = by_age.clone();
                own.retain(|id| owners.get(id) == Some(&device));
                own.truncate(own.len().saturating_sub(SESSIONS_PER_DEVICE));
                own
            })
            .await;
        for id in too_many {
            let _ = self.sessions.close_session(&id.into()).await;
        }
    }

    async fn owns(&self, device: &Device, session: &HeaderValue) -> bool {
        let Ok(id) = session.to_str() else {
            return false;
        };
        self.with_owners(|owners| owners.get(id) == Some(&device.name))
            .await
    }

    /// The first reader for a new request, None when the session has its id in
    /// use.
    fn ask(self: &Arc<Self>, device: &Device, session: &str, call: &Rpc) -> Option<Reader> {
        let mut all = self.asked.lock().unwrap();
        let same = |a: &Asked| a.session == session && a.id == call.id && a.readers > 0;
        if all.open.values().any(same) {
            return None;
        }
        let key = all.open.last_key_value().map_or(0, |(key, _)| key + 1);
        let asked = Asked {
            device: device.name.clone(),
            session: session.to_string(),
            id: call.id.clone(),
            calls: call.calls,
            stream: None,
            seen: 0,
            readers: 1,
            responses: 0,
            answered: false,
            unread: false,
        };
        all.open.insert(key, asked);
        Some(Reader {
            remote: self.clone(),
            key,
            numbered: false,
        })
    }

    /// One more reader for a stream that a client comes back for, Err with what
    /// to answer without rmcp. rmcp takes the stream away from who reads it
    /// before it looks at the index. With one that never was, the stream then
    /// ends for everybody while the call goes on, and its id would look free. So
    /// only an event that came gets there, of a stream that is still read.
    fn resume(self: &Arc<Self>, session: &str, index: u64, stream: u64) -> Result<Reader, String> {
        let mut all = self.asked.lock().unwrap();
        let this = |a: &Asked| a.session == session && a.stream == Some(stream);
        if let Some((key, asked)) = all.open.iter_mut().find(|(_, a)| this(a)) {
            if asked.readers == 0 || index > asked.seen {
                return Err(asked.missed(index));
            }
            asked.readers += 1;
            return Ok(Reader {
                remote: self.clone(),
                key: *key,
                numbered: true,
            });
        }
        let over = all.over.iter().find(|a| this(a));
        Err(over.map_or(String::new(), |a| a.missed(index)))
    }

    /// One audit line at once, then at most one a minute with the count since,
    /// until a minute passes without a refusal.
    fn log_refusal(self: &Arc<Self>) {
        {
            let mut refused = self.refused.lock().unwrap();
            if let Some(n) = refused.as_mut() {
                *n += 1;
                return;
            }
            *refused = Some(0);
        }
        self.audit_refusals(1);
        let interval = seconds("ORG_RELAY_TEST_REFUSAL_LOG_S", REFUSAL_LOG_S);
        let remote = self.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(interval).await;
                let n = {
                    let mut refused = remote.refused.lock().unwrap();
                    let n = refused.unwrap_or(0);
                    *refused = (n > 0).then_some(0);
                    n
                };
                if n == 0 {
                    return;
                }
                remote.audit_refusals(n);
            }
        });
    }

    fn audit_refusals(&self, count: u64) {
        let config_error = match self.devices() {
            Ok(Some(_)) => None,
            Ok(None) => Some("the file is gone".to_string()),
            Err(e) => Some(e),
        };
        queue::log_event(
            "audit",
            json!({"event": "remote_refused", "count": count, "config_error": config_error}),
        );
    }
}

/// In front of everything on the remote listener, unknown paths included.
async fn gate(
    State(remote): State<Arc<Remote>>,
    ConnectInfo(line): ConnectInfo<Line>,
    req: Request,
    next: Next,
) -> Response {
    let Some(device) = remote.login(req.headers()) else {
        remote.log_refusal();
        return StatusCode::UNAUTHORIZED.into_response();
    };
    remote.logged_in(line, &device);
    if !host_matches(req.headers(), &remote.host) || req.headers().contains_key(header::ORIGIN) {
        return StatusCode::FORBIDDEN.into_response();
    }
    // A session belongs to the device that opened it. rmcp would let anybody
    // with the id resume its streams, and routes answers by JSON-RPC id, so a
    // second device inside it could receive the first one's mail. Another
    // device's session gets the answer of one that never existed.
    let session = req.headers().get(HEADER_SESSION_ID).cloned();
    if let Some(id) = &session {
        if !remote.owns(&device, id).await {
            return (StatusCode::NOT_FOUND, "Not Found: Session not found").into_response();
        }
    }
    let Some(ticket) = remote.enter(Open::Response, &device) else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let (mut req, call) = match slim(req).await {
        Ok(slim) => slim,
        Err((status, why)) => return (status, json!({"error": why}).to_string()).into_response(),
    };
    let mut reader = None;
    if let Some(session) = session.as_ref().and_then(|v| v.to_str().ok()) {
        // First what rmcp goes by: a GET is one whatever its body says.
        if req.method() == Method::GET {
            let last = req.headers().get("last-event-id");
            if let Some(last) = last.map(|l| l.to_str().ok().and_then(event_id)) {
                let back = match last {
                    Some((index, Some(stream))) => remote.resume(session, index, stream).map(Some),
                    // The standing stream: rmcp opens it as well without an index.
                    Some((_, None)) => {
                        req.headers_mut().remove("last-event-id");
                        Ok(None)
                    }
                    None => Err(String::new()),
                };
                match back {
                    Ok(more) => reader = more,
                    Err(instead) => {
                        let events = [(header::CONTENT_TYPE, "text/event-stream")];
                        return (events, instead).into_response();
                    }
                }
            }
        } else if let Some(call) = call {
            reader = remote.ask(&device, session, &call);
            if reader.is_none() {
                let why = "this id is in use: an earlier request of the session has it";
                let error = json!({"jsonrpc": "2.0", "id": call.id,
                    "error": {"code": -32600, "message": why}});
                let json = [(header::CONTENT_TYPE, "application/json")];
                return (StatusCode::BAD_REQUEST, json, error.to_string()).into_response();
            }
        }
    }
    let name = device.name.clone();
    req.extensions_mut().insert(device);
    let answer = async move {
        let response = next.run(req).await;
        if session.is_none() {
            let opened = response.headers().get(HEADER_SESSION_ID);
            if let Some(id) = opened.and_then(|v| v.to_str().ok()) {
                remote.opened(id, name).await;
            }
        }
        response.map(|body| {
            // Only a stream has no length.
            let body = match body.size_hint().exact() {
                Some(_) => body,
                None => Body::new(Pumped::new(body, reader)),
            };
            Body::new(TicketBody {
                body,
                _ticket: ticket,
            })
        })
    };
    finish(answer).await
}

/// What the rest of the process gets of a request: a copy without the token and
/// without what nobody reads, and only if it is small, in memory too. A wait
/// keeps its request for up to an hour, and a slice of what the connection
/// read would keep all of that. With it comes what names it, if it is a request
/// of JSON-RPC. Err is why not, with the status for it.
async fn slim(req: Request) -> Result<(Request, Option<Rpc>), (StatusCode, &'static str)> {
    let too_large = |why| Err((StatusCode::PAYLOAD_TOO_LARGE, why));
    let (mut head, mut body) = req.into_parts();
    let mut headers = HeaderMap::new();
    let mut bytes = head.uri.path().len();
    for name in [
        "host",
        "accept",
        "content-type",
        "last-event-id",
        "mcp-session-id",
        "mcp-protocol-version",
        "mcp-method",
        "mcp-name",
    ] {
        for value in head.headers.get_all(name) {
            bytes += value.len();
            if let Ok(copy) = HeaderValue::from_bytes(value.as_bytes()) {
                headers.append(name, copy);
            }
        }
    }
    if bytes > MAX_HEAD {
        let why = "the path and headers are too long";
        return Err((StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE, why));
    }
    let Ok(uri) = head.uri.path().parse() else {
        return Err((StatusCode::BAD_REQUEST, "no such path"));
    };
    (head.uri, head.headers) = (uri, headers);

    let long = "the request is longer than 256 KiB; a body from a device may have 128 KiB";
    if body.size_hint().lower() > 4 * SEND_REQUEST as u64 {
        return too_large(long);
    }
    // A client that is still writing does not see an answer, so what is too
    // long is read and dropped, up to the size refused above.
    let (mut text, mut read) = (Vec::new(), 0);
    while let Some(frame) = poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await {
        let Ok(frame) = frame else {
            return Err((StatusCode::BAD_REQUEST, "the request broke off"));
        };
        let part = frame.into_data().unwrap_or_default();
        read += part.len();
        if read > 4 * SEND_REQUEST {
            break;
        }
        if read <= SEND_REQUEST {
            text.extend_from_slice(&part);
        }
    }
    if read > SEND_REQUEST {
        return too_large(long);
    }
    let (branches, commas) = structure(&text);
    if branches > MAX_BRANCHES || commas > MAX_COMMAS {
        return too_large("the JSON of this request has too many parts");
    }
    let mut rpc = None;
    if head.uri.path() != "/send" {
        let call: Value = serde_json::from_slice(&text).unwrap_or_default();
        let sends = call["method"] == "tools/call" && call["params"]["name"] == "relay_send";
        if text.len() > OTHER_REQUEST && !sends {
            return too_large("a request that sends no message may have 32 KiB");
        }
        let id = call.get("id").filter(|_| call.get("method").is_some());
        let token = call.pointer("/params/_meta/progressToken");
        if !id.into_iter().chain(token).all(short_id) {
            let why = "an id or a progress token is a whole number or a text of at most 128 bytes";
            return Err((StatusCode::BAD_REQUEST, why));
        }
        rpc = id.map(|id| Rpc {
            id: id.clone(),
            calls: call["method"] == "tools/call",
        });
        // rmcp gets what was looked at here, not the text it came from: a key
        // that is in there twice must not mean something else to it.
        if !call.is_null() {
            text = call.to_string().into_bytes();
        }
    }
    text.shrink_to_fit();
    Ok((Request::from_parts(head, Body::from(text)), rpc))
}

/// What the gate has to know of a request of JSON-RPC.
struct Rpc {
    id: Value,
    calls: bool,
}

fn short_id(id: &Value) -> bool {
    id.is_i64() || id.as_str().is_some_and(|id| id.len() <= MAX_ID)
}

/// How many brackets and colons, and how many commas, this JSON has outside its
/// strings.
fn structure(json: &[u8]) -> (usize, usize) {
    let (mut branches, mut commas) = (0, 0);
    let (mut in_string, mut escaped) = (false, false);
    for b in json {
        match b {
            _ if escaped => escaped = false,
            b'\\' if in_string => escaped = true,
            b'"' => in_string = !in_string,
            _ if in_string => {}
            b'{' | b'[' | b':' => branches += 1,
            b',' => commas += 1,
            _ => {}
        }
    }
    (branches, commas)
}

/// The stream of an answer, read as fast as it comes. A session of rmcp does
/// nothing else while one of its streams is not read, and the answers of its
/// other calls would wait there, where no limit counts them.
///
/// The stream of a request in a session is read to its end, also when the client
/// is gone: that is how the gate knows when the id is free. What comes is then
/// dropped. It ends with the call it belongs to, which has a place in Open and a
/// timeout, and with the session.
struct Pumped {
    events: mpsc::UnboundedReceiver<Result<Bytes, axum::Error>>,
    waiting: Arc<AtomicUsize>,
    responding: Option<Responding>,
}

impl Pumped {
    fn new(mut body: Body, mut reader: Option<Reader>) -> Self {
        let (tx, events) = mpsc::unbounded_channel();
        let waiting = Arc::new(AtomicUsize::new(0));
        let sum = waiting.clone();
        let responding = reader.as_ref().map(Reader::response);
        // It comes back for this stream, whose first event is long gone.
        let again = reader.as_ref().is_some_and(|r| r.numbered);
        tokio::spawn(async move {
            // False when the client gets no more.
            let give = |event: Bytes| {
                let slow = sum.load(Ordering::Relaxed) > WAITING_BYTES;
                let event = match slow {
                    true => Err(axum::Error::new("the client reads too slowly")),
                    false => Ok(event),
                };
                sum.fetch_add(event.as_ref().map_or(0, Bytes::len), Ordering::Relaxed);
                tx.send(event).is_ok() && !slow
            };
            let mut answer = None;
            loop {
                let to_its_end = reader.as_ref().is_some_and(|r| r.numbered);
                let frame = tokio::select! {
                    // What is there first: the first event has the number.
                    biased;
                    frame = poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)) => frame,
                    _ = tx.closed(), if !to_its_end => return,
                };
                let event = match frame {
                    Some(Ok(frame)) => frame.into_data().unwrap_or_default(),
                    Some(Err(_)) | None => break,
                };
                if let Some(reader) = &mut reader {
                    reader.note(&event);
                    if is_answer(&event) {
                        reader.change(|asked| (asked.answered, asked.unread) = (true, true));
                        answer = Some(event);
                        continue;
                    }
                }
                if !give(event) && !reader.as_ref().is_some_and(|r| r.numbered) {
                    return;
                }
            }
            if again && answer.is_none() {
                if let Some(reader) = &reader {
                    answer = reader.lost().await;
                }
            }
            // The id is free before the client has the answer: it may ask on.
            drop(reader);
            if let Some(answer) = answer {
                give(answer);
            }
        });
        Pumped {
            events,
            waiting,
            responding,
        }
    }
}

impl HttpBody for Pumped {
    type Data = Bytes;
    type Error = axum::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, axum::Error>>> {
        let event = std::task::ready!(self.events.poll_recv(cx));
        if let Some(Ok(bytes)) = &event {
            self.waiting.fetch_sub(bytes.len(), Ordering::Relaxed);
        }
        if let Some(responding) = &mut self.responding {
            match &event {
                Some(Ok(bytes)) => responding.brought |= is_answer(bytes),
                None if responding.brought => responding.change(|asked| asked.unread = false),
                _ => {}
            }
        }
        Poll::Ready(event.map(|e| e.map(Frame::data)))
    }
}

/// Run this to its end even when the client hangs up. rmcp makes the session
/// before it answers, so a client gone in between would leave one that belongs
/// to nobody. In a session it makes the stream before it takes the request in, and
/// a stream without a request never ends. Any other request gets the same few
/// seconds, and is then dropped as it would have been at once.
async fn finish(answer: impl Future<Output = Response> + Send + 'static) -> Response {
    struct Abandon(AbortHandle);
    impl Drop for Abandon {
        fn drop(&mut self) {
            let task = self.0.clone();
            if !task.is_finished() {
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_secs(10)).await;
                    task.abort();
                });
            }
        }
    }
    let task = tokio::spawn(answer);
    let _abandon = Abandon(task.abort_handle());
    task.await
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

/// Take out of relay_status what says where things are on this machine.
pub fn trim_status(status: &mut Value) {
    for (parent, key) in [("", "db"), ("/build", "source_dir"), ("/nudge", "helper")] {
        if let Some(o) = status.pointer_mut(parent).and_then(Value::as_object_mut) {
            o.remove(key);
        }
    }
}

fn router(path: PathBuf, local_port: u16, host: String) -> (axum::Router, Arc<Remote>) {
    async fn health() -> impl IntoResponse {
        (
            [(header::CONTENT_TYPE, "application/json")],
            json!({"status": "ok", "version": crate::VERSION}).to_string(),
        )
    }
    async fn send(Extension(device): Extension<Device>, body: String) -> impl IntoResponse {
        crate::send_message(body, Some(&device)).await
    }

    // Its own session manager: a session of the local listener is unknown here.
    let mut sessions = crate::session_manager();
    // rmcp keeps the answers of a session for a client that comes back for
    // them: each for a time after it was read, and the last few that found no
    // request to go to. Here a client that lost one is told so (lost_answer).
    sessions.session_config.completed_cache_ttl = Duration::ZERO;
    sessions.session_config.channel_capacity = 1;
    let sessions = Arc::new(sessions);
    let remote = Arc::new(Remote::new(
        path,
        local_port,
        host.clone(),
        sessions.clone(),
    ));
    let for_server = remote.clone();
    let service = StreamableHttpService::new(
        move || Ok(RelayServer::for_devices(for_server.clone())),
        sessions,
        StreamableHttpServerConfig::default()
            .with_allowed_hosts([host])
            .enforce_origin_validation(),
    );
    let router = axum::Router::new()
        .nest_service("/mcp", service)
        .route("/health", get(health))
        .route("/send", post(send))
        .layer(from_fn_with_state(remote.clone(), gate));
    (router, remote)
}

async fn serve(
    listener: TcpListener,
    (router, remote): (axum::Router, Arc<Remote>),
) -> io::Result<()> {
    let listener = Limited {
        listener,
        places: Arc::new(Semaphore::new(CONNECTIONS)),
        remote,
    };
    axum::serve(
        listener,
        router.into_make_service_with_connect_info::<Line>(),
    )
    .with_graceful_shutdown(crate::shutdown_signal())
    .await
}

/// Open the remote listener if remote.json asks for one. Whatever goes wrong
/// here is one line on stderr; the local listener does not depend on it.
pub async fn start(local_port: u16) {
    let path = queue::obs_dir().join("remote.json");
    let off = |why: String| eprintln!("org-relay: remote access OFF, {}: {why}", path.display());
    let config = match load(&path, local_port) {
        Ok(Some(config)) => config,
        Ok(None) => return,
        Err(e) => return off(e),
    };
    let addr = format!("127.0.0.1:{}", config.port);
    let listener = match TcpListener::bind(&addr).await {
        Ok(listener) => listener,
        Err(e) => return off(format!("bind {addr} failed: {e}")),
    };
    eprintln!(
        "org-relay: remote access on http://{addr} for {} device(s)",
        config.devices.len()
    );
    let router = router(path, local_port, config.host);
    tokio::spawn(async move {
        if let Err(e) = serve(listener, router).await {
            eprintln!("org-relay: remote listener error: {e}");
        }
    });
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn device(name: &str) -> Device {
        Device {
            name: name.into(),
            token: "0123456789abcdef0123456789abcdef".into(),
        }
    }

    pub(crate) fn remote(sessions: Arc<LocalSessionManager>) -> Remote {
        Remote::new(PathBuf::new(), 0, String::new(), sessions)
    }

    /// For the tests that count the slots, which all of them share.
    static COUNTING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    #[tokio::test]
    async fn a_send_that_waits_for_its_turn_holds_no_slot() {
        let _one = COUNTING.lock().await;
        let turn = SENDING.lock().await;
        let laptop = device("laptop");
        let args = json!({"sender": "a@laptop", "to": "b", "kind": "peer", "body": "x"});
        let mut sends: Vec<_> = (0..40)
            .map(|_| Box::pin(run(&laptop, "relay_send", args.clone())))
            .collect();
        for send in &mut sends {
            let soon = Duration::from_millis(1);
            assert!(tokio::time::timeout(soon, send).await.is_err());
        }
        assert_eq!(BOUNDS.slots.available_permits(), DB_AT_ONCE);
        drop(sends);
        drop(turn);
    }

    /// Every wait of a device can wake at the same moment.
    #[tokio::test]
    async fn a_device_waits_for_one_of_the_few_database_slots() {
        let _one = COUNTING.lock().await;
        let all = BOUNDS.slots.acquire_many(DB_AT_ONCE as u32).await.unwrap();
        let short = Duration::from_millis(200);
        // The wait writes an audit line; not into the real stream.
        let dir = std::env::temp_dir().join(format!("org-relay-slots-{}", std::process::id()));
        std::env::set_var("ORG_RELAY_DB", dir.join("relay.db"));
        // Without the slots it would be over after its second.
        let args = json!({"agent": "slot-probe@laptop", "timeout_s": 1});
        let laptop = device("laptop");
        let call = run(&laptop, "relay_inbox", args.clone());
        assert!(tokio::time::timeout(short, call).await.is_err());
        let wait = queue::op_await(&args, true, Some(&BOUNDS));
        let long = Duration::from_secs(3);
        assert!(tokio::time::timeout(long, wait).await.is_err());
        drop(all);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn the_token_does_not_go_on_with_the_request() {
        let request = Request::builder()
            .uri("/mcp?token=in-the-query")
            .header("Authorization", "Bearer in-the-header")
            .header("Cookie", "in-the-cookie")
            .header("Mcp-Session-Id", "kept");
        let request = request.body(Body::from("{}")).unwrap();
        let (request, _) = slim(request).await.unwrap();
        let left: Vec<&str> = request.headers().keys().map(|k| k.as_str()).collect();
        assert_eq!(left, ["mcp-session-id"]);
        assert_eq!(request.uri(), "/mcp");
    }

    /// 100 events of 10 KB, all there at once.
    struct Events(usize);

    impl HttpBody for Events {
        type Data = Bytes;
        type Error = axum::Error;

        fn poll_frame(
            mut self: Pin<&mut Self>,
            _: &mut Context<'_>,
        ) -> Poll<Option<Result<Frame<Bytes>, axum::Error>>> {
            self.0 += 1;
            let event = Frame::data(Bytes::from(vec![b'x'; 10_000]));
            Poll::Ready((self.0 <= 100).then_some(Ok(event)))
        }
    }

    #[tokio::test]
    async fn what_waits_for_a_client_that_does_not_read_has_a_limit() {
        let mut unread = Pumped::new(Body::new(Events(0)), None);
        tokio::time::sleep(Duration::from_millis(200)).await;
        let mut bytes = 0;
        let end = loop {
            match poll_fn(|cx| Pin::new(&mut unread).poll_frame(cx)).await {
                Some(Ok(event)) => bytes += event.into_data().unwrap().len(),
                end => break end,
            }
        };
        assert!(matches!(end, Some(Err(_))), "cut off after {bytes} bytes");
        assert!((WAITING_BYTES..WAITING_BYTES + 10_000).contains(&bytes));
    }

    #[tokio::test]
    async fn a_request_is_finished_after_its_client_is_gone() {
        let (tell, told) = oneshot::channel();
        let answer = finish(async {
            tokio::time::sleep(Duration::from_millis(100)).await;
            tell.send(()).unwrap();
            StatusCode::OK.into_response()
        });
        let gone = tokio::time::timeout(Duration::from_millis(10), answer).await;
        assert!(gone.is_err());
        let told = tokio::time::timeout(Duration::from_secs(5), told).await;
        assert!(told.unwrap().is_ok());
    }

    /// The client hangs up when rmcp has made the session and the gate does not
    /// know it yet. The lock on the sessions is fair, so this test can stand
    /// between the two.
    #[tokio::test]
    async fn a_session_has_an_owner_though_its_client_hung_up() {
        let dir = std::env::temp_dir().join(format!("org-relay-owner-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("remote.json");
        let token = device("laptop").token;
        let config = json!({"port": 1, "host": "relay.test", "devices": {"laptop": token}});
        std::fs::write(&path, config.to_string()).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let (router, remote) = router(path, 0, "relay.test".into());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(serve(listener, (router, remote.clone())));
        let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "test", "version": "1"}}})
        .to_string();
        let request = format!(
            "POST /mcp HTTP/1.1\r\nHost: relay.test\r\nAuthorization: Bearer {token}\r\n\
             Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n\
             Content-Length: {}\r\n\r\n{init}",
            init.len()
        );
        let moment = Duration::from_millis(500);

        let before = remote.sessions.sessions.read().await;
        let mut client = std::net::TcpStream::connect(addr).unwrap();
        std::io::Write::write_all(&mut client, request.as_bytes()).unwrap();
        tokio::time::sleep(moment).await;
        let mut between = Box::pin(remote.sessions.sessions.write());
        assert!(tokio::time::timeout(moment, &mut between).await.is_err());
        drop(before);
        let made = between.await;
        assert_eq!(made.len(), 1, "rmcp has made it");
        drop(client);
        tokio::time::sleep(moment).await;
        drop(made);
        let mut owned = 0;
        for _ in 0..50 {
            owned = remote.with_owners(|owners| owners.len()).await;
            if owned == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        server.abort();
        let _ = std::fs::remove_dir_all(dir);
        assert_eq!(owned, 1);
    }

    #[test]
    fn the_structure_of_json_is_what_is_outside_its_strings() {
        for (json, want) in [
            (r#"{"a":[1,2,{}]}"#, (4, 2)),
            (r#""{[:,""#, (0, 0)),
            (r#"["\"{,","\\",{"#, (2, 2)),
        ] {
            assert_eq!(structure(json.as_bytes()), want, "{json}");
        }
    }

    #[test]
    fn qualify_rewrites_the_callers_own_name_and_only_that() {
        let laptop = device("laptop");
        let qualify = |tool: &str, mut args: Value| laptop.qualify(tool, &mut args).map(|()| args);
        for (tool, key) in [
            ("relay_send", "sender"),
            ("relay_inbox", "agent"),
            ("relay_consume", "agent"),
            ("relay_await", "agent"),
        ] {
            for given in ["orch-foo", " orch-foo ", "orch-foo@laptop"] {
                let out = qualify(tool, json!({key: given, "to": "orch-bar"}));
                let want = json!({key: "orch-foo@laptop", "to": "orch-bar"});
                assert_eq!(out, Ok(want), "{tool} {given:?}");
            }
            for given in ["orch-foo@phone", "orch-foo@phone@laptop", "@laptop", "a b"] {
                let out = qualify(tool, json!({key: given}));
                assert!(out.is_err(), "{tool} {given:?}");
            }
        }
        // Left to the tool, which refuses each of these.
        for args in [
            json!({}),
            json!({"agent": 1}),
            json!({"agent": " "}),
            json!([]),
        ] {
            assert_eq!(qualify("relay_inbox", args.clone()), Ok(args));
        }
        assert!(qualify("relay_audit_tail", json!({})).is_err());
    }

    #[test]
    fn tokens_compare_by_every_byte_and_the_length() {
        assert!(same_token(b"abcd", b"abcd"));
        for wrong in ["", "a", "abc", "abce", "xbcd", "abcda", "abcdabcd"] {
            assert!(!same_token(wrong.as_bytes(), b"abcd"), "{wrong:?}");
        }
    }

    #[tokio::test]
    async fn the_owner_of_a_session_is_forgotten_when_it_ends() {
        let sessions = Arc::new(LocalSessionManager::default());
        let remote = remote(sessions.clone());
        let (id, _transport) = sessions.create_session().await.unwrap();
        let header = HeaderValue::from_str(&id).unwrap();
        remote
            .with_owners(|owners| owners.insert(id.to_string(), "laptop".into()))
            .await;
        assert!(remote.owns(&device("laptop"), &header).await);
        assert!(!remote.owns(&device("phone"), &header).await);
        sessions.close_session(&id).await.unwrap();
        assert!(!remote.owns(&device("laptop"), &header).await);
        assert!(remote.owners.lock().unwrap().is_empty());
    }
}
