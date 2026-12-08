//! Which web origins may talk to this relay from a browser.
//!
//! Browsers attach an `Origin` header to cross-origin requests and to every WebSocket upgrade;
//! native clients send none. The rule here: no `Origin` is fine (not a browser), and an `Origin`
//! must be (a) one the operator allows (default: the public web client), (b) this relay's OWN
//! origin (the `/app/` it serves itself: the origin's host equals the request's `Host`), or
//! (c) a loopback or `localhost` development origin. Anything else gets no CORS grant and cannot
//! open a WebSocket. Nothing here is a credential check, every request is still signed.

use std::sync::{OnceLock, RwLock};

/// The hosted web client's origin, allowed unless the operator replaces the list.
pub const DEFAULT_WEB_ORIGIN: &str = "https://haven.wemiller.com";

fn list() -> &'static RwLock<Vec<String>> {
    static L: OnceLock<RwLock<Vec<String>>> = OnceLock::new();
    L.get_or_init(|| RwLock::new(vec![DEFAULT_WEB_ORIGIN.to_string()]))
}

/// Normalize one origin: trim, drop a trailing `/`, lowercase.
fn norm(o: &str) -> String {
    o.trim().trim_end_matches('/').to_ascii_lowercase()
}

/// Replace the allowed web origins (an empty list keeps only same-origin and loopback).
pub fn set_web_origins<S: AsRef<str>>(origins: &[S]) {
    let v: Vec<String> = origins.iter().map(|o| norm(o.as_ref())).filter(|o| !o.is_empty()).collect();
    *list().write().unwrap_or_else(|e| e.into_inner()) = v;
}

/// Host part (no port) of `scheme://host[:port]`, lowercase; IPv6 literals keep their brackets.
fn origin_host(origin: &str) -> Option<String> {
    let rest = origin.split_once("://")?.1;
    let auth = rest.split('/').next()?;
    let auth = auth.rsplit('@').next()?;
    let host = if let Some(end) = auth.find(']') { &auth[..=end] } else { auth.split(':').next()? };
    (!host.is_empty()).then(|| host.to_ascii_lowercase())
}

fn host_only(h: &str) -> String {
    let h = h.trim();
    if let Some(end) = h.find(']') {
        return h[..=end].to_ascii_lowercase();
    }
    h.split(':').next().unwrap_or("").to_ascii_lowercase()
}

fn is_loopback_host(h: &str) -> bool {
    h == "localhost" || h.ends_with(".localhost") || h == "127.0.0.1" || h == "[::1]"
}

/// May a browser page from `origin` use this relay? `host` is the request's `Host` header.
pub fn origin_allowed(origin: &str, host: Option<&str>) -> bool {
    let o = norm(origin);
    if o.is_empty() || o == "null" {
        return false;
    }
    if list().read().unwrap_or_else(|e| e.into_inner()).iter().any(|a| *a == o) {
        return true;
    }
    let Some(oh) = origin_host(&o) else { return false };
    if is_loopback_host(&oh) {
        return true;
    }
    // Same origin: the page was served by this very relay (its own `/app/`).
    // Scheme and port are the front door's business (TLS terminates elsewhere), so compare the
    // host and, when both carry one, the port.
    if let Some(h) = host {
        let oauth = o.split_once("://").map(|x| x.1).unwrap_or("");
        let oauth = oauth.split('/').next().unwrap_or("");
        let h = h.trim().to_ascii_lowercase();
        if oauth == h || (host_only(&h) == oh && !h.contains(':') && !oauth.contains(':')) {
            return true;
        }
    }
    false
}

/// May a relay put this URL in the interface and announce data it hands to members? `https` always;
/// plain `http` only when the host is local-only (loopback, private or link-local address, `.local`,
/// or a bare single-label name): a public address must never be advertised over plain http.
pub fn advertisable_url(url: &str) -> bool {
    let u = url.trim();
    let lower = u.to_ascii_lowercase();
    if lower.starts_with("https://") {
        return true;
    }
    if !lower.starts_with("http://") {
        return false;
    }
    let Some(host) = origin_host(&lower) else { return false };
    if is_loopback_host(&host) || host.ends_with(".local") || host.ends_with(".lan") || !host.contains('.') && !host.contains(':') {
        return true;
    }
    let h = host.trim_start_matches('[').trim_end_matches(']');
    match h.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(v4)) => v4.is_private() || v4.is_loopback() || v4.is_link_local(),
        Ok(std::net::IpAddr::V6(v6)) => {
            v6.is_loopback() || (v6.segments()[0] & 0xfe00) == 0xfc00 || (v6.segments()[0] & 0xffc0) == 0xfe80
        }
        Err(_) => false,
    }
}

/// First value of header `name` in a raw request head.
pub fn head_header(head: &[u8], name: &str) -> Option<String> {
    let text = std::str::from_utf8(head).ok()?;
    for line in text.split("\r\n").skip(1) {
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case(name) {
                return Some(v.trim().to_string());
            }
        }
    }
    None
}

/// Is this raw request head an acceptable WebSocket upgrade by Origin? A head with no `Origin`
/// (a native client) passes; one with a disallowed `Origin` does not.
pub fn head_origin_ok(head: &[u8]) -> bool {
    match head_header(head, "origin") {
        None => true,
        Some(o) => origin_allowed(&o, head_header(head, "host").as_deref()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rules() {
        assert!(origin_allowed("https://haven.wemiller.com", Some("relay.example")));
        assert!(!origin_allowed("https://evil.example", Some("relay.example")));
        assert!(!origin_allowed("null", None));
        assert!(origin_allowed("https://relay.example", Some("relay.example")));
        assert!(origin_allowed("https://relay.example:8443", Some("relay.example:8443")));
        assert!(!origin_allowed("https://relay.example:9", Some("relay.example:8443")));
        assert!(origin_allowed("http://localhost:5173", Some("relay.example")));
        assert!(origin_allowed("http://127.0.0.1:3000", None));
        assert!(origin_allowed("http://[::1]:3000", None));
        assert!(origin_allowed("tauri://localhost", None));
        assert!(!origin_allowed("https://localhost.evil.example", None));
        assert!(!origin_allowed("https://haven.wemiller.com.evil.example", None));
    }

    #[test]
    fn plain_http_is_advertised_only_for_local_hosts() {
        assert!(advertisable_url("https://relay.example.com"));
        assert!(advertisable_url("https://203.0.113.9:8674"));
        assert!(advertisable_url("http://192.168.1.50:8674"));
        assert!(advertisable_url("http://10.0.0.5:8674"));
        assert!(advertisable_url("http://127.0.0.1:8674"));
        assert!(advertisable_url("http://nas.local:8674"));
        assert!(advertisable_url("http://nas:8674"));
        assert!(!advertisable_url("http://relay.example.com"));
        assert!(!advertisable_url("http://203.0.113.9:8674"));
        assert!(!advertisable_url("http://8.8.8.8"));
        assert!(!advertisable_url("ftp://x"));
    }

    #[test]
    fn upgrade_heads() {
        let ok = b"GET /relay HTTP/1.1\r\nHost: r.example\r\nUpgrade: websocket\r\n\r\n";
        assert!(head_origin_ok(ok), "no Origin: native client");
        let bad = b"GET /relay HTTP/1.1\r\nHost: r.example\r\nOrigin: https://evil.example\r\n\r\n";
        assert!(!head_origin_ok(bad));
        let own = b"GET /relay HTTP/1.1\r\nHost: r.example\r\nOrigin: https://r.example\r\n\r\n";
        assert!(head_origin_ok(own));
    }
}
