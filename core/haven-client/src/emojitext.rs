//! Custom emoji in text: the `:name:` → `:name#ref8:` rewrite every send path shares, the token
//! counters the QA dump reports, and the motion (GIF playback) state the webview reports back.
//!
//! The rewrite lives in the engine — not in the webview — so a post typed in the UI, a post sent by
//! the QA driver and a comment all take the SAME path (docs/GIFS-AND-CUSTOM-EMOJI.md, "Client
//! contract"). Pure functions here; `engine.rs` supplies the circle's emoji set.

use std::sync::Mutex;

use haven_p2p::emoji::valid_name;

/// What the webview reports about animated images (Settings → Motion, `AnimationPolicy`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MotionReport {
    pub playing: u32,
    pub resting: u32,
    /// High-water mark of simultaneously playing LARGE images since the last mode change.
    pub max_playing_large: u32,
}

/// Per-engine (data root) QA state. One engine per process in the app; tests run many in parallel,
/// so a process-wide static would let one test read another's motion report.
#[derive(Default)]
struct QaState {
    motion: MotionReport,
    last_gif: Option<(bool, u64, bool)>,
}
static QA: Mutex<Vec<(String, QaState)>> = Mutex::new(Vec::new());

fn with_qa<R>(root: &str, f: impl FnOnce(&mut QaState) -> R) -> R {
    let mut g = QA.lock().unwrap_or_else(|e| e.into_inner());
    if !g.iter().any(|(r, _)| r == root) {
        g.push((root.to_string(), QaState::default()));
    }
    f(&mut g.iter_mut().find(|(r, _)| r == root).expect("slot exists").1)
}

pub fn motion_report(root: &str) -> MotionReport {
    with_qa(root, |q| q.motion)
}

pub fn set_motion_report(root: &str, r: MotionReport) {
    with_qa(root, |q| {
        // The high-water mark only grows until the mode changes (`reset_motion_peak`).
        q.motion = MotionReport { max_playing_large: r.max_playing_large.max(q.motion.max_playing_large), ..r };
    });
}

pub fn reset_motion_peak(root: &str) {
    with_qa(root, |q| q.motion = MotionReport::default());
}

pub fn set_last_gif(root: &str, v: Option<(bool, u64, bool)>) {
    with_qa(root, |q| q.last_gif = v);
}

pub fn last_gif(root: &str) -> Option<(bool, u64, bool)> {
    with_qa(root, |q| q.last_gif)
}

/// What relays have shown us (see `relayemoji::PackCache`), per data root (one engine per process
/// in the app; tests run many, hence the key), with when the last refresh finished and whether the
/// cache was loaded from disk yet.
#[derive(Default)]
pub struct RelayCacheSlot {
    pub cache: crate::relayemoji::PackCache,
    pub refreshed_at_ms: u64,
    pub loaded: bool,
}
static RELAY_PACKS: Mutex<Vec<(String, RelayCacheSlot)>> = Mutex::new(Vec::new());

/// Run `f` on this root's relay-pack cache (held only for the closure — never across an await).
pub fn with_relay_cache<R>(root: &str, f: impl FnOnce(&mut RelayCacheSlot) -> R) -> R {
    let mut g = RELAY_PACKS.lock().unwrap_or_else(|e| e.into_inner());
    if !g.iter().any(|(r, _)| r == root) {
        g.push((root.to_string(), RelayCacheSlot::default()));
    }
    let slot = &mut g.iter_mut().find(|(r, _)| r == root).expect("slot exists").1;
    f(slot)
}

/// `"auto"` | `"tap"` | `"never"`; anything else is `"auto"`.
pub fn normalize_motion(mode: &str) -> &'static str {
    match mode {
        "tap" => "tap",
        "never" => "never",
        _ => "auto",
    }
}

/// Rewrite every `:name:` that names an emoji in `set` (`(name, token)` pairs) to its
/// `:name#ref8:` token. Text that is not an exact `:name:` of the set is left alone (so
/// "10:30:45" and an unknown `:foo:` pass through untouched), and an existing token is never
/// rewritten twice.
pub fn rewrite_tokens(body: &str, set: &[(String, String)]) -> String {
    if set.is_empty() || !body.contains(':') {
        return body.to_string();
    }
    let chars: Vec<char> = body.chars().collect();
    let mut out = String::with_capacity(body.len() + 16);
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == ':' {
            // Find the closing ':' within a name's maximum length.
            let mut j = i + 1;
            while j < chars.len() && j - i <= 33 && chars[j] != ':' && chars[j] != ' ' && chars[j] != '#' {
                j += 1;
            }
            if j < chars.len() && chars[j] == ':' && j > i + 1 {
                let name: String = chars[i + 1..j].iter().collect();
                if valid_name(&name) {
                    if let Some((_, token)) = set.iter().find(|(n, _)| *n == name) {
                        out.push_str(token);
                        i = j + 1;
                        continue;
                    }
                }
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// Every well-formed `:name#ref8:` token in `text`, in order, as the whole token string.
pub fn find_tokens(text: &str) -> Vec<String> {
    let b = text.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b':' {
            // name
            let mut j = i + 1;
            while j < b.len() && (b[j].is_ascii_lowercase() || b[j].is_ascii_digit() || b[j] == b'_' || b[j] == b'-') {
                j += 1;
            }
            let name_len = j - (i + 1);
            if (1..=32).contains(&name_len) && b.get(j) == Some(&b'#') {
                let k = j + 1;
                if k + 9 <= b.len() && b[k..k + 8].iter().all(|c| c.is_ascii_hexdigit()) && b[k + 8] == b':' {
                    out.push(text[i..k + 9].to_string());
                    i = k + 9;
                    continue;
                }
            }
        }
        i += 1;
    }
    out
}

/// `(resolved, unresolved)` token counts in `texts`: resolved = the token is in `known`.
pub fn count_tokens<'a>(texts: impl IntoIterator<Item = &'a str>, known: &[String]) -> (u32, u32) {
    let (mut resolved, mut unresolved) = (0, 0);
    for t in texts {
        for tok in find_tokens(t) {
            if known.iter().any(|k| *k == tok) {
                resolved += 1;
            } else {
                unresolved += 1;
            }
        }
    }
    (resolved, unresolved)
}

/// `(emoji, custom, gif)` counts over reaction strings, as the dump's `reaction_chips`.
pub fn count_chips<'a>(reactions: impl IntoIterator<Item = &'a str>) -> (u32, u32, u32) {
    let (mut e, mut c, mut g) = (0, 0, 0);
    for r in reactions {
        match haven_p2p::emoji::parse_reaction(r) {
            Some(haven_p2p::emoji::Reaction::Custom { .. }) => c += 1,
            Some(haven_p2p::emoji::Reaction::Gif { .. }) => g += 1,
            Some(haven_p2p::emoji::Reaction::Unicode(_)) => e += 1,
            None => {}
        }
    }
    (e, c, g)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set() -> Vec<(String, String)> {
        vec![
            ("party-parrot".into(), ":party-parrot#abcdef01:".into()),
            ("shipit".into(), ":shipit#00ff00ff:".into()),
        ]
    }

    #[test]
    fn rewrites_known_names_only() {
        let s = set();
        assert_eq!(rewrite_tokens("go :shipit: now", &s), "go :shipit#00ff00ff: now");
        assert_eq!(rewrite_tokens(":party-parrot::shipit:", &s), ":party-parrot#abcdef01::shipit#00ff00ff:");
        assert_eq!(rewrite_tokens("at 10:30:45 :nope: ok", &s), "at 10:30:45 :nope: ok");
        assert_eq!(rewrite_tokens("::", &s), "::");
        assert_eq!(rewrite_tokens("no colons", &s), "no colons");
        assert_eq!(rewrite_tokens(":shipit:", &[]), ":shipit:");
    }

    #[test]
    fn never_rewrites_an_existing_token_or_a_non_name() {
        let s = set();
        let already = "x :shipit#00ff00ff: y";
        assert_eq!(rewrite_tokens(already, &s), already);
        assert_eq!(rewrite_tokens(":Shipit:", &s), ":Shipit:"); // names are lowercase
        assert_eq!(rewrite_tokens(":ship it:", &s), ":ship it:");
        assert_eq!(rewrite_tokens("héllo :shipit: wörld ✓", &s), "héllo :shipit#00ff00ff: wörld ✓");
    }

    #[test]
    fn finds_and_counts_tokens() {
        let known = vec![":shipit#00ff00ff:".to_string()];
        let text = ["a :shipit#00ff00ff: b :ghost#12345678: c", ":x#zz:", "plain"];
        assert_eq!(find_tokens(text[0]), [":shipit#00ff00ff:", ":ghost#12345678:"]);
        assert!(find_tokens(text[1]).is_empty());
        assert_eq!(count_tokens(text, &known), (1, 1));
    }

    #[test]
    fn counts_reaction_chips() {
        let rs = ["❤️", "🔥", ":a#abcdef01:", "gif:abc123", "gif:", ":BAD:"];
        assert_eq!(count_chips(rs), (2, 1, 1));
    }

    #[test]
    fn motion_peak_grows_until_reset() {
        let root = "motion-peak-test";
        reset_motion_peak(root);
        set_motion_report(root, MotionReport { playing: 1, resting: 2, max_playing_large: 1 });
        set_motion_report(root, MotionReport { playing: 0, resting: 3, max_playing_large: 0 });
        assert_eq!(motion_report(root), MotionReport { playing: 0, resting: 3, max_playing_large: 1 });
        reset_motion_peak(root);
        assert_eq!(motion_report(root), MotionReport::default());
        // Another engine's state is its own.
        set_motion_report("other-root", MotionReport { playing: 9, resting: 9, max_playing_large: 9 });
        assert_eq!(motion_report(root), MotionReport::default());
        assert_eq!(normalize_motion("tap"), "tap");
        assert_eq!(normalize_motion("zzz"), "auto");
    }
}
