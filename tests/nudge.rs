//! relay_status `nudge` of a real daemon, on its own port and database.
//! Unix only: on Windows nudging is off.
#![cfg(unix)]

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU16, Ordering};
use std::time::{Duration, Instant};

use serde_json::Value;

struct Relay {
    child: Child,
    dir: PathBuf,
    port: u16,
}

impl Drop for Relay {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn scratch() -> PathBuf {
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("org-relay-nudge-{}-{n}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Below the ephemeral range and above the ports of tests/remote.rs.
fn free_port() -> u16 {
    static NEXT: AtomicU16 = AtomicU16::new(0);
    let base = 28_000 + (std::process::id() % 4_000) as u16;
    loop {
        let port = base + NEXT.fetch_add(1, Ordering::Relaxed);
        if TcpListener::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
}

fn start(dir: PathBuf, helper: &Path, nudge: Option<&str>) -> Relay {
    let port = free_port();
    let mut daemon = Command::new(env!("CARGO_BIN_EXE_org-relay"));
    daemon
        .env("ORG_RELAY_PORT", port.to_string())
        .env("ORG_RELAY_DB", dir.join("relay.db"))
        .env("ORG_RELAY_NUDGE_HELPER", helper)
        .env_remove("ORG_RELAY_NUDGE")
        .stdout(Stdio::null())
        .stderr(std::fs::File::create(dir.join("stderr")).unwrap());
    if let Some(v) = nudge {
        daemon.env("ORG_RELAY_NUDGE", v);
    }
    let child = daemon.spawn().unwrap();
    Relay { child, dir, port }
}

impl Relay {
    fn nudge(&self) -> Value {
        let deadline = Instant::now() + Duration::from_secs(20);
        let mut stream = loop {
            match TcpStream::connect(("127.0.0.1", self.port)) {
                Ok(s) => break s,
                Err(e) => assert!(Instant::now() < deadline, "no daemon: {e}"),
            }
            std::thread::sleep(Duration::from_millis(50));
        };
        stream
            .set_read_timeout(Some(Duration::from_secs(20)))
            .unwrap();
        let ask = format!(
            "GET /status HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nConnection: close\r\n\r\n",
            self.port
        );
        stream.write_all(ask.as_bytes()).unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        let body = answer.split_once("\r\n\r\n").unwrap().1;
        serde_json::from_str::<Value>(body).unwrap()["nudge"].clone()
    }

    fn stderr(&self) -> String {
        std::fs::read_to_string(self.dir.join("stderr")).unwrap()
    }
}

fn assert_broken(relay: &Relay, what: &str) {
    let nudge = relay.nudge();
    assert_eq!(nudge["enabled"], true, "{what}: {nudge}");
    assert_eq!(nudge.get("helper"), Some(&Value::Null), "{what}: {nudge}");
    let error = nudge["error"].as_str();
    let error = error.unwrap_or_else(|| panic!("{what}: no error in {nudge}"));
    assert!(error.contains("not woken"), "{error}");
    assert!(error.contains("relay-ctl install-daemon"), "{error}");
    assert!(!error.contains('/'), "no path: {error}");
}

#[test]
fn a_missing_helper_is_an_error_and_one_log_line() {
    let dir = scratch();
    let helper = dir.join("nudge-deliver");
    let relay = start(dir, &helper, None);
    assert_broken(&relay, "missing");
    let log = relay.stderr();
    let said: Vec<_> = log
        .lines()
        .filter(|l| l.contains("helper missing"))
        .collect();
    assert_eq!(said.len(), 1, "{log}");
    assert!(said[0].contains(helper.to_str().unwrap()), "{log}");
}

#[test]
fn a_helper_that_can_be_read_is_no_error() {
    let dir = scratch();
    let helper = dir.join("nudge-deliver");
    std::fs::write(&helper, "echo delivered\n").unwrap();
    let relay = start(dir, &helper, None);
    let nudge = relay.nudge();
    assert_eq!(nudge.get("error"), Some(&Value::Null), "{nudge}");
    assert_eq!(nudge["helper"].as_str(), helper.to_str(), "{nudge}");
}

#[test]
fn a_folder_is_not_a_helper() {
    let dir = scratch();
    let helper = dir.join("nudge-deliver");
    std::fs::create_dir(&helper).unwrap();
    assert_broken(&start(dir, &helper, None), "folder");
}

#[test]
fn an_unreadable_file_is_not_a_helper() {
    let dir = scratch();
    let helper = dir.join("nudge-deliver");
    std::fs::write(&helper, "echo delivered\n").unwrap();
    std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o000)).unwrap();
    // Root reads it anyway: nothing to test then.
    if std::fs::File::open(&helper).is_err() {
        assert_broken(&start(dir, &helper, None), "unreadable");
    }
}

#[test]
fn switched_off_is_no_error() {
    let dir = scratch();
    let helper = dir.join("nudge-deliver");
    let relay = start(dir, &helper, Some("off"));
    let nudge = relay.nudge();
    assert_eq!(nudge["enabled"], false, "{nudge}");
    assert_eq!(nudge.get("error"), Some(&Value::Null), "{nudge}");
}
