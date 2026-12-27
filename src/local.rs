//! What the local port refuses, on every system: requests that a web page made. A
//! browser is a program of the user, so the check on the user (peer.rs) lets it
//! through, with every page that is open in it. Also the 403 and the audit line of
//! both checks.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use serde_json::{json, Value};

use crate::devices::host_matches;

const WEB_PAGE: &str = "this port serves programs, \
    and a request with an Origin header comes from a web page";
const OTHER_HOST: &str = "this port answers to localhost, 127.0.0.1 and [::1], \
    and the Host header of this request names something else";

/// Audit lines in a minute. The stream keeps its last 10 MB and two backups, and
/// whoever is refused must not be able to push everything else out of them.
const LINES_A_MINUTE: u32 = 20;

/// The audit lines of the requests that were refused.
pub struct Refusals {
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

impl Refusals {
    pub fn new(audit: impl Fn(Value) + Send + Sync + 'static) -> Arc<Refusals> {
        Arc::new(Refusals {
            audit: Box::new(audit),
            lines: Mutex::new(Lines {
                since: Instant::now(),
                written: 0,
                left_out: 0,
            }),
        })
    }

    /// `from` is what is known about the sender: an address, or a header.
    pub fn log(&self, path: &str, why: &str, from: &str) {
        let left_out = self.lines.lock().unwrap().next(Instant::now());
        if let Some(left_out) = left_out {
            (self.audit)(json!({"event": "local_refused", "path": short(path),
                "from": short(from), "reason": why, "left_out_before": left_out}));
        }
    }
}

/// Whoever is refused chose this text.
fn short(text: &str) -> String {
    text.chars().take(64).collect()
}

/// Closes the connection, so that the next request of a client that was refused
/// by mistake is looked at afresh.
pub fn forbidden(why: &str) -> Response {
    let headers = [
        (header::CONTENT_TYPE, "application/json"),
        (header::CONNECTION, "close"),
    ];
    let body = json!({"error": why}).to_string();
    (StatusCode::FORBIDDEN, headers, body).into_response()
}

/// A browser puts an Origin on everything a page sends to another site, but for a
/// plain GET, whose answer the page cannot read. A page can have a name of its own
/// lead to 127.0.0.1 and be the same site; then the Host is that name.
pub async fn refuse_web_pages(
    State(refusals): State<Arc<Refusals>>,
    req: Request,
    next: Next,
) -> Response {
    let path = req.uri().path();
    if path != "/health" {
        if let Some((why, from)) = web_page(req.headers()) {
            refusals.log(path, why, &from);
            return forbidden(why);
        }
    }
    next.run(req).await
}

/// Why this request is refused, and the header that says so. A request without a
/// Host passes: a browser always sends one, an old HTTP/1.0 client may not.
fn web_page(headers: &HeaderMap) -> Option<(&'static str, String)> {
    let text = |name: header::HeaderName| {
        let value = headers.get(name)?;
        Some(String::from_utf8_lossy(value.as_bytes()).into_owned())
    };
    if let Some(origin) = text(header::ORIGIN) {
        return Some((WEB_PAGE, origin));
    }
    let host = text(header::HOST)?;
    let ours = ["localhost", "127.0.0.1", "[::1]"];
    let ours = ours.iter().any(|name| host_matches(headers, name));
    (!ours).then_some((OTHER_HOST, host))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refused(headers: &[(&'static str, &str)]) -> Option<&'static str> {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(*name, value.parse().unwrap());
        }
        web_page(&map).map(|(why, _)| why)
    }

    /// Here too, because tests/local.rs does not run on Windows.
    #[test]
    fn a_web_page_is_known_by_its_origin_or_its_host() {
        for host in [
            "localhost",
            "localhost:7431",
            "LOCALHOST:7431",
            "127.0.0.1",
            "127.0.0.1:7431",
            "[::1]",
            "[::1]:7431",
        ] {
            assert_eq!(refused(&[("host", host)]), None, "{host}");
            for origin in ["https://evil.example", "null", "", "http://localhost:7431"] {
                let both = [("host", host), ("origin", origin)];
                assert_eq!(refused(&both), Some(WEB_PAGE), "{host} {origin}");
            }
        }
        for host in [
            "evil.example",
            "evil.example:7431",
            "localhost.evil.example",
            "127.0.0.1.evil.example:7431",
            "127.0.0.2",
            "0.0.0.0:7431",
            "",
            "not a host",
        ] {
            assert_eq!(refused(&[("host", host)]), Some(OTHER_HOST), "{host:?}");
        }
        let two = [("host", "localhost"), ("host", "evil.example")];
        assert_eq!(refused(&two), Some(OTHER_HOST));
        assert_eq!(refused(&[]), None, "HTTP/1.0 without a Host");
    }

    #[test]
    fn a_refusal_is_one_short_line() {
        let (tell, told) = std::sync::mpsc::channel();
        let refusals = Refusals::new(move |line| tell.send(line).unwrap());
        refusals.log("/send", WEB_PAGE, &"x".repeat(5000));
        let lines: Vec<Value> = told.try_iter().collect();
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0]["event"], "local_refused");
        assert_eq!(lines[0]["reason"], WEB_PAGE);
        assert_eq!(lines[0]["from"], "x".repeat(64));
    }

    #[test]
    fn whoever_is_refused_cannot_fill_the_audit_stream() {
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
