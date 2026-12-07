//! Guard for the relay's no-logs promise.
//!
//! A relay prints a little to its console (that it started, where its data lives, what is
//! broken), and that console usually ends up in a service journal or container log. So nothing
//! it prints may carry who uses it or a credential: no circle ids, member lists, peer ids, tokens,
//! passwords or seeds. This test reads the relay's own sources and fails when a print macro
//! interpolates a value with one of those names, and when anything asks cloudflared or a service
//! manager to keep a log file.

use std::path::{Path, PathBuf};

/// Identifiers whose VALUES must never reach a print macro.
const SENSITIVE: &[&str] = &[
    "circle", "circles", "circle_id", "members", "member", "member_hex", "peer", "peer_hex",
    "from", "token", "http_token", "tunnel_token", "turn_pass", "turn_token", "password",
    "pass", "secret", "seed", "interface", "auth_key", "learned_grants",
];

const PRINT_MACROS: &[&str] = &["println!(", "eprintln!(", "print!(", "eprint!("];

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        if p.is_dir() {
            rust_files(&p, out);
        } else if p.extension().is_some_and(|x| x == "rs") {
            out.push(p);
        }
    }
}

/// Source text with `#[cfg(test)]` modules cut off (tests may print what they like).
fn non_test_part(src: &str) -> &str {
    match src.find("#[cfg(test)]\nmod ") {
        Some(i) => &src[..i],
        None => src,
    }
}

/// The identifiers a print macro starting at `start` (just past its `(`) interpolates: names in
/// `{…}` placeholders plus every identifier in the argument code outside string literals.
fn interpolated_idents(src: &str, start: usize) -> Vec<String> {
    let b = src.as_bytes();
    let mut i = start;
    let mut depth = 1i32;
    let mut code = String::new();
    while i < b.len() && depth > 0 {
        let c = b[i] as char;
        if c == '"' {
            // String literal: keep only placeholder contents.
            i += 1;
            while i < b.len() && b[i] != b'"' {
                if b[i] == b'\\' {
                    i += 2;
                    continue;
                }
                if b[i] == b'{' {
                    if b.get(i + 1) == Some(&b'{') {
                        i += 2;
                        continue;
                    }
                    let end = src[i..].find('}').map(|e| i + e).unwrap_or(i);
                    let inner = &src[i + 1..end];
                    let name = inner.split(':').next().unwrap_or("");
                    code.push(' ');
                    code.push_str(name);
                    code.push(' ');
                    i = end + 1;
                    continue;
                }
                i += 1;
            }
            i += 1;
            continue;
        }
        if c == '/' && b.get(i + 1) == Some(&b'/') {
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        match c {
            '(' => depth += 1,
            ')' => depth -= 1,
            _ => {}
        }
        code.push(c);
        i += 1;
    }
    code.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

#[test]
fn relay_prints_carry_no_identities_or_credentials() {
    let root = repo_root();
    let mut files = Vec::new();
    rust_files(&root.join("core/haven-relay/src"), &mut files);
    rust_files(&root.join("core/haven-net/src"), &mut files);
    assert!(files.len() > 10, "found the relay sources");

    let mut bad = Vec::new();
    for f in &files {
        let full = std::fs::read_to_string(f).unwrap();
        let src = non_test_part(&full);
        for m in PRINT_MACROS {
            let mut from = 0;
            while let Some(pos) = src[from..].find(m) {
                let at = from + pos;
                from = at + m.len();
                // `eprintln!(` also contains `println!(`; judge each call once.
                if at > 0 && src.as_bytes()[at - 1].is_ascii_alphanumeric() {
                    continue;
                }
                for id in interpolated_idents(src, at + m.len()) {
                    if SENSITIVE.contains(&id.as_str()) {
                        let line = src[..at].lines().count();
                        bad.push(format!("{}:{line}: prints `{id}`", f.display()));
                    }
                }
            }
        }
    }
    assert!(bad.is_empty(), "relay output would record identities or credentials:\n{}", bad.join("\n"));
}

#[test]
fn nothing_asks_for_a_log_file() {
    let root = repo_root();
    let mut files = Vec::new();
    rust_files(&root.join("core/haven-relay/src"), &mut files);
    rust_files(&root.join("core/haven-net/src"), &mut files);
    for extra in [
        "relay/docker/entrypoint.sh",
        "relay/docker/docker-compose.yml",
        "relay/docker-compose.yml",
        "relay/setup-macos.sh",
        "relay/install.sh",
        "relay/haven-relay.service",
        "relay/debian/haven-relay.service",
    ] {
        files.push(root.join(extra));
    }
    let mut bad = Vec::new();
    for f in &files {
        let Ok(full) = std::fs::read_to_string(f) else { continue };
        let src = if f.extension().is_some_and(|x| x == "rs") { non_test_part(&full) } else { &full };
        for needle in ["--logfile", "haven-relay.log", "Library/Logs", "rclone.log", "/data/logs"] {
            if src.contains(needle) {
                bad.push(format!("{}: `{needle}`", f.display()));
            }
        }
    }
    for unit in ["relay/haven-relay.service", "relay/debian/haven-relay.service"] {
        let s = std::fs::read_to_string(root.join(unit)).unwrap();
        if !(s.contains("StandardOutput=null") && s.contains("StandardError=null")) {
            bad.push(format!("{unit}: output is not discarded"));
        }
    }
    let compose = std::fs::read_to_string(root.join("relay/docker/docker-compose.yml")).unwrap();
    if !compose.contains("driver: none") {
        bad.push("relay/docker/docker-compose.yml: container log driver is not `none`".into());
    }
    assert!(bad.is_empty(), "something would keep a log:\n{}", bad.join("\n"));
}
