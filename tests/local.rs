//! The local port and the files of a real daemon, on its own port and database.
//! Unix only: on Windows the port checks nothing and files have no mode.
#![cfg(unix)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::Barrier;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

const BIN: &str = env!("CARGO_BIN_EXE_org-relay");

struct Relay {
    child: Option<Child>,
    dir: PathBuf,
    port: u16,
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

/// Below the ports of tests/remote.rs and tests/nudge.rs.
fn free_port() -> u16 {
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let base = 14_000 + (std::process::id() % 4_000) as u16;
    loop {
        let port = base + NEXT.fetch_add(1, Ordering::Relaxed);
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
}

impl Relay {
    /// The folder is there, the daemon not yet.
    fn new() -> Relay {
        let port = free_port();
        let name = format!("org-relay-local-{}-{port}", std::process::id());
        let dir = std::env::temp_dir().join(name);
        std::fs::create_dir_all(&dir).unwrap();
        Relay {
            child: None,
            dir,
            port,
        }
    }

    /// With a umask that takes nothing away, so that a file is private only when
    /// the daemon makes it so.
    fn start(self) -> Relay {
        self.start_after("umask 000")
    }

    fn start_after(mut self, first: &str) -> Relay {
        let child = Command::new("/bin/sh")
            .args(["-c", &format!("{first}; exec \"$0\""), BIN])
            .env("ORG_RELAY_PORT", self.port.to_string())
            .env("ORG_RELAY_DB", self.dir.join("relay.db"))
            .env("ORG_RELAY_NUDGE", "0")
            .env_remove("ORG_RELAY_AUDIT")
            .env_remove("ORG_RELAY_ACCESS")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
        self.child = Some(child.unwrap());
        let deadline = Instant::now() + Duration::from_secs(20);
        while TcpStream::connect(("127.0.0.1", self.port)).is_err() {
            assert!(Instant::now() < deadline, "no daemon");
            std::thread::sleep(Duration::from_millis(50));
        }
        self
    }

    fn http(&self, method: &str, path: &str, headers: &str, body: &str) -> (u16, String) {
        let mut stream = TcpStream::connect(("127.0.0.1", self.port)).unwrap();
        let time = Some(Duration::from_secs(30));
        stream.set_read_timeout(time).unwrap();
        let length = body.len();
        let host = match headers.contains("Host: ") {
            true => "",
            false => "Host: localhost\r\n",
        };
        let request = format!(
            "{method} {path} HTTP/1.0\r\n{host}Content-Type: application/json\r\n\
             Accept: application/json, text/event-stream\r\n{headers}Content-Length: {length}\r\n\r\n{body}"
        );
        stream.write_all(request.as_bytes()).unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        let (head, body) = answer.split_once("\r\n\r\n").unwrap();
        let status = head.split(' ').nth(1).unwrap().parse().unwrap();
        (status, body.to_string())
    }

    fn send(&self, to: &str) -> (u16, String) {
        let message = json!({"sender": "a", "to": to, "kind": "peer", "body": "x"});
        self.http("POST", "/send", "", &message.to_string())
    }

    /// One tool call in the 2026-07-28 protocol, which needs no session.
    fn call(&self, tool: &str, args: Value) {
        self.call_with("", tool, args);
    }

    fn call_with(&self, headers: &str, tool: &str, args: Value) {
        let message = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
            "name": tool, "arguments": args, "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
                "io.modelcontextprotocol/clientCapabilities": {}}}});
        let headers = format!(
            "{headers}MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: tools/call\r\nMcp-Name: {tool}\r\n"
        );
        let (status, body) = self.http("POST", "/mcp", &headers, &message.to_string());
        assert_eq!(status, 200, "{tool}: {body}");
        assert!(!body.contains("\"isError\":true"), "{tool}: {body}");
    }

    /// Messages waiting for this name.
    fn queued(&self, name: &str) -> usize {
        let db = rusqlite::Connection::open(self.dir.join("relay.db")).unwrap();
        let count = "SELECT COUNT(*) FROM messages WHERE recipient = ?1 AND consumed_at IS NULL";
        db.query_row(count, [name], |row| row.get(0)).unwrap()
    }

    fn mode(&self, file: &str) -> u32 {
        let path = self.dir.join(file);
        let is = std::fs::metadata(&path).unwrap_or_else(|e| panic!("{file}: {e}"));
        is.permissions().mode() & 0o7777
    }

    fn set_mode(&self, file: &str, mode: u32) {
        let mode = std::fs::Permissions::from_mode(mode);
        std::fs::set_permissions(self.dir.join(file), mode).unwrap();
    }
}

#[test]
fn new_files_are_for_their_user_only() {
    let relay = Relay::new().start();
    // SQLite removes -wal and -shm when nobody has the database open.
    let db = rusqlite::Connection::open(relay.dir.join("relay.db")).unwrap();
    let count = "SELECT COUNT(*) FROM messages";
    let _: usize = db.query_row(count, [], |row| row.get(0)).unwrap();
    assert_eq!(relay.send("b").0, 200);
    let on = json!({"stream": "access", "enabled": true});
    relay.call("relay_observability_set", on);
    relay.call("relay_status", json!({}));
    for file in [
        "relay.db",
        "relay.db-wal",
        "relay.db-shm",
        "audit.jsonl",
        "access.jsonl",
        "relay-observability.json",
    ] {
        assert_eq!(relay.mode(file), 0o600, "{file}: {:o}", relay.mode(file));
    }
}

#[test]
fn files_that_others_can_read_are_put_right_at_the_start() {
    let relay = Relay::new();
    let db = rusqlite::Connection::open(relay.dir.join("relay.db")).unwrap();
    db.query_row("PRAGMA journal_mode = WAL", [], |_| Ok(()))
        .unwrap();
    db.execute_batch("CREATE TABLE old (x); INSERT INTO old VALUES (1);")
        .unwrap();
    let ours = [
        "relay.db",
        "relay.db-wal",
        "relay.db-shm",
        "audit.jsonl",
        "audit.jsonl.1",
        "audit.jsonl.2",
        "access.jsonl",
        "access.jsonl.1",
        "nudge.jsonl",
        "nudge.jsonl.1",
        "relay-observability.json",
    ];
    let open = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .clone();
    for file in ours.iter().chain(&["somebody-elses.txt"]) {
        // Not the ones SQLite has made: closing one drops the locks of `db` on it.
        if !relay.dir.join(file).exists() {
            open.open(relay.dir.join(file)).unwrap();
        }
        relay.set_mode(file, 0o644);
    }
    // Full, so the next line starts a new one.
    let full = open.open(relay.dir.join("audit.jsonl")).unwrap();
    full.set_len(10_000_000).unwrap();
    relay.set_mode("", 0o755);

    let relay = relay.start();
    for file in ours {
        assert_eq!(relay.mode(file), 0o600, "{file}: {:o}", relay.mode(file));
    }
    assert_eq!(relay.mode("somebody-elses.txt"), 0o644);
    assert_eq!(relay.mode(""), 0o755, "the folder");

    assert_eq!(relay.send("b").0, 200);
    let size = |file: &str| relay.dir.join(file).metadata().unwrap().len();
    assert_eq!(size("audit.jsonl.1"), 10_000_000, "rotated");
    assert!(size("audit.jsonl") < 1000, "a new one");
    assert_eq!(relay.mode("audit.jsonl"), 0o600);
    assert_eq!(relay.mode("audit.jsonl.1"), 0o600);
}

/// SQLite keeps -wal and -shm where the file is, not where the link is.
#[test]
fn a_linked_database_is_private_where_it_really_is() {
    for is_there in [true, false] {
        let relay = Relay::new();
        std::fs::create_dir(relay.dir.join("real")).unwrap();
        let real = relay.dir.join("real/relay.db");
        // From the folder of the link once, and as a whole path once.
        let to = match is_there {
            true => PathBuf::from("real/relay.db"),
            false => real.clone(),
        };
        std::os::unix::fs::symlink(to, relay.dir.join("relay.db")).unwrap();
        let files = ["real/relay.db", "real/relay.db-wal", "real/relay.db-shm"];
        let old = is_there.then(|| {
            let db = rusqlite::Connection::open(&real).unwrap();
            db.query_row("PRAGMA journal_mode = WAL", [], |_| Ok(()))
                .unwrap();
            db.execute_batch("CREATE TABLE old (x)").unwrap();
            for file in files {
                relay.set_mode(file, 0o644);
            }
            db
        });

        let relay = relay.start();
        // SQLite removes -wal and -shm when nobody has the database open.
        let db = old.unwrap_or_else(|| rusqlite::Connection::open(&real).unwrap());
        let count = "SELECT COUNT(*) FROM messages";
        let _: usize = db.query_row(count, [], |row| row.get(0)).unwrap();
        assert_eq!(relay.send("b").0, 200);
        for file in files {
            let mode = relay.mode(file);
            assert_eq!(mode, 0o600, "{file}, there before: {is_there}: {mode:o}");
        }
        assert_eq!(relay.queued("b"), 1);
        assert_eq!(relay.mode("audit.jsonl"), 0o600, "next to the link");
    }
}

/// 256 is what launchd gives. Perl holds the connections, because this process may
/// have no more than 256 files itself.
#[test]
fn three_hundred_idle_connections_do_not_shut_the_daemon() {
    // -S: without it the shell lowers the hard limit too, for good.
    let relay = Relay::new().start_after("umask 000; ulimit -S -n 256");
    let hold = r#"
        $| = 1;
        for (1..300) {
            my $c = IO::Socket::INET->new(PeerAddr => "127.0.0.1:$ARGV[0]", Timeout => 5) or last;
            push @all, $c;
        }
        print scalar(@all), "\n";
        <STDIN>;
    "#;
    let mut holder = Command::new("/bin/sh")
        .args([
            "-c",
            "ulimit -S -n 1024; exec perl -MIO::Socket::INET -e \"$0\" \"$1\"",
        ])
        .args([hold, &relay.port.to_string()])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut held = String::new();
    BufReader::new(holder.stdout.take().unwrap())
        .read_line(&mut held)
        .unwrap();
    let served = held.trim() == "300" && relay.http("GET", "/status", "", "").0 == 200;
    // Its input ends, and so does it.
    drop(holder.stdin.take());
    holder.wait().unwrap();
    assert!(served, "{} connections", held.trim());
}

#[test]
fn fifty_connections_at_once_are_all_served() {
    let relay = Relay::new().start();
    let together = Barrier::new(50);
    std::thread::scope(|scope| {
        let sends = (0..50).map(|_| {
            scope.spawn(|| {
                together.wait();
                relay.send("crowd")
            })
        });
        for send in sends.collect::<Vec<_>>() {
            let (status, body) = send.join().unwrap();
            assert_eq!(status, 200, "{body}");
        }
    });
    assert_eq!(relay.queued("crowd"), 50);
}

#[test]
fn a_tunnel_to_this_port_is_refused_though_cloudflared_is_the_same_user() {
    let relay = Relay::new().start();
    let through = "CF-Connecting-IP: 203.0.113.7\r\n";
    for (method, path) in [("POST", "/send"), ("GET", "/status"), ("POST", "/mcp")] {
        assert_eq!(relay.http(method, path, through, "{}").0, 403, "{path}");
    }
}

const ROUTES: &[(&str, &str)] = &[
    ("POST", "/mcp"),
    ("GET", "/mcp"),
    ("DELETE", "/mcp"),
    ("POST", "/send"),
    ("OPTIONS", "/send"),
    ("GET", "/status"),
    ("GET", "/no-such-path"),
];

/// Every route refuses a request with these headers, and /health does not.
fn refused_everywhere(all: &[String], why: &str) {
    let relay = Relay::new().start();
    let message = r#"{"sender":"orch","to":"victim","kind":"doorbell","body":"FROM-A-PAGE"}"#;
    for headers in all {
        for (method, path) in ROUTES {
            let (status, body) = relay.http(method, path, headers, message);
            assert_eq!(status, 403, "{method} {path} {headers}: {body}");
            assert!(body.contains(why), "{method} {path} {headers}: {body}");
        }
        assert_eq!(relay.http("GET", "/health", headers, "").0, 200);
    }
    assert_eq!(relay.queued("victim"), 0);
    let audit = std::fs::read_to_string(relay.dir.join("audit.jsonl")).unwrap();
    let lines = audit.matches("local_refused").count();
    assert_eq!(lines, (all.len() * ROUTES.len()).min(20), "{audit}");
    assert!(!audit.contains("FROM-A-PAGE"), "{audit}");
}

#[test]
fn a_request_with_an_origin_is_refused_on_every_route() {
    let origins = ["https://evil.example", "null", "", "http://localhost:3000"];
    refused_everywhere(
        &origins.map(|o| format!("Origin: {o}\r\n")),
        "an Origin header",
    );
}

#[test]
fn a_request_for_another_host_is_refused_on_every_route() {
    let hosts = [
        "evil.example",
        "evil.example:7431",
        "localhost.evil.example",
        "127.0.0.2",
        "localhost\r\nHost: evil.example",
    ];
    refused_everywhere(&hosts.map(|h| format!("Host: {h}\r\n")), "the Host header");
}

#[test]
fn the_names_of_this_machine_are_served_with_and_without_a_port() {
    let relay = Relay::new().start();
    let message = json!({"sender": "a", "to": "b", "kind": "peer", "body": "x"}).to_string();
    let names = ["localhost", "127.0.0.1", "[::1]"];
    for name in names {
        for host in [name.to_string(), format!("{name}:{}", relay.port)] {
            let headers = format!("Host: {host}\r\n");
            let (status, body) = relay.http("POST", "/send", &headers, &message);
            assert_eq!(status, 200, "{host}: {body}");
            let (status, body) = relay.http("GET", "/status", &headers, "");
            assert_eq!(status, 200, "{host}: {body}");
            relay.call_with(&headers, "relay_status", json!({}));
        }
    }
    assert_eq!(relay.queued("b"), 2 * names.len());
}

/// The real thing. It needs a sudo that asks for no password, as on the GitHub
/// runners; without one it says so and tests nothing.
#[test]
fn another_user_of_this_machine_gets_403() {
    let run = |program: &str, args: &[&str]| -> Output {
        let mut command = Command::new(program);
        // The user nobody may not be able to read the folder of this checkout.
        let command = command.args(args).current_dir("/").stdin(Stdio::null());
        command.output().unwrap()
    };
    let as_nobody = ["-n", "-u", "nobody"];
    let allowed = Command::new("sudo")
        .args(as_nobody)
        .arg("true")
        .current_dir("/")
        .stdin(Stdio::null())
        .output()
        .is_ok_and(|out| out.status.success());
    if !allowed {
        // Not println: that is not shown for a test that passes.
        let why = "skipped: another_user_of_this_machine_gets_403 (no sudo -n -u nobody here)";
        let _ = writeln!(std::io::stderr(), "{why}");
        return;
    }

    let relay = Relay::new().start();
    let url = |path: &str| format!("http://127.0.0.1:{}{path}", relay.port);
    let message = r#"{"sender":"orch","to":"victim","kind":"doorbell","body":"FAKE-DONE"}"#;
    let (send, status, mcp, health) = (url("/send"), url("/status"), url("/mcp"), url("/health"));
    let curl = ["curl", "-s", "-m", "20", "-w", " %{http_code}"];
    let posts = [&curl[..], &["-d", message]].concat();
    let gets = curl.to_vec();
    for (curl, url, want) in [
        (&posts, &send, "403"),
        (&posts, &mcp, "403"),
        (&gets, &status, "403"),
        (&gets, &health, "200"),
    ] {
        let args = [&as_nobody[..], &curl[..], &[url.as_str()]].concat();
        let out = run("sudo", &args);
        let said = String::from_utf8_lossy(&out.stdout);
        assert!(said.ends_with(want), "{url} as nobody: {said}");
    }
    assert_eq!(relay.queued("victim"), 0);
    let audit = std::fs::read_to_string(relay.dir.join("audit.jsonl")).unwrap();
    assert_eq!(audit.matches("local_refused").count(), 3, "{audit}");
    assert!(!audit.contains("FAKE-DONE"), "{audit}");

    // The same command without sudo, so that it is the user that made the difference.
    let out = run(posts[0], &[&posts[1..], &[send.as_str()]].concat());
    let said = String::from_utf8_lossy(&out.stdout);
    assert!(said.ends_with("200"), "as this user: {said}");
    assert_eq!(relay.queued("victim"), 1);
}
