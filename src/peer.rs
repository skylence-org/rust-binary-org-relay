//! Who may use the local port: programs of the user that runs this daemon.
//! 127.0.0.1 is open to every user of the machine, so the operating system is
//! asked who holds the other end of a connection, before its first request is
//! served. Not found, or no answer, is no. /health stays open.
//!
//! The answer is for one connection. A TCP connection cannot change its two ends,
//! and nothing is remembered by port, so a port that is used again is asked for
//! again. What this does not do: tell the programs of one user apart. Whatever
//! runs as that user can do everything here, a proxy that lets others in too.

use std::io;
use std::net::{SocketAddr, TcpStream};
use std::os::fd::AsFd;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::connect_info::{ConnectInfo, Connected, IntoMakeServiceWithConnectInfo};
use axum::extract::{Request, State};
use axum::http::{header, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use axum::serve::IncomingStream;
use serde_json::{json, Value};
use tokio::sync::{OnceCell, Semaphore};

const STRANGER: &str = "this port serves only the user that runs org-relay, \
    and no process of that user holds the other end of this connection";
const UNKNOWN: &str = "this port serves only the user that runs org-relay, \
    and it could not be found out who holds the other end of this connection";

/// Lookups at one time. Each reads the sockets of all processes of the user.
static LOOKUPS: Semaphore = Semaphore::const_new(4);

/// Audit lines in a minute. The stream keeps its last 10 MB and two backups, and
/// whoever is refused must not be able to push everything else out of them.
const LINES_A_MINUTE: u32 = 20;

/// Whether a process of this user holds the socket from the first address to the
/// second one.
type Lookup = dyn Fn(SocketAddr, SocketAddr) -> io::Result<bool> + Send + Sync;

struct Check {
    lookup: Box<Lookup>,
    audit: Box<dyn Fn(Value) + Send + Sync>,
    lines: Mutex<Lines>,
}

struct Lines {
    since: Instant,
    written: u32,
    left_out: u64,
}

impl Lines {
    /// How many were left out before this one; None to leave this one out too.
    fn next(&mut self, now: Instant) -> Option<u64> {
        if now.duration_since(self.since) >= Duration::from_secs(60) {
            (self.since, self.written) = (now, 0);
        }
        if self.written == LINES_A_MINUTE {
            self.left_out += 1;
            return None;
        }
        self.written += 1;
        Some(std::mem::take(&mut self.left_out))
    }
}

/// The connection that a request came in on.
#[derive(Clone)]
pub struct Caller(Arc<Line>);

struct Line {
    client: SocketAddr,
    /// A second handle on the connection, until the verdict is there.
    socket: Mutex<Option<TcpStream>>,
    verdict: OnceCell<Result<(), String>>,
}

impl Connected<IncomingStream<'_, tokio::net::TcpListener>> for Caller {
    fn connect_info(stream: IncomingStream<'_, tokio::net::TcpListener>) -> Self {
        let socket = stream.io().as_fd().try_clone_to_owned();
        Caller(Arc::new(Line {
            client: *stream.remote_addr(),
            socket: Mutex::new(socket.ok().map(TcpStream::from)),
            verdict: OnceCell::new(),
        }))
    }
}

/// Put the check in front of everything the router has but /health.
pub fn guard(
    router: axum::Router,
    lookup: impl Fn(SocketAddr, SocketAddr) -> io::Result<bool> + Send + Sync + 'static,
    audit: impl Fn(Value) + Send + Sync + 'static,
) -> IntoMakeServiceWithConnectInfo<axum::Router, Caller> {
    let check = Arc::new(Check {
        lookup: Box::new(lookup),
        audit: Box::new(audit),
        lines: Mutex::new(Lines {
            since: Instant::now(),
            written: 0,
            left_out: 0,
        }),
    });
    router
        .layer(axum::middleware::from_fn_with_state(check, only_this_user))
        .into_make_service_with_connect_info()
}

async fn only_this_user(
    State(check): State<Arc<Check>>,
    ConnectInfo(caller): ConnectInfo<Caller>,
    req: Request,
    next: Next,
) -> Response {
    if req.uri().path() == "/health" {
        return next.run(req).await;
    }
    let (line, path) = (caller.0, req.uri().path().chars().take(64).collect());
    let verdict = line.verdict.get_or_init(|| ask(check, line.clone(), path));
    match verdict.await {
        Ok(()) => next.run(req).await,
        // Closed after it, so that a client that is refused by mistake is asked
        // about again when it comes back.
        Err(why) => (
            StatusCode::FORBIDDEN,
            [
                (header::CONTENT_TYPE, "application/json"),
                (header::CONNECTION, "close"),
            ],
            json!({"error": why}).to_string(),
        )
            .into_response(),
    }
}

/// The verdict on a connection, away from the async threads. `path` is what its
/// first request wanted, for the audit line.
async fn ask(check: Arc<Check>, line: Arc<Line>, path: String) -> Result<(), String> {
    let slot = LOOKUPS.acquire().await.expect("never closed");
    let judged = tokio::task::spawn_blocking(move || {
        let _slot = slot;
        let socket = line.socket.lock().unwrap().take();
        let verdict = judge(socket, &check.lookup);
        if let Err(why) = &verdict {
            check.refused(line.client, path, why);
        }
        verdict
    });
    judged.await.unwrap_or_else(|_| Err(UNKNOWN.into()))
}

impl Check {
    fn refused(&self, client: SocketAddr, path: String, why: &str) {
        let left_out = self.lines.lock().unwrap().next(Instant::now());
        if let Some(left_out) = left_out {
            (self.audit)(json!({"event": "local_refused", "peer": client.to_string(),
                "path": path, "reason": why, "left_out_before": left_out}));
        }
    }
}

fn judge(socket: Option<TcpStream>, lookup: &Lookup) -> Result<(), String> {
    let held = |socket: TcpStream| -> io::Result<bool> {
        let (client, daemon) = (socket.peer_addr()?, socket.local_addr()?);
        if !lookup(client, daemon)? {
            return Ok(false);
        }
        // A client that hangs up frees its port, and a program of this user can
        // get that port for a connection of its own to this daemon. The kernel
        // sets that one up only after it has reset this one, and then this one
        // has no peer any more.
        socket.peer_addr().map(|_| true)
    };
    let socket = socket.ok_or_else(|| io::Error::other("no handle on the connection"));
    match socket.and_then(held) {
        Ok(true) => Ok(()),
        Ok(false) => Err(STRANGER.into()),
        Err(e) => Err(format!("{UNKNOWN}: {e}")),
    }
}

/// The lookup of the running daemon. Asked twice before it is no: a process that
/// hands its socket to a child and exits during the first look can hide both.
pub fn held_by_this_user(client: SocketAddr, daemon: SocketAddr) -> io::Result<bool> {
    let uid = crate::sys::euid();
    Ok(held_by(uid, client, daemon)? || held_by(uid, client, daemon)?)
}

#[cfg(target_os = "macos")]
use crate::sys::held_by;

#[cfg(target_os = "linux")]
fn held_by(uid: u32, client: SocketAddr, daemon: SocketAddr) -> io::Result<bool> {
    let table = std::fs::read_to_string("/proc/net/tcp")?;
    if in_table(&table, uid, client, daemon) {
        return Ok(true);
    }
    // A client can come over IPv4 with an IPv6 socket. The file is not there when
    // IPv6 is off.
    match std::fs::read_to_string("/proc/net/tcp6") {
        Ok(table) => Ok(in_table(&table, uid, client, daemon)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// Whether /proc/net/tcp or tcp6 has the socket from `client` to `daemon`, with
/// this uid. The daemon's own socket is there the other way round.
#[cfg(any(target_os = "linux", test))]
fn in_table(table: &str, uid: u32, client: SocketAddr, daemon: SocketAddr) -> bool {
    table.lines().skip(1).any(|row| {
        let row: Vec<&str> = row.split_whitespace().collect();
        let [_, local, remote, state, _, _, _, its_uid, _, inode, ..] = row[..] else {
            return false;
        };
        // ESTABLISHED, FIN_WAIT1, FIN_WAIT2, CLOSE_WAIT, LAST_ACK, CLOSING. Not
        // SYN_SENT: that socket has our address and no connection yet.
        matches!(state, "01" | "04" | "05" | "08" | "09" | "0B")
            // A socket that no process holds any more has uid 0 and inode 0.
            && inode != "0"
            && its_uid.parse() == Ok(uid)
            && address(local) == Some(client)
            && address(remote) == Some(daemon)
    })
}

/// `0100007F:1D07`: 32-bit words as this machine reads them, then the port.
#[cfg(any(target_os = "linux", test))]
fn address(text: &str) -> Option<SocketAddr> {
    let (words, port) = text.split_once(':')?;
    let mut bytes = Vec::new();
    for word in words.as_bytes().chunks(8) {
        let word = u32::from_str_radix(std::str::from_utf8(word).ok()?, 16).ok()?;
        bytes.extend(word.to_ne_bytes());
    }
    let ip = match <[u8; 4]>::try_from(&bytes[..]) {
        Ok(v4) => v4.into(),
        Err(_) => std::net::Ipv6Addr::from(<[u8; 16]>::try_from(bytes).ok()?).to_canonical(),
    };
    Some(SocketAddr::new(ip, u16::from_str_radix(port, 16).ok()?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::mpsc;

    async fn serve(
        router: axum::Router,
        lookup: impl Fn(SocketAddr, SocketAddr) -> io::Result<bool> + Send + Sync + 'static,
        audit: impl Fn(Value) + Send + Sync + 'static,
    ) -> SocketAddr {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let service = guard(router, lookup, audit);
        tokio::spawn(async move { axum::serve(listener, service).await });
        addr
    }

    fn connect(addr: SocketAddr) -> TcpStream {
        let stream = TcpStream::connect(addr).unwrap();
        let time = Some(Duration::from_secs(20));
        stream.set_read_timeout(time).unwrap();
        stream
    }

    /// One request on a connection that stays open: status, head, body.
    fn request(
        stream: &mut TcpStream,
        method: &str,
        path: &str,
        body: &str,
    ) -> (u16, String, String) {
        let length = body.len();
        let text = format!(
            "{method} {path} HTTP/1.1\r\nHost: localhost\r\nContent-Length: {length}\r\n\r\n{body}"
        );
        stream.write_all(text.as_bytes()).unwrap();
        let mut head = Vec::new();
        let mut byte = [0];
        while !head.ends_with(b"\r\n\r\n") {
            stream.read_exact(&mut byte).unwrap();
            head.push(byte[0]);
        }
        let head = String::from_utf8(head).unwrap().to_ascii_lowercase();
        let mut lines = head.lines();
        let length = lines.find_map(|l| l.strip_prefix("content-length: "));
        let mut body = vec![0; length.map_or(0, |l| l.parse().unwrap())];
        stream.read_exact(&mut body).unwrap();
        let status = head.split(' ').nth(1).unwrap().parse().unwrap();
        (status, head, String::from_utf8(body).unwrap())
    }

    /// A router that counts what reaches it.
    fn counting() -> (axum::Router, Arc<AtomicUsize>) {
        let reached = Arc::new(AtomicUsize::new(0));
        let count = reached.clone();
        let handler = move || async move {
            count.fetch_add(1, Ordering::SeqCst);
            "served"
        };
        (axum::Router::new().fallback(handler), reached)
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_stranger_gets_403_on_every_route_but_health() {
        let addr = serve(crate::build_router(), |_, _| Ok(false), |_| {}).await;
        for (method, path) in [
            ("POST", "/mcp"),
            ("GET", "/mcp"),
            ("DELETE", "/mcp"),
            ("POST", "/mcp/"),
            ("POST", "/send"),
            ("GET", "/status"),
            ("GET", "/no-such-path"),
            ("GET", "/health/"),
            ("GET", "//health"),
        ] {
            let (status, head, body) = request(&mut connect(addr), method, path, "{}");
            assert_eq!(status, 403, "{method} {path}: {body}");
            assert!(body.contains(STRANGER), "{method} {path}: {body}");
            assert!(head.contains("connection: close"), "{method} {path}");
        }
        let (status, _, body) = request(&mut connect(addr), "GET", "/health", "");
        assert_eq!(status, 200, "{body}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_refused_request_goes_nowhere_and_leaves_one_line() {
        for (answer, why) in [(Some(false), STRANGER), (None, UNKNOWN)] {
            let (router, reached) = counting();
            let (tell, told) = mpsc::channel();
            let lookup = move |_, _| answer.ok_or_else(|| io::Error::other("table unreadable"));
            let addr = serve(router, lookup, move |line| tell.send(line).unwrap()).await;
            let mut stream = connect(addr);
            let (status, _, body) = request(&mut stream, "POST", "/send", r#"{"body":"SECRET"}"#);
            assert_eq!(status, 403, "{body}");
            assert!(body.contains(why), "{body}");
            assert_eq!(reached.load(Ordering::SeqCst), 0);

            let lines: Vec<Value> = told.try_iter().collect();
            assert_eq!(lines.len(), 1, "{lines:?}");
            assert_eq!(lines[0]["event"], "local_refused");
            assert_eq!(lines[0]["path"], "/send");
            assert_eq!(lines[0]["peer"], stream.local_addr().unwrap().to_string());
            assert!(!lines[0].to_string().contains("SECRET"), "{}", lines[0]);
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn each_connection_is_asked_about_once_with_both_its_ends() {
        let (router, reached) = counting();
        let (tell, asked) = mpsc::channel();
        let lookup = move |client, daemon| {
            tell.send((client, daemon)).unwrap();
            Ok(true)
        };
        let addr = serve(router, lookup, |line| panic!("{line}")).await;
        let mut first = connect(addr);
        assert_eq!(request(&mut first, "GET", "/health", "").0, 200);
        assert_eq!(asked.try_iter().count(), 0, "/health needs no lookup");
        for _ in 0..3 {
            assert_eq!(request(&mut first, "POST", "/send", "{}").0, 200);
        }
        let mut second = connect(addr);
        assert_eq!(request(&mut second, "POST", "/send", "{}").0, 200);
        let want = [&first, &second].map(|s| (s.local_addr().unwrap(), addr));
        assert_eq!(asked.try_iter().collect::<Vec<_>>(), want);
        assert_eq!(reached.load(Ordering::SeqCst), 5);
    }

    /// One worker thread: a lookup on it would hold up everybody.
    #[tokio::test(flavor = "multi_thread", worker_threads = 1)]
    async fn a_slow_lookup_holds_up_nobody_else() {
        let (go, wait) = mpsc::channel::<()>();
        let (started, looking) = mpsc::channel();
        let wait = Mutex::new(wait);
        let lookup = move |_, _| {
            started.send(()).unwrap();
            wait.lock().unwrap().recv().unwrap();
            Ok(true)
        };
        let addr = serve(counting().0, lookup, |_| {}).await;
        let slow = std::thread::spawn(move || request(&mut connect(addr), "GET", "/status", "").0);
        looking.recv_timeout(Duration::from_secs(20)).unwrap();
        assert_eq!(request(&mut connect(addr), "GET", "/health", "").0, 200);
        go.send(()).unwrap();
        assert_eq!(slow.join().unwrap(), 200);
    }

    fn connection() -> (TcpStream, TcpStream) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        (client, listener.accept().unwrap().0)
    }

    /// The lookup can find a newer connection from the same port. Then the one it
    /// was asked for has been reset.
    #[test]
    fn a_yes_does_not_count_for_a_connection_that_was_reset() {
        for reset in [false, true] {
            let (client, mut ours) = connection();
            // Closing with something unread resets the connection.
            ours.write_all(b"unread").unwrap();
            client.peek(&mut [0]).unwrap();
            let client = Mutex::new(Some(client));
            let lookup = move |_, _| {
                if reset {
                    client.lock().unwrap().take();
                    std::thread::sleep(Duration::from_millis(100));
                }
                Ok(true)
            };
            let verdict = judge(Some(ours), &lookup);
            assert_eq!(verdict.is_err(), reset, "{verdict:?}");
        }
        assert!(judge(None, &|_, _| Ok(true)).is_err(), "no handle");
    }

    #[test]
    fn the_real_lookup_finds_its_own_client_and_nothing_else() {
        let uid = crate::sys::euid();
        let (client, ours) = connection();
        let ends = (client.local_addr().unwrap(), client.peer_addr().unwrap());
        assert!(held_by(uid, ends.0, ends.1).unwrap());
        assert!(held_by_this_user(ends.0, ends.1).unwrap());
        assert!(!held_by(uid + 1, ends.0, ends.1).unwrap(), "a wrong uid");

        // The same ports with one thing different each time.
        let port = |a: SocketAddr| SocketAddr::new(a.ip(), a.port() ^ 1);
        let ip = |a: SocketAddr| SocketAddr::new([127, 0, 0, 2].into(), a.port());
        for (client, daemon) in [
            (port(ends.0), ends.1),
            (ends.0, port(ends.1)),
            (ip(ends.0), ends.1),
            (ends.0, ip(ends.1)),
        ] {
            assert!(!held_by(uid, client, daemon).unwrap(), "{client} {daemon}");
        }

        // Only our own end is left, with the same two addresses.
        drop(client);
        let start = Instant::now();
        assert!(!held_by(uid, ends.0, ends.1).unwrap(), "our own end");
        let took = start.elapsed();
        assert_eq!(ours.peer_addr().unwrap(), ends.0);
        // Not println: that is not shown for a test that passes.
        let _ = writeln!(io::stderr(), "peer lookup, nothing found: {took:?}");
    }

    #[test]
    fn a_client_on_an_ipv6_socket_is_found() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let daemon = listener.local_addr().unwrap();
        let mapped = format!("[::ffff:127.0.0.1]:{}", daemon.port());
        let Ok(_client) = TcpStream::connect(mapped) else {
            let _ = writeln!(io::stderr(), "skipped: no IPv6 sockets here");
            return;
        };
        let (_ours, client) = listener.accept().unwrap();
        assert!(held_by(crate::sys::euid(), client, daemon).unwrap());
    }

    #[test]
    #[cfg(target_endian = "little")]
    fn a_row_of_proc_net_tcp_counts_only_as_a_whole() {
        let client = "127.0.0.1:54321".parse().unwrap();
        let daemon = "127.0.0.1:7431".parse().unwrap();
        let found = |ends: &str, state: &str, uid: &str, inode: &str| {
            let table = format!(
                "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n   \
                 7: {ends} {state} 00000000:00000000 00:00000000 00000000  {uid}        0 {inode} 1 0000000000000000 20 4 30 10 -1\n"
            );
            in_table(&table, 1000, client, daemon)
        };
        let ends = "0100007F:D431 0100007F:1D07";
        assert!(found(ends, "01", "1000", "4711"));
        assert!(found(ends, "08", "1000", "4711"));
        let mapped = "0000000000000000FFFF00000100007F:D431 0000000000000000FFFF00000100007F:1D07";
        assert!(found(mapped, "01", "1000", "4711"));
        for (ends, state, uid, inode, what) in [
            (ends, "01", "1001", "4711", "another user"),
            (ends, "01", "1000", "0", "no process has it"),
            (ends, "02", "1000", "4711", "not connected yet"),
            (ends, "06", "1000", "4711", "closed"),
            ("0100007F:1D07 0100007F:D431", "01", "1000", "4711", "ours"),
            ("0200007F:D431 0100007F:1D07", "01", "1000", "4711", "ip"),
            ("0100007F:D431 0100007F:1D08", "01", "1000", "4711", "port"),
            ("0100007F 0100007F", "01", "1000", "4711", "not a table"),
        ] {
            assert!(!found(ends, state, uid, inode), "{what}");
        }
    }

    #[test]
    fn a_stranger_cannot_fill_the_audit_stream() {
        let start = Instant::now();
        let mut lines = Lines {
            since: start,
            written: 0,
            left_out: 0,
        };
        let written = (0..1000).filter_map(|_| lines.next(start)).count();
        assert_eq!(written, LINES_A_MINUTE as usize);
        let later = start + Duration::from_secs(60);
        assert_eq!(lines.next(later), Some(1000 - LINES_A_MINUTE as u64));
        assert_eq!(lines.next(later), Some(0));
    }
}
