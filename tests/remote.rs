//! The listener for a second device (#52), black box: the real binary on its
//! own two ports with its own database. Requests are written by hand over
//! HTTP/1.0 so that a header can be missing, doubled or wrong, and so that the
//! end of an answer is the end of the connection.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU16, Ordering};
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
        let child = Command::new(env!("CARGO_BIN_EXE_org-relay"))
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
        relay
    }

    fn configure(&self, text: &str) {
        let path = self.dir.join("remote.json");
        let text = text
            .replace("$PORT", &self.remote.to_string())
            .replace("$LOCAL", &self.local.to_string());
        std::fs::write(&path, text).unwrap();
        self.mode(0o600);
    }

    #[cfg(unix)]
    fn mode(&self, mode: u32) {
        use std::os::unix::fs::PermissionsExt;
        let to = std::fs::Permissions::from_mode(mode);
        std::fs::set_permissions(self.dir.join("remote.json"), to).unwrap();
    }
    #[cfg(not(unix))]
    fn mode(&self, _: u32) {}

    fn stderr(&self) -> String {
        std::fs::read_to_string(self.dir.join("stderr")).unwrap_or_default()
    }

    fn audit(&self) -> Vec<Value> {
        std::fs::read_to_string(self.dir.join("audit.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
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

    fn rpc(&self, method: &str, mut params: Value) -> Value {
        let answer = if self.session.is_some() {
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
        };
        let text = answer
            .body
            .lines()
            .filter_map(|l| l.strip_prefix("data: "))
            .rfind(|l| l.starts_with('{'))
            .unwrap_or(&answer.body);
        serde_json::from_str(text)
            .unwrap_or_else(|e| panic!("{method}: {e}: {} {}", answer.head, answer.body))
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
