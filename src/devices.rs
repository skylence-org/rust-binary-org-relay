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

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::extract::{Request, State};
use axum::http::uri::Authority;
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::middleware::{from_fn_with_state, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::Extension;
use rmcp::transport::common::http_header::HEADER_SESSION_ID;
use rmcp::transport::streamable_http_server::{
    session::local::LocalSessionManager, StreamableHttpServerConfig, StreamableHttpService,
};
use serde_json::{json, Value};

use crate::queue::{self, OpError};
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

const MIN_TOKEN_LEN: usize = 32;
const REFUSAL_LOG_INTERVAL: Duration = Duration::from_secs(60);

/// A device whose token came with this request. No Debug on purpose: it holds
/// the token.
#[derive(Clone)]
pub struct Device {
    pub name: String,
    token: String,
}

impl Device {
    /// Refuse a tool that is not for devices, and make the caller's own name
    /// (`sender`, `agent`) name@device. `to` stays as it is: without a suffix it is
    /// a name on this machine. A missing name is left to the tool to report.
    pub fn qualify(&self, tool: &str, args: &Value) -> Result<Value, String> {
        if !TOOLS.contains(&tool) {
            return Err(format!("{tool} is not available to a remote device"));
        }
        let mut args = args.clone();
        let key = match tool {
            "relay_send" => "sender",
            "relay_inbox" | "relay_consume" | "relay_await" => "agent",
            _ => return Ok(args),
        };
        let Some(given) = args.get(key).and_then(Value::as_str).map(str::trim) else {
            return Ok(args);
        };
        if given.is_empty() {
            return Ok(args);
        }
        let suffix = format!("@{}", self.name);
        let bare = given.strip_suffix(&suffix).unwrap_or(given);
        if bare.is_empty() || !bare.bytes().all(|b| b.is_ascii_graphic() && b != b'@') {
            return Err(format!(
                "{key} {given:?} is not a name on this device: use name or name{suffix}"
            ));
        }
        args[key] = json!(format!("{bare}{suffix}"));
        Ok(args)
    }
}

/// A tool that works on the database, for a device. The arguments come from
/// qualify.
pub async fn run(_device: &Device, tool: &str, args: Value) -> Result<Value, String> {
    let tool = tool.to_string();
    tokio::task::spawn_blocking(move || queue::op_sync(&tool, &args))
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
fn host_matches(headers: &HeaderMap, host: &str) -> bool {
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
    /// Refused logins since the last audit line; None = no line in the last
    /// minute.
    refused: Mutex<Option<u64>>,
}

impl Remote {
    /// The devices right now. Any problem with the file means nobody.
    fn devices(&self) -> Result<Vec<Device>, String> {
        match load(&self.path, self.local_port) {
            Ok(Some(config)) => Ok(config.devices),
            Ok(None) => Err("the file is gone".into()),
            Err(e) => Err(e),
        }
    }

    fn login(&self, headers: &HeaderMap) -> Option<Device> {
        let presented = bearer(headers)?;
        let mut found = None;
        for device in self.devices().ok()? {
            if same_token(presented, device.token.as_bytes()) {
                found = Some(device);
            }
        }
        found
    }

    /// Whether this token still opens the door. For an answer that was a long
    /// time coming: a wait can outlive the device's place in the file.
    pub fn still_knows(&self, device: &Device) -> bool {
        self.devices().is_ok_and(|all| {
            all.iter()
                .any(|d| d.name == device.name && d.token == device.token)
        })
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

    async fn owns(&self, device: &Device, session: &HeaderValue) -> bool {
        let Ok(id) = session.to_str() else {
            return false;
        };
        self.with_owners(|owners| owners.get(id) == Some(&device.name))
            .await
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
        let remote = self.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(REFUSAL_LOG_INTERVAL).await;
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
        queue::log_event(
            "audit",
            json!({"event": "remote_refused", "count": count, "config_error": self.devices().err()}),
        );
    }
}

/// In front of everything on the remote listener, unknown paths included.
async fn gate(State(remote): State<Arc<Remote>>, mut req: Request, next: Next) -> Response {
    let Some(device) = remote.login(req.headers()) else {
        remote.log_refusal();
        return StatusCode::UNAUTHORIZED.into_response();
    };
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
    let name = device.name.clone();
    req.extensions_mut().insert(device);
    let response = next.run(req).await;
    if session.is_none() {
        let opened = response.headers().get(HEADER_SESSION_ID);
        if let Some(id) = opened.and_then(|v| v.to_str().ok()) {
            remote
                .with_owners(|owners| owners.insert(id.to_string(), name))
                .await;
        }
    }
    response
}

/// Take out of relay_status what says where things are on this machine.
pub fn trim_status(status: &mut Value) {
    for (parent, key) in [("", "db"), ("/build", "source_dir"), ("/nudge", "helper")] {
        if let Some(o) = status.pointer_mut(parent).and_then(Value::as_object_mut) {
            o.remove(key);
        }
    }
}

fn router(path: PathBuf, local_port: u16, host: String) -> axum::Router {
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
    let sessions = crate::session_manager();
    let remote = Arc::new(Remote {
        path,
        local_port,
        host: host.clone(),
        sessions: sessions.clone(),
        owners: Mutex::default(),
        refused: Mutex::default(),
    });
    let for_server = remote.clone();
    let service = StreamableHttpService::new(
        move || Ok(RelayServer::for_devices(for_server.clone())),
        sessions,
        StreamableHttpServerConfig::default()
            .with_allowed_hosts([host])
            .enforce_origin_validation(),
    );
    axum::Router::new()
        .nest_service("/mcp", service)
        .route("/health", get(health))
        .route("/send", post(send))
        .layer(crate::body_limit())
        .layer(from_fn_with_state(remote, gate))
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
    let listener = match tokio::net::TcpListener::bind(&addr).await {
        Ok(listener) => listener,
        Err(e) => return off(format!("bind {addr} failed: {e}")),
    };
    eprintln!(
        "org-relay: remote access on http://{addr} for {} device(s)",
        config.devices.len()
    );
    let router = router(path, local_port, config.host);
    tokio::spawn(async move {
        if let Err(e) = axum::serve(listener, router)
            .with_graceful_shutdown(crate::shutdown_signal())
            .await
        {
            eprintln!("org-relay: remote listener error: {e}");
        }
    });
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use rmcp::transport::streamable_http_server::session::SessionManager;

    pub(crate) fn device(name: &str) -> Device {
        Device {
            name: name.into(),
            token: "0123456789abcdef0123456789abcdef".into(),
        }
    }

    pub(crate) fn remote(sessions: Arc<LocalSessionManager>) -> Remote {
        Remote {
            path: PathBuf::new(),
            local_port: 0,
            host: String::new(),
            sessions,
            owners: Mutex::default(),
            refused: Mutex::default(),
        }
    }

    #[test]
    fn qualify_rewrites_the_callers_own_name_and_only_that() {
        let laptop = device("laptop");
        for (tool, key) in [
            ("relay_send", "sender"),
            ("relay_inbox", "agent"),
            ("relay_consume", "agent"),
            ("relay_await", "agent"),
        ] {
            for given in ["orch-foo", " orch-foo ", "orch-foo@laptop"] {
                let out = laptop.qualify(tool, &json!({key: given, "to": "orch-bar"}));
                let want = json!({key: "orch-foo@laptop", "to": "orch-bar"});
                assert_eq!(out, Ok(want), "{tool} {given:?}");
            }
            for given in ["orch-foo@phone", "orch-foo@phone@laptop", "@laptop", "a b"] {
                let out = laptop.qualify(tool, &json!({key: given}));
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
            assert_eq!(laptop.qualify("relay_inbox", &args), Ok(args));
        }
        assert!(laptop.qualify("relay_audit_tail", &json!({})).is_err());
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
