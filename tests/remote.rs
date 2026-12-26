//! The listener for a second device (#52), black box: the real binary on its
//! own two ports with its own database. Requests are written by hand over
//! HTTP/1.0 so that a header can be missing, doubled or wrong, and so that the
//! end of an answer is the end of the connection.

use std::io::{ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const HOST: &str = "relay.example.test";
const LAPTOP: &str = "laptop-0123456789abcdef0123456789abcdef";
const PHONE: &str = "phone-0123456789abcdef0123456789abcdef";
const GOOD: &str = r#"{"port":$PORT,"host":"relay.example.test","devices":{
    "laptop":"laptop-0123456789abcdef0123456789abcdef",
    "phone":"phone-0123456789abcdef0123456789abcdef"}}"#;
const ONLY_PHONE: &str = r#"{"port":$PORT,"host":"relay.example.test","devices":{
    "phone":"phone-0123456789abcdef0123456789abcdef"}}"#;
const NEW_LAPTOP: &str = "newer-0123456789abcdef0123456789abcdef";
const NEW_TOKEN: &str = r#"{"port":$PORT,"host":"relay.example.test","devices":{
    "laptop":"newer-0123456789abcdef0123456789abcdef",
    "phone":"phone-0123456789abcdef0123456789abcdef"}}"#;
/// For the tests that hold many sockets: one at a time, because a shell on
/// macOS gives this process 256 files too.
static MANY_SOCKETS: Mutex<()> = Mutex::new(());
const ROUTES: &[(&str, &str)] = &[
    ("POST", "/mcp"),
    ("GET", "/mcp"),
    ("DELETE", "/mcp"),
    ("POST", "/send"),
    ("GET", "/health"),
    ("GET", "/status"),
    ("GET", "/no-such-path"),
];
const DEVICE_TOOLS: &[&str] = &[
    "relay_await",
    "relay_consume",
    "relay_guide",
    "relay_inbox",
    "relay_send",
    "relay_status",
];

const BIN: &str = env!("CARGO_BIN_EXE_org-relay");

struct Relay {
    child: Option<Child>,
    dir: PathBuf,
    local: u16,
    remote: u16,
}

struct Answer {
    status: u16,
    head: String,
    body: String,
}

/// Ports below the ephemeral range, so that no client socket of a parallel
/// test takes one between this check and the daemon's bind.
fn free_port() -> u16 {
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let base = 20_000 + (std::process::id() % 8_000) as u16;
    loop {
        let port = base + NEXT.fetch_add(1, Ordering::Relaxed);
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
}

impl Relay {
    fn start(config: Option<&str>) -> Relay {
        Relay::start_with(config, |_| {})
    }

    fn start_with(config: Option<&str>, before: impl FnOnce(&Relay)) -> Relay {
        Relay::launch(config, before, Command::new(BIN))
    }

    fn launch(config: Option<&str>, before: impl FnOnce(&Relay), mut daemon: Command) -> Relay {
        let (local, remote) = (free_port(), free_port());
        let dir =
            std::env::temp_dir().join(format!("org-relay-i52-{}-{local}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut relay = Relay {
            child: None,
            dir,
            local,
            remote,
        };
        if let Some(text) = config {
            relay.configure(text);
        }
        before(&relay);
        let configured = relay.dir.join("remote.json").exists();
        let child = daemon
            .env("ORG_RELAY_PORT", local.to_string())
            .env("ORG_RELAY_DB", relay.dir.join("relay.db"))
            .env("ORG_RELAY_NUDGE", "0")
            .env_remove("ORG_RELAY_AUDIT")
            .stdout(Stdio::null())
            .stderr(std::fs::File::create(relay.dir.join("stderr")).unwrap())
            .spawn();
        relay.child = Some(child.unwrap());
        let deadline = Instant::now() + Duration::from_secs(20);
        while TcpStream::connect(("127.0.0.1", local)).is_err() {
            assert!(Instant::now() < deadline, "no daemon: {}", relay.stderr());
            std::thread::sleep(Duration::from_millis(50));
        }
        // The other port is bound after the local one. A line says so, or why not.
        let told = |log: &str| {
            let mut lines = log.split_inclusive('\n').filter(|l| l.ends_with('\n'));
            lines.any(|l| l.contains("remote access"))
        };
        while configured && !told(&relay.stderr()) {
            assert!(Instant::now() < deadline, "no word: {}", relay.stderr());
            std::thread::sleep(Duration::from_millis(50));
        }
        relay
    }

    fn configure(&self, text: &str) {
        let text = text
            .replace("$PORT", &self.remote.to_string())
            .replace("$LOCAL", &self.local.to_string());
        // As the README has it: a new file, then mv.
        std::fs::write(self.dir.join("new.json"), text).unwrap();
        self.mode_of("new.json", 0o600);
        std::fs::rename(self.dir.join("new.json"), self.dir.join("remote.json")).unwrap();
    }

    #[cfg(unix)]
    fn mode(&self, mode: u32) {
        self.mode_of("remote.json", mode);
    }

    #[cfg(unix)]
    fn mode_of(&self, file: &str, mode: u32) {
        use std::os::unix::fs::PermissionsExt;
        let to = std::fs::Permissions::from_mode(mode);
        std::fs::set_permissions(self.dir.join(file), to).unwrap();
    }
    #[cfg(not(unix))]
    fn mode_of(&self, _: &str, _: u32) {}

    fn stderr(&self) -> String {
        std::fs::read_to_string(self.dir.join("stderr")).unwrap_or_default()
    }

    fn audit(&self) -> Vec<Value> {
        let log = std::fs::read_to_string(self.dir.join("audit.jsonl")).unwrap_or_default();
        // The last line may be half written.
        let whole = log.split_inclusive('\n').filter(|l| l.ends_with('\n'));
        whole.map(|l| serde_json::from_str(l).unwrap()).collect()
    }

    /// The most memory the daemon has had, in MB.
    #[cfg(target_os = "linux")]
    fn peak_mb(&self) -> usize {
        let pid = self.child.as_ref().unwrap().id();
        let status = std::fs::read_to_string(format!("/proc/{pid}/status")).unwrap();
        let line = status.lines().find_map(|l| l.strip_prefix("VmHWM:"));
        let kb = line.unwrap().trim().trim_end_matches(" kB");
        kb.parse::<usize>().unwrap() / 1000
    }

    fn on_mac(&self) -> Client<'_> {
        Client::new(self, None)
    }

    fn device(&self, token: &'static str) -> Client<'_> {
        Client::new(self, Some(token))
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn http(port: u16, method: &str, path: &str, headers: &[(&str, &str)], body: &str) -> Answer {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(60)))
        .unwrap();
    let mut request = format!("{method} {path} HTTP/1.0\r\n");
    for (name, value) in headers {
        request += &format!("{name}: {value}\r\n");
    }
    if !headers.iter().any(|(name, _)| *name == "Content-Length") {
        request += &format!("Content-Length: {}\r\n", body.len());
    }
    let _ = stream.write_all(format!("{request}\r\n{body}").as_bytes());
    let mut raw = Vec::new();
    let _ = stream.read_to_end(&mut raw);
    let raw = String::from_utf8_lossy(&raw).into_owned();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
    Answer {
        status: head
            .split(' ')
            .nth(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(0),
        head: head.to_ascii_lowercase(),
        body: body.to_string(),
    }
}

/// Send a request and read the head of the answer only; the rest stays open.
fn begin(
    port: u16,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &str,
) -> (u16, TcpStream) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(30)))
        .unwrap();
    let mut request = format!("{method} {path} HTTP/1.0\r\n");
    for (name, value) in headers {
        request += &format!("{name}: {value}\r\n");
    }
    stream
        .write_all(format!("{request}Content-Length: {}\r\n\r\n{body}", body.len()).as_bytes())
        .unwrap();
    let mut head = Vec::new();
    let mut byte = [0];
    while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).unwrap_or(0) == 1 {
        head.push(byte[0]);
    }
    let head = String::from_utf8_lossy(&head).into_owned();
    let status = head.split(' ').nth(1).and_then(|s| s.parse().ok());
    (status.unwrap_or(0), stream)
}

/// The id of the first event on this stream: "0/" and the number of the stream.
fn first_event(stream: &mut TcpStream) -> String {
    let mut event = Vec::new();
    let mut byte = [0];
    while !event.ends_with(b"\n\n") && stream.read(&mut byte).unwrap_or(0) == 1 {
        event.push(byte[0]);
    }
    let event = String::from_utf8(event).unwrap();
    let id = event.lines().find_map(|l| l.strip_prefix("id: "));
    id.unwrap_or_else(|| panic!("no id in {event:?}"))
        .to_string()
}

/// How long a read of this stream may take. False when the other side has reset
/// it: then macOS takes no timeout any more, and a read does not wait.
fn read_within(stream: &TcpStream, time: Duration) -> bool {
    match stream.set_read_timeout(Some(time)) {
        Ok(()) => true,
        Err(e) if cfg!(target_os = "macos") && e.kind() == ErrorKind::InvalidInput => false,
        Err(e) => panic!("no timeout: {e}"),
    }
}

/// Whether the other side ends this stream within the time.
fn ends(stream: &mut TcpStream, within: Duration) -> bool {
    let deadline = Instant::now() + within;
    let mut some = [0; 1024];
    while let Some(left) = deadline.checked_duration_since(Instant::now()) {
        let left = left.max(Duration::from_millis(1));
        if !read_within(stream, left) || matches!(stream.read(&mut some), Ok(0)) {
            return true;
        }
    }
    false
}

fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(Instant::now() < deadline, "never: {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// An MCP client. With a session it speaks the old protocol, without one the
/// 2026-07-28 protocol, where every request stands alone.
struct Client<'a> {
    relay: &'a Relay,
    token: Option<&'static str>,
    session: Option<String>,
    tasks: bool,
}

impl<'a> Client<'a> {
    fn new(relay: &'a Relay, token: Option<&'static str>) -> Self {
        Client {
            relay,
            token,
            session: None,
            tasks: false,
        }
    }

    fn port(&self) -> u16 {
        match self.token {
            Some(_) => self.relay.remote,
            None => self.relay.local,
        }
    }

    fn http(&self, method: &str, path: &str, extra: &[(&str, &str)], body: &str) -> Answer {
        let bearer = format!("Bearer {}", self.token.unwrap_or_default());
        let mut headers = vec![
            (
                "Host",
                if self.token.is_some() {
                    HOST
                } else {
                    "localhost"
                },
            ),
            ("Content-Type", "application/json"),
            ("Accept", "application/json, text/event-stream"),
        ];
        if self.token.is_some() {
            headers.push(("Authorization", &bearer));
        }
        headers.extend(extra);
        http(self.port(), method, path, &headers, body)
    }

    fn capabilities(&self) -> Value {
        match self.tasks {
            true => json!({"extensions": {"io.modelcontextprotocol/tasks": {}}}),
            false => json!({}),
        }
    }

    fn with_tasks(mut self) -> Self {
        self.tasks = true;
        self
    }

    /// Open a session of the old protocol and read the guide in it.
    fn open(mut self) -> Self {
        let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": self.capabilities(),
            "clientInfo": {"name": "test", "version": "1"}}});
        let answer = self.http("POST", "/mcp", &[], &init.to_string());
        let id = answer
            .head
            .lines()
            .find_map(|l| l.strip_prefix("mcp-session-id: "));
        self.session = Some(id.expect("a session id").to_string());
        let ready = json!({"jsonrpc": "2.0", "method": "notifications/initialized"});
        assert_eq!(self.post(&ready).status, 202);
        self.call("relay_guide", json!({})).unwrap();
        self
    }

    fn post(&self, message: &Value) -> Answer {
        let session = self.session.as_deref().unwrap_or_default();
        self.http(
            "POST",
            "/mcp",
            &[("Mcp-Session-Id", session)],
            &message.to_string(),
        )
    }

    fn rpc(&self, method: &str, params: Value) -> Value {
        let answer = self.ask(method, params);
        let text = answer
            .body
            .lines()
            .filter_map(|l| l.strip_prefix("data: "))
            .rfind(|l| l.starts_with('{'))
            .unwrap_or(&answer.body);
        serde_json::from_str(text)
            .unwrap_or_else(|e| panic!("{method}: {e}: {} {}", answer.head, answer.body))
    }

    fn ask(&self, method: &str, mut params: Value) -> Answer {
        if self.session.is_some() {
            self.post(&json!({"jsonrpc": "2.0", "id": 7, "method": method, "params": params}))
        } else {
            let name = ["name", "taskId", "uri"]
                .iter()
                .find_map(|k| params[*k].as_str().map(str::to_string))
                .unwrap_or_default();
            params["_meta"] = json!({
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
                "io.modelcontextprotocol/clientCapabilities": self.capabilities()});
            let message = json!({"jsonrpc": "2.0", "id": 7, "method": method, "params": params});
            let mut headers = vec![
                ("MCP-Protocol-Version", "2026-07-28"),
                ("Mcp-Method", method),
            ];
            if !name.is_empty() {
                headers.push(("Mcp-Name", &name));
            }
            self.http("POST", "/mcp", &headers, &message.to_string())
        }
    }

    /// Ok: the structured result. Err: the text of a refusal.
    fn call(&self, tool: &str, args: Value) -> Result<Value, String> {
        let answer = self.rpc("tools/call", json!({"name": tool, "arguments": args}));
        let result = &answer["result"];
        if result["isError"] == true || result.is_null() {
            return Err(answer.to_string());
        }
        Ok(match result["structuredContent"].is_null() {
            true => result.clone(),
            false => result["structuredContent"].clone(),
        })
    }

    /// The standing stream of the session.
    fn stream(&self) -> (u16, TcpStream) {
        self.begin("GET", "")
    }

    fn begin(&self, method: &str, body: &str) -> (u16, TcpStream) {
        let bearer = format!("Bearer {}", self.token.unwrap());
        let headers = [
            ("Host", HOST),
            ("Content-Type", "application/json"),
            ("Accept", "application/json, text/event-stream"),
            ("Authorization", &bearer),
            ("Mcp-Session-Id", self.session.as_deref().unwrap()),
        ];
        begin(self.port(), method, "/mcp", &headers, body)
    }

    /// POST /send, as a script does it.
    fn post_send(&self, message: Value) -> (u16, String) {
        let answer = self.http("POST", "/send", &[], &message.to_string());
        (answer.status, answer.body)
    }

    fn health(&self) -> u16 {
        self.http("GET", "/health", &[], "").status
    }

    fn send(&self, sender: &str, to: &str, body: &str) -> Result<Value, String> {
        self.call(
            "relay_send",
            json!({"sender": sender, "to": to, "kind": "peer", "body": body}),
        )
    }

    fn inbox(&self, agent: &str) -> Vec<Value> {
        let inbox = self.call("relay_inbox", json!({"agent": agent})).unwrap();
        inbox["messages"].as_array().unwrap().clone()
    }
}

#[test]
fn without_a_config_file_there_is_no_second_listener() {
    let relay = Relay::start(None);
    assert!(TcpStream::connect(("127.0.0.1", relay.remote)).is_err());
    assert!(!relay.stderr().contains("remote"), "{}", relay.stderr());
    let tools = relay.on_mac().rpc("tools/list", json!({}));
    assert_eq!(tools["result"]["tools"].as_array().unwrap().len(), 10);
}

fn assert_off(relay: &Relay, what: &str) {
    let health = http(relay.local, "GET", "/health", &[], "");
    assert_eq!(health.status, 200, "{what}: the local listener must serve");
    let log = relay.stderr();
    let lines: Vec<&str> = log
        .lines()
        .filter(|l| l.contains("remote access"))
        .collect();
    assert_eq!(lines.len(), 1, "{what}: one line says why, got {log}");
    assert!(lines[0].contains("OFF"), "{what}: {log}");
    assert!(
        !log.contains("0123456789abcdef"),
        "{what}: a token in {log}"
    );
}

#[test]
fn a_bad_config_turns_remote_access_off_and_nothing_else() {
    let cases = [
        ("not JSON", "{"),
        ("not an object", "[]"),
        (
            "no port",
            r#"{"host":"h.test","devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "port 0",
            r#"{"port":0,"host":"h.test","devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "the local port",
            r#"{"port":$LOCAL,"host":"h.test","devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "no host",
            r#"{"port":$PORT,"devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "empty host",
            r#"{"port":$PORT,"host":"","devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "a URL as host",
            r#"{"port":$PORT,"host":"https://h.test/","devices":{"laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        ("no devices", r#"{"port":$PORT,"host":"h.test"}"#),
        (
            "empty devices",
            r#"{"port":$PORT,"host":"h.test","devices":{}}"#,
        ),
        (
            "a short token",
            r#"{"port":$PORT,"host":"h.test","devices":{"laptop":"0123456789abcdef0123456789abcde"}}"#,
        ),
        (
            "a token that is no text",
            r#"{"port":$PORT,"host":"h.test","devices":{"laptop":1}}"#,
        ),
        (
            "a device name in capitals",
            r#"{"port":$PORT,"host":"h.test","devices":{"Laptop":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "a device name with @",
            r#"{"port":$PORT,"host":"h.test","devices":{"lap@top":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "a device name of 33",
            r#"{"port":$PORT,"host":"h.test","devices":{"a23456789012345678901234567890123":"0123456789abcdef0123456789abcdef"}}"#,
        ),
        (
            "the same token twice",
            r#"{"port":$PORT,"host":"h.test","devices":{"a":"0123456789abcdef0123456789abcdef","b":"0123456789abcdef0123456789abcdef"}}"#,
        ),
    ];
    for (what, config) in cases {
        let relay = Relay::start(Some(config));
        assert_off(&relay, what);
        assert!(
            TcpStream::connect(("127.0.0.1", relay.remote)).is_err(),
            "{what}: no second listener"
        );
    }
}

#[test]
#[cfg(unix)]
fn a_config_others_can_read_turns_remote_access_off() {
    for mode in [0o640, 0o604, 0o620, 0o601] {
        let relay = Relay::start_with(Some(GOOD), |r| r.mode(mode));
        assert_off(&relay, &format!("mode {mode:o}"));
    }
    // And it stops a running listener from letting anybody in.
    let relay = Relay::start(Some(GOOD));
    assert_eq!(
        relay.device(LAPTOP).http("GET", "/health", &[], "").status,
        200
    );
    relay.mode(0o644);
    assert_eq!(
        relay.device(LAPTOP).http("GET", "/health", &[], "").status,
        401
    );
}

#[test]
fn a_port_in_use_turns_remote_access_off_and_nothing_else() {
    let mut taken = None;
    let relay = Relay::start_with(Some(GOOD), |r| {
        taken = Some(TcpListener::bind(("127.0.0.1", r.remote)).unwrap());
    });
    assert_off(&relay, "port in use");
    drop(taken);
}

#[test]
fn every_route_wants_a_known_token() {
    let relay = Relay::start(Some(GOOD));
    let wrong = format!("Bearer {}x", &LAPTOP[..LAPTOP.len() - 1]);
    let longer = format!("Bearer {LAPTOP}x");
    let basic = format!("Basic {LAPTOP}");
    let good = format!("Bearer {LAPTOP}");
    let logins: &[&[(&str, &str)]] = &[
        &[],
        &[("Authorization", &wrong)],
        &[("Authorization", &longer)],
        &[("Authorization", &basic)],
        &[("Authorization", LAPTOP)],
        &[("Authorization", "Bearer")],
        &[("Authorization", "Bearer ")],
        &[("Authorization", &good), ("Authorization", &wrong)],
    ];
    for (method, path) in ROUTES {
        for login in logins {
            let mut headers = vec![("Host", HOST)];
            headers.extend(*login);
            let answer = http(relay.remote, method, path, &headers, "{}");
            assert_eq!(answer.status, 401, "{method} {path} {login:?}");
            assert_eq!(answer.body, "", "{method} {path} {login:?}");
        }
    }
    // Logged once in this minute, and never with what was sent.
    let audit = relay.audit();
    let refused = audit.iter().filter(|e| e["event"] == "remote_refused");
    assert_eq!(refused.count(), 1, "{audit:?}");
    assert!(!format!("{audit:?}").contains("0123456789abcdef"));
    // With a token, what is not served is simply not there.
    for path in ["/status", "/no-such-path"] {
        assert_eq!(relay.device(LAPTOP).http("GET", path, &[], "").status, 404);
    }
}

#[test]
fn a_device_removed_from_the_file_is_out_at_once() {
    let relay = Relay::start(Some(GOOD));
    let (laptop, phone) = (relay.device(LAPTOP).open(), relay.device(PHONE));
    assert!(laptop.call("relay_status", json!({})).is_ok());
    relay.configure(ONLY_PHONE);
    let session = laptop.session.as_deref().unwrap();
    for (method, path) in ROUTES {
        let answer = laptop.http(method, path, &[("Mcp-Session-Id", session)], "{}");
        assert_eq!(answer.status, 401, "{method} {path}");
    }
    assert_eq!(phone.http("GET", "/health", &[], "").status, 200);
    // A file that cannot be read lets nobody in.
    relay.configure("{");
    assert_eq!(phone.http("GET", "/health", &[], "").status, 401);
    std::fs::remove_file(relay.dir.join("remote.json")).unwrap();
    assert_eq!(phone.http("GET", "/health", &[], "").status, 401);
    relay.configure(GOOD);
    assert_eq!(laptop.http("GET", "/health", &[], "").status, 200);
}

#[test]
fn a_wait_of_a_removed_device_does_not_hand_over_the_message() {
    let relay = Relay::start(Some(GOOD));
    std::thread::scope(|scope| {
        let wait = scope.spawn(|| {
            let args = json!({"agent": "orch-gone", "timeout_s": 30});
            relay.device(LAPTOP).open().call("relay_await", args)
        });
        wait_for(&relay, "orch-gone@laptop");
        relay.configure(ONLY_PHONE);
        relay
            .on_mac()
            .send("orch-mac", "orch-gone@laptop", "secret-body")
            .unwrap();
        let refusal = wait.join().unwrap().unwrap_err();
        assert!(!refusal.contains("secret-body"), "{refusal}");
    });
    assert_eq!(relay.on_mac().inbox("orch-gone@laptop").len(), 1);
}

/// Until the daemon counts "name" as awaiting.
fn wait_for(relay: &Relay, name: &str) {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let status = http(relay.local, "GET", "/status", &[], "");
        let status: Value = serde_json::from_str(&status.body).unwrap();
        if status["awaiting"]
            .as_array()
            .unwrap()
            .contains(&json!(name))
        {
            return;
        }
        assert!(Instant::now() < deadline, "{name} never awaited: {status}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn a_wrong_host_and_any_origin_are_refused_on_every_route() {
    let relay = Relay::start(Some(GOOD));
    let good = format!("Bearer {LAPTOP}");
    let auth = ("Authorization", good.as_str());
    for (method, path) in ROUTES {
        let refused: &[&[(&str, &str)]] = &[
            &[auth],
            &[auth, ("Host", "localhost")],
            &[auth, ("Host", "127.0.0.1")],
            &[auth, ("Host", "relay.example.test.evil.test")],
            &[auth, ("Host", HOST), ("Host", "evil.test")],
            &[
                auth,
                ("Host", HOST),
                ("Origin", "https://relay.example.test"),
            ],
            &[auth, ("Host", HOST), ("Origin", "null")],
            &[auth, ("Host", HOST), ("Origin", "")],
        ];
        for headers in refused {
            let answer = http(relay.remote, method, path, headers, "{}");
            assert_eq!(answer.status, 403, "{method} {path} {headers:?}");
        }
    }
    for host in ["RELAY.example.test", "relay.example.test:443"] {
        let answer = http(relay.remote, "GET", "/health", &[auth, ("Host", host)], "");
        assert_eq!(answer.status, 200, "{host}");
    }
}

#[test]
fn a_tunnel_pointed_at_the_local_port_gets_nothing() {
    let relay = Relay::start(Some(GOOD));
    for (method, path) in ROUTES {
        let headers = [("Host", "localhost"), ("CF-Connecting-IP", "192.0.2.1")];
        let answer = http(relay.local, method, path, &headers, "{}");
        assert_eq!(answer.status, 403, "{method} {path}");
    }
    assert_eq!(http(relay.local, "GET", "/status", &[], "").status, 200);
}

#[test]
fn the_body_limit_holds_on_the_remote_listener() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    for path in ["/mcp", "/send"] {
        let answer = laptop.http("POST", path, &[("Content-Length", "2000000")], "");
        assert_eq!(answer.status, 413, "{path}");
    }
}

#[test]
fn a_device_sees_six_tools_and_gets_no_others() {
    let relay = Relay::start(Some(GOOD));
    for laptop in [relay.device(LAPTOP), relay.device(LAPTOP).open()] {
        let list = laptop.rpc("tools/list", json!({}));
        let mut names: Vec<&str> = list["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        names.sort();
        assert_eq!(names, DEVICE_TOOLS);
        for (tool, args) in [
            ("relay_audit_tail", json!({})),
            ("relay_stats", json!({})),
            ("relay_observability_status", json!({})),
            (
                "relay_observability_set",
                json!({"stream": "audit", "enabled": false}),
            ),
            ("no_such_tool", json!({})),
        ] {
            let refusal = laptop.call(tool, args).unwrap_err();
            assert!(refusal.contains("not available"), "{tool}: {refusal}");
        }
        let status = laptop.call("relay_status", json!({})).unwrap();
        assert!(status["queues"].is_array());
        assert!(status.get("db").is_none(), "{status}");
        assert!(status["build"].get("source_dir").is_none(), "{status}");
        assert!(status["nudge"].get("helper").is_none(), "{status}");
        assert!(status["nudge"].get("error").is_some(), "{status}");
        assert!(laptop.call("relay_guide", json!({})).is_ok());
    }
    assert!(!relay.dir.join("relay-observability.json").exists());
    let health = relay.device(LAPTOP).http("GET", "/health", &[], "");
    let health: Value = serde_json::from_str(&health.body).unwrap();
    assert_eq!(
        health,
        json!({"status": "ok", "version": env!("CARGO_PKG_VERSION")})
    );
    let local = relay.on_mac().call("relay_status", json!({})).unwrap();
    assert!(local["db"].is_string() && local["build"]["source_dir"].is_string());
}

#[test]
fn a_device_acts_under_its_own_names_only() {
    let relay = Relay::start(Some(GOOD));
    let mac = relay.on_mac();
    mac.send("orch-mac", "orch-foo", "for the Mac").unwrap();
    mac.send("orch-mac", "orch-foo@phone", "for the phone")
        .unwrap();
    for laptop in [relay.device(LAPTOP), relay.device(LAPTOP).open()] {
        laptop.send("orch-foo", "orch-mac", "one").unwrap();
        laptop.send(" orch-foo@laptop ", "orch-mac", "two").unwrap();
        let foreign = [
            "orch-foo@phone",
            "orch-foo@Laptop",
            "orch-foo@phone@laptop",
            "@laptop",
            "orch foo",
        ];
        for name in foreign {
            assert!(laptop.send(name, "orch-mac", "never").is_err(), "{name}");
            for (tool, args) in [
                ("relay_inbox", json!({"agent": name})),
                ("relay_consume", json!({"agent": name, "ids": [1, 2]})),
                ("relay_await", json!({"agent": name, "timeout_s": 1})),
            ] {
                assert!(laptop.call(tool, args).is_err(), "{tool} {name}");
            }
        }
        // The bare name is the device's own, never the one on the Mac.
        assert!(laptop.inbox("orch-foo").is_empty());
        let args = json!({"agent": "orch-foo", "timeout_s": 1});
        assert_eq!(laptop.call("relay_await", args).unwrap()["count"], 0);
        let args = json!({"agent": "orch-foo", "ids": [1, 2]});
        assert_eq!(laptop.call("relay_consume", args).unwrap()["consumed"], 0);
    }
    let send = |sender: &str| {
        let body = json!({"sender": sender, "to": "orch-mac", "kind": "peer", "body": "three"});
        relay
            .device(LAPTOP)
            .http("POST", "/send", &[], &body.to_string())
            .status
    };
    assert_eq!(send("orch-foo"), 200);
    assert_eq!(send("orch-foo@phone"), 400);
    let got = mac.inbox("orch-mac");
    assert_eq!(got.len(), 5, "{got:?}");
    assert!(
        got.iter().all(|m| m["sender"] == "orch-foo@laptop"),
        "{got:?}"
    );
    assert_eq!(mac.inbox("orch-foo").len(), 1);
    assert_eq!(relay.device(PHONE).inbox("orch-foo").len(), 1);
}

#[test]
fn a_session_of_another_device_does_not_exist() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let mac = relay.on_mac().open();
    let id = laptop.session.as_deref().unwrap();
    let list = json!({"jsonrpc": "2.0", "id": 7, "method": "tools/list"}).to_string();
    type Headers<'a> = &'a [(&'a str, &'a str)];
    let requests: &[(&str, Headers, &str)] = &[
        ("POST", &[], &list),
        ("GET", &[], ""),
        ("GET", &[("Last-Event-ID", "0/0")], ""),
        ("GET", &[("Last-Event-ID", "0/1")], ""),
        ("DELETE", &[], ""),
    ];
    for (method, extra, body) in requests {
        let with = |client: &Client, session: &str| {
            let mut headers = vec![("Mcp-Session-Id", session)];
            headers.extend(*extra);
            let answer = client.http(method, "/mcp", &headers, body);
            let head: Vec<String> = answer
                .head
                .lines()
                .filter(|l| !l.starts_with("date:"))
                .map(str::to_string)
                .collect();
            (answer.status, head, answer.body)
        };
        let phone = relay.device(PHONE);
        let never = with(&phone, "00000000-0000-4000-8000-000000000000");
        assert_eq!(never.0, 404, "{method} {extra:?}");
        assert_eq!(
            with(&phone, id),
            never,
            "{method} {extra:?}: B learns nothing"
        );
        // The two listeners do not share sessions either.
        assert_eq!(with(&phone, mac.session.as_deref().unwrap()), never);
        if *method == "POST" {
            assert_eq!(with(&relay.on_mac(), id).0, 404);
        }
    }
    // None of that touched the session.
    assert!(laptop.call("relay_status", json!({})).is_ok());
    assert!(mac.call("relay_status", json!({})).is_ok());
}

#[test]
fn a_task_of_another_device_does_not_exist() {
    let relay = Relay::start(Some(GOOD));
    let args = json!({"agent": "orch-foo", "timeout_s": 60});
    for laptop in [
        relay.device(LAPTOP).with_tasks(),
        relay.device(LAPTOP).with_tasks().open(),
    ] {
        let task = laptop.call("relay_await", args.clone()).unwrap();
        assert!(task.to_string().contains("orch-foo@laptop"), "{task}");
        let task = json!({"taskId": task["taskId"].as_str().expect("a task")});
        let on_mac = relay
            .on_mac()
            .with_tasks()
            .call("relay_await", args.clone());
        let on_mac = json!({"taskId": on_mac.unwrap()["taskId"]});
        let never = json!({"taskId": "00000000-0000-4000-8000-000000000000"});
        for phone in [
            relay.device(PHONE).with_tasks(),
            relay.device(PHONE).with_tasks().open(),
        ] {
            for method in ["tasks/get", "tasks/update", "tasks/cancel"] {
                let ask = |id: &Value| {
                    let mut params = id.clone();
                    if method == "tasks/update" {
                        params["inputResponses"] = json!({});
                    }
                    let error = phone.rpc(method, params)["error"].clone();
                    let id = id["taskId"].as_str().unwrap();
                    (
                        error["code"].clone(),
                        error["message"].as_str().unwrap().replace(id, "ID"),
                    )
                };
                assert_eq!(ask(&task), ask(&never), "{method}");
                assert_eq!(ask(&on_mac), ask(&never), "{method}");
            }
        }
        let sent = relay.on_mac().send("orch-mac", "orch-foo@laptop", "wake");
        assert_eq!(sent.unwrap()["live_await"], true);
        let deadline = Instant::now() + Duration::from_secs(20);
        let done = loop {
            let state = laptop.rpc("tasks/get", task.clone())["result"].clone();
            if state["status"] == "completed" {
                break state;
            }
            assert!(Instant::now() < deadline, "{state}");
            std::thread::sleep(Duration::from_millis(100));
        };
        assert!(done.to_string().contains("wake"), "{done}");
        let ids: Vec<Value> = laptop
            .inbox("orch-foo")
            .iter()
            .map(|m| m["id"].clone())
            .collect();
        let consumed = laptop.call("relay_consume", json!({"agent": "orch-foo", "ids": ids}));
        assert_eq!(consumed.unwrap()["consumed"], 1);
    }
}

#[test]
fn one_device_has_48_responses_open_and_the_others_do_not_notice() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let relay = Relay::start(Some(GOOD));
    // Two sessions, because rmcp ends the oldest of more than 33 in one.
    let laptops = [relay.device(LAPTOP).open(), relay.device(LAPTOP).open()];
    let streams: Vec<(u16, TcpStream)> = (0..60).map(|n| laptops[n % 2].stream()).collect();
    let laptop = &laptops[0];
    let count = |status| streams.iter().filter(|(s, _)| *s == status).count();
    assert_eq!((count(200), count(503)), (48, 12));
    assert_eq!(laptop.health(), 503);
    assert_eq!(relay.device(PHONE).health(), 200);
    relay.on_mac().send("orch-mac", "orch-foo", "one").unwrap();
    // A place comes back when its response ends.
    drop(streams);
    until("the laptop is let in again", || laptop.health() == 200);
}

/// The daemon gets so few files that 120 connections would use them up.
#[test]
#[cfg(unix)]
fn connections_without_a_token_leave_the_local_port_working() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let mut daemon = Command::new("sh");
    daemon.args(["-c", "ulimit -n 128; exec \"$0\"", BIN]);
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    let strangers: Vec<TcpStream> = (0..120)
        .map(|_| {
            let mut stream = TcpStream::connect(("127.0.0.1", relay.remote)).unwrap();
            stream.write_all(b"GET /health HTTP/1.1\r\n").unwrap();
            stream
        })
        .collect();
    std::thread::sleep(Duration::from_secs(1));
    for _ in 0..5 {
        relay.on_mac().send("orch-mac", "orch-foo", "one").unwrap();
    }
    drop(strangers);
    until("the remote port answers again", || {
        relay.device(LAPTOP).health() == 200
    });
}

#[test]
fn a_device_that_lost_its_token_loses_what_it_has_open() {
    for config in [ONLY_PHONE, NEW_TOKEN] {
        let mut daemon = Command::new(BIN);
        daemon.env("ORG_RELAY_TEST_CHECK_S", "1");
        let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
        let (laptop, phone) = (relay.device(LAPTOP).open(), relay.device(PHONE).open());
        let (mut gone, mut kept) = (laptop.stream(), phone.stream());
        assert_eq!((gone.0, kept.0), (200, 200));
        let args = |agent: &str| json!({"agent": agent, "timeout_s": 45});
        let task = relay.device(LAPTOP).with_tasks();
        let task = task.call("relay_await", args("orch-task")).unwrap();
        std::thread::scope(|scope| {
            let waits = [relay.device(LAPTOP).open(), relay.device(LAPTOP)].map(|client| {
                scope.spawn(move || {
                    let started = Instant::now();
                    let answer = client.call("relay_await", args("orch-wait"));
                    (answer, started.elapsed())
                })
            });
            wait_for(&relay, "orch-wait@laptop");
            std::thread::sleep(Duration::from_millis(500));
            relay.configure(config);
            assert!(ends(&mut gone.1, Duration::from_secs(20)), "stream");
            for wait in waits {
                let (answer, took) = wait.join().unwrap();
                let refusal = answer.unwrap_err();
                assert!(refusal.contains("no longer has access"), "{refusal}");
                assert!(took < Duration::from_secs(30), "{took:?}");
            }
        });
        if config == NEW_TOKEN {
            let laptop = relay.device(NEW_LAPTOP).with_tasks();
            let ask = json!({"taskId": task["taskId"]});
            until("the task ends", || {
                let state = laptop.rpc("tasks/get", ask.clone()).to_string();
                state.contains("no longer has access")
            });
        }
        assert!(!ends(&mut kept.1, Duration::from_secs(4)), "the phone's");
    }
}

#[test]
fn a_device_sends_short_names_only() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let message = |key: &str, value: &str| {
        let mut message = json!({"sender": "orch-foo", "to": "orch-mac", "lane": "a-lane",
            "kind": "peer", "body": "x"});
        message[key] = json!(value);
        message
    };
    let (fits, long) = ("a".repeat(128), "a".repeat(129));
    for key in ["to", "lane"] {
        assert_eq!(laptop.post_send(message(key, &fits)).0, 200, "{key}");
        let refused = laptop.post_send(message(key, &long));
        assert_eq!(refused.0, 400, "{key}");
        assert!(refused.1.contains("128 bytes"), "{key}: {}", refused.1);
        assert!(laptop.call("relay_send", message(key, &long)).is_err());
        let on_mac = relay.on_mac().post_send(message(key, &long));
        assert_eq!(on_mac.0, 200, "{key} on the Mac");
    }
    // Its own name counts with the suffix.
    let suffix = "@laptop".len();
    let own = |len: usize| laptop.post_send(message("sender", &fits[..len])).0;
    assert_eq!((own(128 - suffix), own(129 - suffix)), (200, 400));
    let args = json!({"agent": long});
    assert!(laptop.call("relay_inbox", args).is_err());
}

#[test]
fn a_device_has_at_most_500_messages_unconsumed() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let message =
        |sender: &str| json!({"sender": sender, "to": "orch-mac", "kind": "peer", "body": "x"});
    for n in 0..500 {
        let sender = format!("orch-{}", n % 3);
        assert_eq!(laptop.post_send(message(&sender)).0, 200, "{n}");
    }
    let refused = laptop.post_send(message("orch-new"));
    assert_eq!(refused.0, 400);
    assert!(refused.1.contains("500"), "{}", refused.1);
    assert!(laptop.send("orch-new", "orch-mac", "x").is_err());
    let others = [relay.device(PHONE), relay.on_mac()];
    assert!(others.iter().all(|o| o.post_send(message("a")).0 == 200));
    let args = json!({"agent": "orch-mac", "ids": [1]});
    relay.on_mac().call("relay_consume", args).unwrap();
    assert_eq!(laptop.post_send(message("orch-new")).0, 200);
    assert_eq!(laptop.post_send(message("orch-new")).0, 400);
}

fn mail(to: &str, body: &str) -> Value {
    json!({"sender": "a", "to": to, "kind": "peer", "body": body})
}

fn ids(messages: &[Value]) -> Vec<i64> {
    messages.iter().map(|m| m["id"].as_i64().unwrap()).collect()
}

#[test]
fn a_device_has_at_most_8_mib_unconsumed() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let big = mail("a@laptop", &"x".repeat(100_000));
    for n in 0..83 {
        assert_eq!(laptop.post_send(big.clone()).0, 200, "{n}");
    }
    let refused = laptop.post_send(big.clone());
    assert_eq!(refused.0, 400);
    assert!(refused.1.contains("8 MiB"), "{}", refused.1);
    assert_eq!(laptop.post_send(mail("a@laptop", "small")).0, 200);
    assert_eq!(relay.on_mac().post_send(big.clone()).0, 200);
    let first = json!({"agent": "a", "ids": [1]});
    laptop.call("relay_consume", first).unwrap();
    assert_eq!(laptop.post_send(big.clone()).0, 200);
    assert_eq!(laptop.post_send(big).0, 400);
}

/// A control character takes 6 bytes in the structured answer and 7 more in
/// the text next to it.
#[test]
fn an_answer_to_a_device_is_at_most_1_mib_on_the_wire() {
    let relay = Relay::start(Some(GOOD));
    let body = "\u{1}".repeat(42_000);
    for laptop in [relay.device(LAPTOP), relay.device(LAPTOP).open()] {
        let mut sent = Vec::new();
        for _ in 0..5 {
            sent.push(laptop.send("a", "a@laptop", &body).unwrap()["id"].clone());
        }
        let mut read = Vec::new();
        for (tool, args) in [
            ("relay_inbox", json!({"agent": "a"})),
            ("relay_await", json!({"agent": "a", "timeout_s": 5})),
        ]
        .iter()
        .cycle()
        .take(5)
        {
            let answer = laptop.ask("tools/call", json!({"name": tool, "arguments": args}));
            let long = answer.body.len();
            assert!(long < 1024 * 1024, "{tool}: {long} bytes on the wire");
            let page = laptop.call(tool, args.clone()).unwrap();
            let messages = page["messages"].as_array().unwrap();
            assert_eq!(messages.len(), 1, "{tool}: the oldest one, and it is whole");
            assert_eq!(messages[0]["body"], body.as_str());
            assert_eq!(page["remaining"], 4 - read.len(), "{tool}");
            read.push(messages[0]["id"].clone());
            let done = json!({"agent": "a", "ids": ids(messages)});
            laptop.call("relay_consume", done).unwrap();
        }
        assert_eq!(read, sent, "all of them, oldest first");
        let all = json!({"agent": "a", "include_consumed": true});
        let answer = laptop.ask(
            "tools/call",
            json!({"name": "relay_inbox", "arguments": all}),
        );
        assert!(answer.body.len() < 1024 * 1024, "{}", answer.body.len());
        let page = laptop.call("relay_inbox", all).unwrap();
        assert!(page["remaining"].as_u64().unwrap() >= 4, "consumed too");
    }
    // A long body from this Mac still arrives, and small mail comes a hundred at a time.
    let long = "x".repeat(900_000);
    relay.on_mac().send("m", "b@laptop", &long).unwrap();
    for _ in 0..150 {
        relay.on_mac().post_send(mail("b@laptop", "x"));
    }
    let laptop = relay.device(LAPTOP);
    let first = laptop.inbox("b");
    assert_eq!((first.len(), &first[0]["body"]), (1, &json!(long)));
    let first = json!({"agent": "b", "ids": ids(&first)});
    laptop.call("relay_consume", first).unwrap();
    let page = laptop.call("relay_inbox", json!({"agent": "b"})).unwrap();
    assert_eq!(
        (&page["count"], &page["remaining"]),
        (&json!(100), &json!(50))
    );
    let on_mac = relay
        .on_mac()
        .call("relay_inbox", json!({"agent": "b@laptop"}));
    let on_mac = on_mac.unwrap();
    assert_eq!(on_mac["count"], 150);
    assert!(
        on_mac.get("remaining").is_none(),
        "the local answer is as it was"
    );
}

#[test]
fn a_body_from_a_device_is_at_most_128_kib() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let of = |len: usize| mail("orch-mac", &"x".repeat(len));
    assert_eq!(laptop.post_send(of(128 * 1024)).0, 200);
    // Over the limit of the body, and over that of the whole request.
    for len in [128 * 1024 + 1, 300_000, 1_000_000] {
        let refused = laptop.post_send(of(len));
        assert!(refused.0 == 400 || refused.0 == 413, "{len}: {}", refused.0);
        assert!(refused.1.contains("128 KiB"), "{len}: {}", refused.1);
    }
    let refused = laptop.call("relay_send", of(128 * 1024 + 1)).unwrap_err();
    assert!(refused.contains("128 KiB"), "{refused}");
    assert_eq!(relay.on_mac().post_send(of(1_000_000)).0, 200);
}

/// A few bytes of JSON can take a hundred times as much in memory, and rmcp
/// keeps an initialize as long as the session.
#[test]
fn a_request_that_grows_in_memory_is_refused() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let session = laptop.session.as_deref().unwrap();
    let dense = vec![json!({"a": 0}); 3000];
    let numbers = vec![0; 3000];
    let long = "x".repeat(50_000);
    for junk in [json!(dense), json!(numbers), json!(long)] {
        let init = json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {"experimental": {"x": {"y": junk}}},
            "clientInfo": {"name": "test", "version": "1"}}});
        let answer = laptop.http("POST", "/mcp", &[], &init.to_string());
        assert_eq!(answer.status, 413, "{}", answer.body);
        let wait = json!({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {
            "name": "relay_await", "arguments": {"agent": "a", "timeout_s": 1, "junk": junk}}});
        let with = [("Mcp-Session-Id", session)];
        let answer = laptop.http("POST", "/mcp", &with, &wait.to_string());
        assert_eq!(answer.status, 413, "{}", answer.body);
    }
    // In a message it is text, whatever it looks like.
    let text = json!(dense).to_string();
    laptop.send("a", "a@laptop", &text).unwrap();
    assert_eq!(laptop.post_send(mail("a@laptop", &text)).0, 200);
    assert_eq!(laptop.inbox("a")[0]["body"], text.as_str());
}

#[test]
fn what_goes_on_of_a_request_head_is_short() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let long = "x".repeat(5000);
    for (name, value, status) in [
        ("Mcp-Name", &long[..], 431),
        ("Mcp-Name", &long[..1000], 200),
        ("X-Other", &long[..], 200),
    ] {
        let answer = laptop.http("GET", "/health", &[(name, value)], "");
        assert_eq!(answer.status, status, "{name}, {} bytes", value.len());
    }
    let path = format!("/{long}");
    assert_eq!(laptop.http("GET", &path, &[], "").status, 431);
}

/// One session, 200 reads of a full inbox: 16 MB each before there was a limit.
#[test]
#[cfg(target_os = "linux")]
fn reading_a_full_inbox_200_times_stays_within_150_mb() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    for _ in 0..83 {
        laptop.post_send(mail("a@laptop", &"x".repeat(100_000)));
    }
    let read = json!({"name": "relay_inbox", "arguments": {"agent": "a"}});
    for n in 1..=200 {
        laptop.ask("tools/call", read.clone());
        if n % 10 == 0 {
            let peak = relay.peak_mb();
            assert!(peak < 150, "{peak} MB after {n} reads");
        }
    }
    say(&format!(
        "200 reads in one session: peak {} MB",
        relay.peak_mb()
    ));
}

/// Past the test harness, which keeps what a passing test prints.
#[cfg(target_os = "linux")]
fn say(text: &str) {
    let _ = writeln!(std::io::stderr(), "MEASURED {text}");
}

/// Everything one device can pile up, one after the other and none given back.
#[test]
#[cfg(target_os = "linux")]
fn one_device_stays_within_150_mb_whatever_it_does() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    for _ in 0..83 {
        laptop.post_send(mail("a@laptop", &"x".repeat(100_000)));
    }
    let read = |id: usize| {
        json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {
            "name": "relay_inbox", "arguments": {"agent": "a"}}})
        .to_string()
    };
    // Sessions, each with answers that a later request with the same id overtook.
    let sessions: Vec<Client> = (0..32).map(|_| relay.device(LAPTOP).open()).collect();
    for session in &sessions {
        let overtaken: Vec<_> = (0..6).map(|_| session.begin("POST", &read(5))).collect();
        drop(overtaken);
    }
    say(&format!(
        "32 sessions with overtaken answers: peak {} MB",
        relay.peak_mb()
    ));
    // Settled tasks, as many as fit.
    let tasks = relay.device(LAPTOP).with_tasks();
    for _ in 0..10 {
        let _ = tasks.call("relay_await", json!({"agent": "a", "timeout_s": 5}));
    }
    say(&format!("and settled tasks: peak {} MB", relay.peak_mb()));
    // Waits with as much as they may carry, their clients gone.
    let junk: Vec<Value> = (0..105).map(|_| json!({"a": 0})).collect();
    let wait = |id: usize, agent: &str| {
        json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {
            "name": "relay_await",
            "arguments": {"agent": agent, "timeout_s": 600, "junk": junk, "more": "x".repeat(28_000)}}})
    };
    for id in 100..130 {
        let begun = sessions[id % 32].begin("POST", &wait(id, "quiet").to_string());
        assert_eq!(begun.0, 200);
    }
    for id in 200..248 {
        let params = wait(id, "quiet")["params"].clone();
        tasks.rpc("tools/call", params);
    }
    say(&format!(
        "and 30 waits and 48 tasks: peak {} MB",
        relay.peak_mb()
    ));
    // Answers that nobody reads, more of them than the kernel takes over.
    let mut unread = Vec::new();
    for n in 0..48 {
        let mut stream = TcpStream::connect(("127.0.0.1", relay.remote)).unwrap();
        let (session, body) = (sessions[n % 32].session.as_deref().unwrap(), read(n + 300));
        let one = format!(
            "POST /mcp HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/json\r\n\
             Accept: application/json, text/event-stream\r\nAuthorization: Bearer {LAPTOP}\r\n\
             Mcp-Session-Id: {session}\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(one.repeat(8).as_bytes()).unwrap();
        unread.push(stream);
    }
    std::thread::sleep(Duration::from_secs(10));
    let peak = relay.peak_mb();
    say(&format!(
        "and 48 connections that do not read: peak {peak} MB"
    ));
    let started = Instant::now();
    relay.on_mac().send("orch-mac", "orch-foo", "one").unwrap();
    say(&format!("a local send meanwhile: {:?}", started.elapsed()));
    assert!(peak < 150, "{peak} MB");
}

/// The database of the daemon, to put in quickly what a device takes long for.
fn rows(relay: &Relay, sender: &str, count: usize, body: &str) {
    let mut db = rusqlite::Connection::open(relay.dir.join("relay.db")).unwrap();
    let all = db.transaction().unwrap();
    for _ in 0..count {
        let now = "2099-01-01T00:00:00Z";
        let row = (now, sender, body);
        let sql = "INSERT INTO messages (ts, sender, recipient, kind, body, consumed_at)
             VALUES (?1, ?2, 'a@laptop', 'peer', ?3, ?1)";
        all.execute(sql, row).unwrap();
    }
    all.commit().unwrap();
}

#[test]
fn the_database_holds_at_most_64_mib_from_one_device() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    // Send, consume, repeat: consumed mail stays for the retention time.
    let big = mail("a@laptop", &"x".repeat(100_000));
    let mut sent = 0;
    let refused = loop {
        let answer = laptop.post_send(big.clone());
        if answer.0 != 200 {
            break answer.1;
        }
        sent += 1;
        assert!(sent < 700, "still no limit after {sent}");
        let id = serde_json::from_str::<Value>(&answer.1).unwrap()["id"].clone();
        let done = json!({"agent": "a", "ids": [id]});
        laptop.call("relay_consume", done).unwrap();
    };
    assert!(sent > 600, "refused after {sent}");
    assert!(refused.contains("64 MiB"), "{refused}");
    assert!(refused.contains("retention"), "{refused}");
    assert!(laptop
        .send("other", "orch-mac", &"x".repeat(100_000))
        .is_err());
    let size = |file: &str| std::fs::metadata(relay.dir.join(file)).map_or(0, |m| m.len());
    let files = size("relay.db") + size("relay.db-wal");
    assert!(files < 75 * 1024 * 1024, "{files} bytes on disk");
    for other in [relay.device(PHONE), relay.on_mac()] {
        assert_eq!(other.post_send(big.clone()).0, 200);
    }
}

/// A message of one byte takes far more than that.
#[test]
fn small_messages_count_for_what_they_take() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    rows(&relay, "a@laptop", 16_000, "x");
    assert_eq!(laptop.post_send(mail("orch-mac", "x")).0, 200);
    rows(&relay, "b@laptop", 400, "x");
    let refused = laptop.post_send(mail("orch-mac", "x"));
    assert_eq!(refused.0, 400);
    assert!(refused.1.contains("64 MiB"), "{}", refused.1);
    assert_eq!(relay.device(PHONE).post_send(mail("orch-mac", "x")).0, 200);
}

#[test]
fn a_device_consumes_at_most_1000_ids_in_one_call() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let consume = |client: &Client, count: usize| {
        let ids: Vec<usize> = (1_000_000..1_000_000 + count).collect();
        client.call("relay_consume", json!({"agent": "a", "ids": ids}))
    };
    assert_eq!(consume(&laptop, 1000).unwrap()["of"], 1000);
    let refused = consume(&laptop, 1001).unwrap_err();
    assert!(refused.contains("1000"), "{refused}");
    assert_eq!(consume(&relay.on_mac(), 1001).unwrap()["of"], 1001);
    // The audit line of the device is short, that of the Mac as it was.
    let audit = relay.audit();
    let lines = audit.iter().filter(|e| e["event"] == "consume");
    let listed = lines.map(|e| (e["requested"].clone(), e["ids"].as_array().unwrap().len()));
    let listed: Vec<_> = listed.collect();
    assert_eq!(listed, [(json!(1000), 20), (json!(1001), 1001)]);
}

/// The oldest results go within hours, so until then a device that asks for a
/// task gets a call that waits.
#[test]
fn a_device_whose_tasks_are_full_gets_a_call_instead() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let tasks = relay.device(LAPTOP).with_tasks();
    let args = json!({"agent": "a", "timeout_s": 5});
    for size in [100_000, 10_000, 1000, 1] {
        for _ in 0..4 {
            laptop.send("a", "a@laptop", &"x".repeat(size)).unwrap();
        }
        // Tasks that settle at once, until one of this size no longer fits.
        for n in 0.. {
            assert!(n < 100, "tasks of {size} never fill it");
            let begun = tasks.call("relay_await", args.clone()).unwrap();
            if begun["taskId"].is_null() {
                assert_eq!(begun["count"], 4, "a held call with the mail: {begun}");
                assert!(relay
                    .device(PHONE)
                    .with_tasks()
                    .call("relay_await", args.clone())
                    .unwrap()["taskId"]
                    .is_string());
                return;
            }
            let ask = json!({"taskId": begun["taskId"]});
            let mut kept = String::new();
            until("the task settles", || {
                kept = tasks.rpc("tasks/get", ask.clone()).to_string();
                kept.contains("completed")
            });
            if size > 1 && kept.contains("read relay_inbox") {
                break;
            }
        }
        let done = json!({"agent": "a", "ids": ids(&laptop.inbox("a"))});
        laptop.call("relay_consume", done).unwrap();
    }
    panic!("the device never ran full");
}

/// A keep-alive connection on which nothing is asked, and one with answers
/// that nobody reads.
#[test]
fn a_device_that_lost_its_token_loses_its_connections() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_CHECK_S", "1");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    for _ in 0..20 {
        relay
            .on_mac()
            .post_send(mail("a@laptop", &"x".repeat(100_000)));
    }
    let ask = |token: &str, line: &str, body: &str, times: usize| {
        let mut stream = TcpStream::connect(("127.0.0.1", relay.remote)).unwrap();
        let one = format!(
            "{line} HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {token}\r\n\
             Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n\
             MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: relay_inbox\r\n\
             Content-Length: {}\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(one.repeat(times).as_bytes()).unwrap();
        stream
    };
    let read = json!({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {
        "name": "relay_inbox", "arguments": {"agent": "a"}, "_meta": {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
            "io.modelcontextprotocol/clientCapabilities": {}}}})
    .to_string();
    let mut idle = ask(LAPTOP, "GET /health", "", 1);
    let mut phone = ask(PHONE, "GET /health", "", 1);
    let mut unread = ask(LAPTOP, "POST /mcp", &read, 40);
    // Half a request: the daemon waits for the rest.
    let mut half = TcpStream::connect(("127.0.0.1", relay.remote)).unwrap();
    let head = format!(
        "POST /send HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {LAPTOP}\r\n\
         Content-Length: 1000\r\n\r\n{{"
    );
    half.write_all(head.as_bytes()).unwrap();
    std::thread::sleep(Duration::from_secs(3));
    relay.configure(ONLY_PHONE);
    assert!(ends(&mut idle, Duration::from_secs(15)), "the idle one");
    assert!(ends(&mut half, Duration::from_secs(15)), "half a request");
    let mut all = Vec::new();
    read_within(&unread, Duration::from_secs(15));
    let end = unread.read_to_end(&mut all).map_err(|e| e.kind());
    let closed = matches!(end, Ok(_) | Err(ErrorKind::ConnectionReset));
    assert!(closed, "the unread one: {end:?}");
    let answers = String::from_utf8_lossy(&all);
    let answers = answers.matches("HTTP/1.1 200").count();
    assert!(answers < 40, "all {answers} answers came");
    assert!(!ends(&mut phone, Duration::from_secs(4)), "the phone's");
}

/// The file while somebody writes over it: no reason to end anybody's wait.
#[test]
fn a_file_caught_half_written_ends_nobody_the_first_time() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_CHECK_S", "3");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    let phone = relay.device(PHONE).open();
    let mut stream = phone.stream();
    assert_eq!(stream.0, 200);
    let broken = || std::fs::write(relay.dir.join("remote.json"), "{").unwrap();
    std::thread::scope(|scope| {
        let wait = scope.spawn(|| {
            let args = json!({"agent": "orch-wait", "timeout_s": 60});
            relay.device(PHONE).open().call("relay_await", args)
        });
        wait_for(&relay, "orch-wait@phone");
        for _ in 0..3 {
            broken();
            assert_eq!(phone.health(), 401, "nobody new gets in");
            std::thread::sleep(Duration::from_millis(2500));
            relay.configure(GOOD);
            std::thread::sleep(Duration::from_millis(4000));
        }
        assert!(!wait.is_finished());
        // Twice in a row is no accident.
        broken();
        let refusal = wait.join().unwrap().unwrap_err();
        assert!(refusal.contains("cannot read"), "{refusal}");
        assert!(!refusal.contains("no longer has access"), "{refusal}");
    });
    assert!(ends(&mut stream.1, Duration::from_secs(10)));
}

#[test]
fn a_file_that_is_gone_ends_everybody_at_once() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_CHECK_S", "4");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    std::thread::scope(|scope| {
        let wait = scope.spawn(|| {
            let args = json!({"agent": "orch-wait", "timeout_s": 60});
            relay.device(PHONE).open().call("relay_await", args)
        });
        wait_for(&relay, "orch-wait@phone");
        std::fs::remove_file(relay.dir.join("remote.json")).unwrap();
        let started = Instant::now();
        let refusal = wait.join().unwrap().unwrap_err();
        assert!(refusal.contains("no longer has access"), "{refusal}");
        assert!(started.elapsed() < Duration::from_millis(7500));
    });
}

/// One place left, many senders at the same moment: one of them gets it.
#[test]
fn two_sends_at_once_do_not_both_take_the_last_place() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    for _ in 0..499 {
        laptop.post_send(mail("a@laptop", "x"));
    }
    for round in 0..8 {
        let together = std::sync::Barrier::new(12);
        let sent = std::thread::scope(|scope| {
            let senders: Vec<_> = (0..12)
                .map(|_| {
                    scope.spawn(|| {
                        together.wait();
                        relay.device(LAPTOP).post_send(mail("a@laptop", "x")).0
                    })
                })
                .collect();
            let answers = senders.into_iter().map(|s| s.join().unwrap());
            answers.filter(|status| *status == 200).count()
        });
        assert_eq!(sent, 1, "round {round}");
        let oldest = json!({"agent": "a", "ids": ids(&laptop.inbox("a")[..1])});
        assert_eq!(laptop.call("relay_consume", oldest).unwrap()["consumed"], 1);
    }
}

#[test]
fn a_device_has_at_most_48_open_tasks() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).with_tasks();
    let args = json!({"agent": "orch-foo", "timeout_s": 60});
    let tasks: Vec<Value> = (0..48)
        .map(|_| laptop.call("relay_await", args.clone()).unwrap()["taskId"].clone())
        .collect();
    let refusal = laptop.call("relay_await", args.clone()).unwrap_err();
    assert!(refusal.contains("48"), "{refusal}");
    let phone = relay.device(PHONE).with_tasks();
    phone.call("relay_await", args.clone()).unwrap();
    laptop.rpc("tasks/cancel", json!({"taskId": tasks[0]}));
    until("a task that ended makes room", || {
        laptop.call("relay_await", args.clone()).is_ok()
    });
}

/// In a session a wait goes on after its connection is gone, so counting
/// responses alone would let them pile up.
#[test]
fn waits_whose_client_hung_up_still_count() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    for id in 100..148 {
        let call = json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {
            "name": "relay_await", "arguments": {"agent": "orch-foo", "timeout_s": 600}}});
        assert_eq!(laptop.begin("POST", &call.to_string()).0, 200);
    }
    let other = relay.device(LAPTOP);
    let status = |client: &Client| client.call("relay_status", json!({}));
    let mut refusal = String::new();
    until("the 48 waits run", || {
        refusal = status(&other).err().unwrap_or_default();
        !refusal.is_empty()
    });
    assert!(refusal.contains("48 calls"), "{refusal}");
    assert!(status(&relay.device(PHONE)).is_ok());
    // The end of the session ends its waits.
    let id = laptop.session.as_deref().unwrap();
    laptop.http("DELETE", "/mcp", &[("Mcp-Session-Id", id)], "");
    until("the places come back", || status(&other).is_ok());
}

#[test]
fn a_device_sends_only_the_kinds_of_the_list() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let message = |kind| json!({"sender": "a", "to": "orch-old", "kind": kind, "body": "x"});
    for kind in "doorbell ring blocker incident peer question answer job other".split(' ') {
        assert_eq!(laptop.post_send(message(kind)).0, 200, "{kind}");
    }
    let message = |kind| json!({"sender": "a", "to": "orch-mac", "kind": kind, "body": "x"});
    for kind in [
        "operator",
        "Operator",
        "OPERATOR",
        " operator ",
        "oper ator",
        "operator\u{200b}",
        "0perator",
        "\u{43e}perator",
        "the operator",
        "OPERATOR GO",
        "approval",
        "Peer",
    ] {
        assert_eq!(laptop.post_send(message(kind)).0, 400, "{kind:?}");
        assert!(laptop.call("relay_send", message(kind)).is_err());
    }
    assert!(relay.on_mac().inbox("orch-mac").is_empty());
    assert_eq!(relay.on_mac().post_send(message("operator")).0, 200);
}

/// The database becomes a directory, so opening it fails.
#[test]
#[cfg(unix)]
fn a_device_never_sees_where_the_database_is() {
    let relay = Relay::start(Some(GOOD));
    let db = relay.dir.join("relay.db");
    std::fs::remove_file(&db).unwrap();
    std::fs::create_dir(&db).unwrap();
    let path = relay.dir.to_str().unwrap();
    let send = json!({"sender": "a", "to": "b", "kind": "peer", "body": "x"});
    let answers = |client: &Client| {
        let wait = json!({"agent": "a", "timeout_s": 1});
        [
            client.post_send(send.clone()).1,
            client.call("relay_send", send.clone()).unwrap_err(),
            client
                .call("relay_inbox", json!({"agent": "a"}))
                .unwrap_err(),
            client.call("relay_status", json!({})).unwrap_err(),
            client.call("relay_await", wait).unwrap_err(),
        ]
    };
    for answer in answers(&relay.device(LAPTOP)) {
        assert!(!answer.contains(path), "{answer}");
        assert!(!answer.contains("unable to open"), "{answer}");
    }
    let audit = format!("{:?}", relay.audit());
    assert!(audit.contains("unable to open"), "{audit}");
    for answer in answers(&relay.on_mac()) {
        assert!(answer.contains(path), "{answer}");
    }
}

#[test]
fn a_device_has_at_most_32_sessions_and_the_oldest_makes_room() {
    let relay = Relay::start(Some(GOOD));
    let phone = relay.device(PHONE).open();
    let mut sessions: Vec<Client> = (0..32).map(|_| relay.device(LAPTOP).open()).collect();
    let works = |client: &Client| client.call("relay_status", json!({})).is_ok();
    assert!(sessions.iter().all(works));
    sessions.push(relay.device(LAPTOP).open());
    let id = sessions.remove(0).session.unwrap();
    let list = json!({"jsonrpc": "2.0", "id": 7, "method": "tools/list"}).to_string();
    let oldest = relay
        .device(LAPTOP)
        .http("POST", "/mcp", &[("Mcp-Session-Id", &id)], &list);
    assert_eq!(oldest.status, 404);
    assert!(sessions.iter().all(works) && works(&phone));
}

#[test]
fn a_wait_whose_token_was_replaced_does_not_hand_over_the_message() {
    let relay = Relay::start(Some(GOOD));
    std::thread::scope(|scope| {
        let wait = scope.spawn(|| {
            let args = json!({"agent": "orch-gone", "timeout_s": 15});
            relay.device(LAPTOP).open().call("relay_await", args)
        });
        wait_for(&relay, "orch-gone@laptop");
        relay.configure(NEW_TOKEN);
        relay
            .on_mac()
            .send("orch-mac", "orch-gone@laptop", "secret-body")
            .unwrap();
        let refusal = wait.join().unwrap().unwrap_err();
        assert!(refusal.contains("no longer has access"), "{refusal}");
        assert!(!refusal.contains("secret-body"), "{refusal}");
    });
    assert_eq!(relay.device(NEW_LAPTOP).inbox("orch-gone").len(), 1);
}

#[test]
#[cfg(unix)]
fn a_pipe_as_config_blocks_nothing_and_lets_nobody_in() {
    let to_pipe = |relay: &Relay| {
        let path = relay.dir.join("remote.json");
        let _ = std::fs::remove_file(&path);
        let mut mkfifo = Command::new("mkfifo");
        let made = mkfifo.args(["-m", "600"]).arg(&path).status();
        assert!(made.unwrap().success());
    };
    assert_off(&Relay::start_with(None, to_pipe), "a pipe");
    let relay = Relay::start(Some(GOOD));
    assert_eq!(relay.device(LAPTOP).health(), 200);
    to_pipe(&relay);
    assert_eq!(relay.device(LAPTOP).health(), 401);
    assert_eq!(http(relay.local, "GET", "/health", &[], "").status, 200);
}

#[test]
fn refused_logins_after_the_first_are_counted_in_one_line() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_REFUSAL_LOG_S", "2");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    for _ in 0..6 {
        assert_eq!(http(relay.remote, "GET", "/health", &[], "").status, 401);
    }
    let counts = || -> Vec<u64> {
        let audit = std::fs::read_to_string(relay.dir.join("audit.jsonl")).unwrap();
        // The last line may be half written.
        let events = audit
            .lines()
            .filter_map(|l| serde_json::from_str::<Value>(l).ok());
        let refused = events.filter(|e| e["event"] == "remote_refused");
        refused.map(|e| e["count"].as_u64().unwrap()).collect()
    };
    assert_eq!(counts(), [1]);
    until("a second line", || counts().len() > 1);
    assert_eq!(counts(), [1, 5]);
}

/// A tool call as a client writes it.
fn call(id: Value, tool: &str, args: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
        "params": {"name": tool, "arguments": args}})
}

/// rmcp finds the stream of an answer by the id alone.
#[test]
fn an_id_in_use_is_refused_and_its_holder_goes_on() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let wait = json!({"agent": "orch-wait", "timeout_s": 60});
    let (status, mut held) = laptop.begin(
        "POST",
        &call(json!("one"), "relay_await", wait.clone()).to_string(),
    );
    assert_eq!(status, 200);
    wait_for(&relay, "orch-wait@laptop");
    // rmcp ends the holder's stream for whoever comes back for it, also with an
    // event that never was. The id must not look free then.
    let last = first_event(&mut held);
    let number: u64 = last.strip_prefix("0/").unwrap().parse().unwrap();
    let session = laptop.session.as_deref().unwrap();
    let still_in_use = |what: &str| {
        let refused = laptop.post(&call(json!("one"), "relay_status", json!({})));
        assert_eq!(refused.status, 400, "{what}: {}", refused.body);
    };
    let other_call = call(json!("two"), "relay_status", json!({})).to_string();
    for made_up in [
        format!("99/{number}"),
        format!("1/{number}"),
        format!("0/{}", number + 1),
        format!("0/{number}/0"),
        format!("/{number}"),
        "last".to_string(),
    ] {
        for body in ["", &other_call] {
            let headers = [("Mcp-Session-Id", session), ("Last-Event-ID", &made_up)];
            let answer = laptop.http("GET", "/mcp", &headers, body);
            assert_eq!(
                (answer.status, answer.body.as_str()),
                (200, ""),
                "{made_up}"
            );
            still_in_use(&made_up);
        }
    }
    // The standing stream has only an index, and no request hangs on it.
    let bearer = format!("Bearer {LAPTOP}");
    let headers = [
        ("Host", HOST),
        ("Accept", "text/event-stream"),
        ("Authorization", &bearer),
        ("Mcp-Session-Id", session),
        ("Last-Event-ID", "99"),
    ];
    let (status, mut standing) = begin(relay.remote, "GET", "/mcp", &headers, "");
    assert_eq!((status, first_event(&mut standing).as_str()), (200, "0"));
    still_in_use("the standing stream");
    for tool in ["relay_status", "relay_await"] {
        let refused = laptop.post(&call(json!("one"), tool, wait.clone()));
        assert_eq!(refused.status, 400, "{tool}: {}", refused.body);
        let error: Value = serde_json::from_str(&refused.body).unwrap();
        assert_eq!(error["id"], "one");
        assert!(error["error"]["message"]
            .as_str()
            .unwrap()
            .contains("in use"));
    }
    // The same id in another session, or as a number, is another id.
    let other = relay.device(LAPTOP).open();
    for (client, id) in [(&other, json!("one")), (&laptop, json!(1))] {
        assert_eq!(
            client.post(&call(id, "relay_status", json!({}))).status,
            200
        );
    }
    relay
        .on_mac()
        .send("orch-mac", "orch-wait@laptop", "for the holder")
        .unwrap();
    let mut answer = String::new();
    held.read_to_string(&mut answer).unwrap();
    assert!(answer.contains("for the holder"), "{answer}");
}

#[test]
fn an_id_is_free_again_after_an_answer_a_cancel_and_a_hang_up() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let ask = |id: i64| {
        let status = call(json!(id), "relay_status", json!({}));
        laptop.post(&status).status
    };
    let wait = |id: i64, agent: &str, timeout_s: u64| {
        let args = json!({"agent": agent, "timeout_s": timeout_s});
        let begun = laptop.begin("POST", &call(json!(id), "relay_await", args).to_string());
        assert_eq!(begun.0, 200);
        wait_for(&relay, &format!("{agent}@laptop"));
        begun.1
    };
    // At once after an answer.
    for _ in 0..50 {
        assert_eq!(ask(50), 200);
    }
    let held = wait(51, "orch-cancel", 60);
    assert_eq!(ask(51), 400);
    let cancel = json!({"jsonrpc": "2.0", "method": "notifications/cancelled",
        "params": {"requestId": 51}});
    assert_eq!(laptop.post(&cancel).status, 202);
    until("free after a cancel", || ask(51) == 200);
    drop(held);
    // The wait goes on without its client, so its id stays in use.
    drop(wait(52, "orch-hang-up", 4));
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(ask(52), 400);
    until("free when the wait is over", || ask(52) == 200);
    // A client that comes back takes the stream over, and the id with it.
    let mut lost = wait(53, "orch-back", 60);
    let last = first_event(&mut lost);
    drop(lost);
    let session = laptop.session.as_deref().unwrap();
    std::thread::scope(|scope| {
        let back = scope.spawn(|| {
            let headers = [("Mcp-Session-Id", session), ("Last-Event-ID", &last)];
            laptop.http("GET", "/mcp", &headers, "").body
        });
        std::thread::sleep(Duration::from_secs(1));
        assert_eq!(ask(53), 400);
        assert!(!back.is_finished());
        let mail = relay.on_mac().send("orch-mac", "orch-back@laptop", "late");
        mail.unwrap();
        let answer = back.join().unwrap();
        assert!(answer.contains("late"), "{answer}");
    });
    until("free after that", || ask(53) == 200);
}

#[test]
fn a_long_id_and_a_long_progress_token_are_refused() {
    let relay = Relay::start(Some(GOOD));
    let (fits, long) = ("i".repeat(128), "i".repeat(129));
    let old = relay.device(LAPTOP).open();
    let send = |id: &Value, token: &Value| {
        let mut message = call(id.clone(), "relay_send", mail("orch-mac", "x"));
        message["params"]["_meta"] = json!({"progressToken": token});
        let in_session = old.post(&message).status;
        let meta = &mut message["params"]["_meta"];
        meta["io.modelcontextprotocol/protocolVersion"] = json!("2026-07-28");
        meta["io.modelcontextprotocol/clientInfo"] = json!({"name": "test", "version": "1"});
        meta["io.modelcontextprotocol/clientCapabilities"] = json!({});
        let headers = [
            ("MCP-Protocol-Version", "2026-07-28"),
            ("Mcp-Method", "tools/call"),
            ("Mcp-Name", "relay_send"),
        ];
        let text = message.to_string();
        let alone = relay.device(LAPTOP).http("POST", "/mcp", &headers, &text);
        (in_session, alone.status)
    };
    assert_eq!(send(&json!(fits), &json!(fits)), (200, 200));
    assert_eq!(send(&json!(7), &json!(7)), (200, 200));
    for bad in [json!(long), json!(1.5), json!([1])] {
        assert_eq!(send(&bad, &json!(7)), (400, 400), "id {bad}");
        assert_eq!(send(&json!(7), &bad), (400, 400), "token {bad}");
    }
    assert_eq!(relay.on_mac().inbox("orch-mac").len(), 4);
    // The key twice: what the gate looks at is what rmcp gets.
    let status = call(json!("short"), "relay_status", json!({})).to_string();
    let twice = status.replacen('{', &format!(r#"{{"id":"{long}","#), 1);
    let session = [("Mcp-Session-Id", old.session.as_deref().unwrap())];
    let answer = old.http("POST", "/mcp", &session, &twice);
    assert!(!answer.body.contains(&long), "{}", answer.body);
    // Twice an id that may be: rmcp takes no key that is there twice, so this
    // works only with the text that the gate has written again.
    let twice = status.replacen('{', r#"{"id":"first","#, 1);
    let answer = old.http("POST", "/mcp", &session, &twice);
    assert_eq!(answer.status, 200, "{}", answer.body);
    assert!(answer.body.contains(r#""id":"short""#), "{}", answer.body);
    // No batch gets past rmcp, so no request hides in one.
    let batch = format!("[{status}]");
    assert_eq!(old.http("POST", "/mcp", &session, &batch).status, 400);
}

/// Before there was a limit, 600 pairs with one long id each kept 150 MB for the
/// life of the session.
#[test]
#[cfg(target_os = "linux")]
fn pairs_of_requests_with_one_id_leave_nothing_behind() {
    let _one = MANY_SOCKETS.lock().unwrap_or_else(|e| e.into_inner());
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    for (what, long) in [("ids of 100 bytes", 100), ("ids of 240 kB", 240_000)] {
        let before = relay.peak_mb();
        for n in 0..600 {
            let id = format!("{n}-{}", "i".repeat(long));
            let send = call(json!(id), "relay_send", mail("a@laptop", "x")).to_string();
            let pair = [laptop.begin("POST", &send), laptop.begin("POST", &send)];
            drop(pair);
        }
        let after = relay.peak_mb();
        say(&format!(
            "600 pairs, {what}: peak {before} MB before, {after} MB after"
        ));
        assert!(after < before + 25, "{what}: {before} MB, then {after} MB");
    }
}

/// A wait whose answer comes while its client is away. The client comes back
/// with the id of the last event it had.
#[test]
fn a_client_that_missed_an_answer_is_told_so() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let session = laptop.session.as_deref().unwrap();
    let begin = |id: i64, agent: &str| {
        let args = json!({"agent": agent, "timeout_s": 60});
        let begun = laptop.begin("POST", &call(json!(id), "relay_await", args).to_string());
        assert_eq!(begun.0, 200);
        wait_for(&relay, &format!("{agent}@laptop"));
        let mut stream = begun.1;
        (first_event(&mut stream), stream)
    };
    let come_back = |last: &str| {
        let headers = [("Mcp-Session-Id", session), ("Last-Event-ID", last)];
        let answer = laptop.http("GET", "/mcp", &headers, "");
        assert_eq!(answer.status, 200);
        answer.body
    };
    let mail = |agent: &str, body: &str| {
        let to = format!("{agent}@laptop");
        relay.on_mac().send("orch-mac", &to, body).unwrap();
        until("the wait is over", || {
            let status = http(relay.local, "GET", "/status", &[], "").body;
            let status: Value = serde_json::from_str(&status).unwrap();
            !status["awaiting"].as_array().unwrap().contains(&json!(to))
        });
    };
    let told = |answer: &str, id: i64| {
        let data = answer.lines().find_map(|l| l.strip_prefix("data: {"));
        let data = data.unwrap_or_else(|| panic!("nothing in {answer:?}"));
        let data: Value = serde_json::from_str(&format!("{{{data}")).unwrap();
        assert_eq!(data["id"], id);
        assert_eq!(data["result"]["isError"], true);
        let text = data["result"]["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("relay_inbox"), "{text}");
        assert!(!text.contains("secret-body"), "{text}");
    };
    let (last, stream) = begin(31, "orch-away");
    drop(stream);
    std::thread::sleep(Duration::from_millis(500));
    mail("orch-away", "secret-body");
    told(&come_back(&last), 31);
    told(&come_back(&last), 31);
    assert_eq!(laptop.inbox("orch-away")[0]["body"], "secret-body");

    // Back in time, and away again before the mail.
    let (last, stream) = begin(32, "orch-twice");
    drop(stream);
    let bearer = format!("Bearer {LAPTOP}");
    let headers = [
        ("Host", HOST),
        ("Accept", "text/event-stream"),
        ("Authorization", &bearer),
        ("Mcp-Session-Id", session),
        ("Last-Event-ID", &last),
    ];
    let again = crate::begin(relay.remote, "GET", "/mcp", &headers, "");
    assert_eq!(again.0, 200);
    std::thread::sleep(Duration::from_millis(500));
    drop(again);
    std::thread::sleep(Duration::from_millis(500));
    mail("orch-twice", "secret-body");
    told(&come_back(&last), 32);

    // The relay got rid of the answer, but the client comes back with an event
    // from before it: something in between has swallowed it.
    let (last, mut stream) = begin(33, "orch-here");
    mail("orch-here", "secret-body");
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    assert!(answer.contains("secret-body"), "{answer}");
    told(&come_back(&last), 33);
    // Who comes back with the answer's own event is told nothing, nor is who
    // makes up a later one, nor another device.
    let own = answer.lines().rev().find_map(|l| l.strip_prefix("id: "));
    let own = own.unwrap();
    assert_eq!(come_back(own), "");
    assert_eq!(come_back(&own.replacen('1', "2", 1)), "");
    let headers = [("Mcp-Session-Id", session), ("Last-Event-ID", "0/1")];
    let phone = relay.device(PHONE).http("GET", "/mcp", &headers, "");
    assert_eq!(phone.status, 404);
}

#[test]
fn the_last_48_missed_answers_of_a_device_are_remembered() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP).open();
    let phone = relay.device(PHONE).open();
    let miss = |client: &Client, agent: &str| {
        let args = json!({"agent": agent, "timeout_s": 60});
        let wait = call(json!(agent), "relay_await", args).to_string();
        let mut stream = client.begin("POST", &wait).1;
        let last = first_event(&mut stream);
        wait_for(&relay, agent);
        drop(stream);
        std::thread::sleep(Duration::from_millis(100));
        relay.on_mac().send("orch-mac", agent, "x").unwrap();
        let status = call(json!(agent), "relay_status", json!({}));
        until("the wait is over", || client.post(&status).status == 200);
        last
    };
    let told_to = |client: &Client, last: &str| {
        let session = client.session.as_deref().unwrap();
        let headers = [("Mcp-Session-Id", session), ("Last-Event-ID", last)];
        let answer = client.http("GET", "/mcp", &headers, "");
        answer.body.contains("relay_inbox")
    };
    let told = |last: &str| told_to(&laptop, last);
    let of_phone = miss(&phone, "orch-0@phone");
    let missed: Vec<String> = (0..49)
        .map(|n| miss(&laptop, &format!("orch-{n}@laptop")))
        .collect();
    assert!(!told(&missed[0]), "the oldest one makes room");
    assert!(missed[1..].iter().all(|last| told(last)));
    assert!(told_to(&phone, &of_phone), "each device has its own 48");
    // As many of those whose answer went out, with a count of their own.
    let had: Vec<String> = (0..49)
        .map(|_| {
            let answer = laptop.post(&call(json!("quick"), "relay_status", json!({})));
            let first = answer.body.lines().find_map(|l| l.strip_prefix("id: "));
            first.unwrap().to_string()
        })
        .collect();
    assert!(!told(&had[0]), "the oldest one makes room");
    assert!(had[1..].iter().chain(&missed[1..]).all(|last| told(last)));
}

/// The file is gone at one check and back before the connections are closed.
#[test]
fn a_device_that_is_back_in_time_keeps_its_connection() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_CHECK_S", "4");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    let mut idle = TcpStream::connect(("127.0.0.1", relay.remote)).unwrap();
    let ask =
        format!("GET /health HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {PHONE}\r\n\r\n");
    idle.write_all(ask.as_bytes()).unwrap();
    std::thread::scope(|scope| {
        let wait = scope.spawn(|| {
            let args = json!({"agent": "orch-wait", "timeout_s": 60});
            relay.device(PHONE).open().call("relay_await", args)
        });
        wait_for(&relay, "orch-wait@phone");
        std::fs::remove_file(relay.dir.join("remote.json")).unwrap();
        // Its end is the check that found nothing; the connections have 2 s more.
        wait.join().unwrap().unwrap_err();
        relay.configure(GOOD);
    });
    assert!(!ends(&mut idle, Duration::from_secs(4)));
    idle.write_all(ask.as_bytes()).unwrap();
    read_within(&idle, Duration::from_secs(10));
    let mut answer = [0; 12];
    idle.read_exact(&mut answer).unwrap();
    assert_eq!(&answer, b"HTTP/1.1 200");
}

/// Often it is one name that nobody reads. The refusal says which.
#[test]
fn a_refusal_names_the_recipient_that_holds_the_most() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    relay
        .on_mac()
        .post_send(mail("orch-tpyo", "not the laptop's"));
    for n in 0..500 {
        let to = ["orch-tpyo", "orch-mac"][usize::from(n % 5 == 0)];
        assert_eq!(laptop.post_send(mail(to, "x")).0, 200);
    }
    let refused = laptop.post_send(mail("orch-mac", "x"));
    assert_eq!(refused.0, 400);
    assert!(
        refused.1.contains("orch-tpyo has the most of them, 400"),
        "{}",
        refused.1
    );

    let phone = relay.device(PHONE);
    let big = "x".repeat(100_000);
    for n in 0..83 {
        let to = ["orch-big", "orch-mac"][usize::from(n < 20)];
        assert_eq!(phone.post_send(mail(to, &big)).0, 200);
    }
    for _ in 0..70 {
        assert_eq!(phone.post_send(mail("orch-mac", "x")).0, 200);
    }
    let refused = phone.post_send(mail("orch-mac", &big));
    assert_eq!(refused.0, 400);
    assert!(
        refused
            .1
            .contains("orch-big has the most of it, 6300000 bytes"),
        "{}",
        refused.1
    );
}

/// Without this a message that a device has put off wakes it again and again.
#[test]
fn a_wait_of_a_device_leaves_out_what_it_has_put_off() {
    let relay = Relay::start(Some(GOOD));
    for (client, agent) in [
        (relay.device(LAPTOP), "orch-new"),
        (relay.device(LAPTOP).open(), "orch-old"),
    ] {
        let to = format!("{agent}@laptop");
        let send = |body: &str| {
            let sent = relay.on_mac().send("orch-mac", &to, body);
            sent.unwrap()["id"].as_i64().unwrap()
        };
        let wait = |after: i64| {
            let args = json!({"agent": agent, "timeout_s": 1, "after_id": after});
            client.call("relay_await", args).unwrap()
        };
        let first = send("later");
        let over = wait(first);
        assert_eq!(over["timed_out"], true, "{over}");
        assert_eq!(over["deferred"], 1);
        let second = send("now");
        let woken = wait(first);
        assert_eq!(ids(woken["messages"].as_array().unwrap()), [second]);
        assert_eq!(woken["deferred"], 1);
        let all = wait(0);
        assert_eq!(ids(all["messages"].as_array().unwrap()), [first, second]);
        assert_eq!(all["deferred"], 0);
    }
}

/// Each limit with a request that breaks no other one.
#[test]
fn the_limits_of_a_request_hold_one_by_one() {
    let relay = Relay::start(Some(GOOD));
    let laptop = relay.device(LAPTOP);
    let with = |pad: Value| {
        let mut message = mail("orch-mac", "x");
        message["pad"] = pad;
        message
    };
    let empty = with(json!("")).to_string().len();
    for (bytes, status) in [(256 * 1024, 200), (256 * 1024 + 1, 413)] {
        let message = with(json!("x".repeat(bytes - empty)));
        assert_eq!(laptop.post_send(message).0, status, "{bytes} bytes");
    }
    // The message itself has 6, and the list is one more.
    for (inner, status) in [(249, 200), (250, 413)] {
        let message = with(json!(vec![json!([]); inner]));
        assert_eq!(
            laptop.post_send(message).0,
            status,
            "{} brackets",
            inner + 7
        );
    }
}

/// The reason in the result of a task, which nobody asks for before the file
/// is right again.
#[test]
fn a_task_says_that_the_file_could_not_be_read() {
    let mut daemon = Command::new(BIN);
    daemon.env("ORG_RELAY_TEST_CHECK_S", "1");
    let relay = Relay::launch(Some(GOOD), |_| {}, daemon);
    let phone = relay.device(PHONE).with_tasks();
    let args = json!({"agent": "orch-task", "timeout_s": 60});
    let task = phone.call("relay_await", args).unwrap()["taskId"].clone();
    std::fs::write(relay.dir.join("remote.json"), "{").unwrap();
    std::thread::sleep(Duration::from_secs(4));
    relay.configure(GOOD);
    let result = phone.rpc("tasks/get", json!({"taskId": task})).to_string();
    assert!(result.contains("cannot read its list"), "{result}");
}
