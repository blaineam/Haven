//! Replay guard for signed push notifications.
//!
//! A sealed push is authenticated (the sender signs it, bound to the recipient) but carries no
//! counter, so a captured copy shown again would ring the phone or raise the same banner a second
//! time. The guard closes that without changing the wire format: every sealed blob is unique (it
//! embeds a fresh KEM ephemeral), so a blob seen once is a replay the second time. The notification
//! extension is a short-lived process, so the guard serializes to bytes the platform keeps in its
//! shared container and loads again on the next push.
//!
//! * **Dedupe** — a 16-byte digest of the whole blob, remembered per sender, newest kept. A sender's
//!   ring is bounded ([`PER_SENDER`]) and so is the number of senders ([`MAX_SENDERS`], least
//!   recently active dropped), so a contact who floods valid pushes can only push out THEIR OWN
//!   history, never another sender's. Entries also expire ([`WINDOW_MS`]).
//! * **Freshness** — when the signed JSON carries `"ts"` (unix ms), a call doorbell (`"h"`) older
//!   than [`DOORBELL_MAX_AGE_MS`] or any payload more than [`FUTURE_SKEW_MS`] ahead of the clock, or
//!   older than [`WINDOW_MS`], is [`Verdict::Stale`]. A payload without `"ts"` is a build from before
//!   senders added it. It cannot be aged, so it is accepted (still deduped) only until
//!   [`UNTIMED_REFUSED_FROM_MS`], remembered for the longer [`UNTIMED_WINDOW_MS`] meanwhile so a
//!   captured copy is not fresh again after a week, and is [`Verdict::Stale`] from that date on.
//!
//! No clock is read here; callers pass `now_ms`.

use std::collections::{HashMap, VecDeque};

/// How long a blob is remembered, and the oldest a banner may be.
pub const WINDOW_MS: u64 = 7 * 24 * 3600 * 1000;
/// How long the digest of a payload WITHOUT a timestamp is remembered (it cannot be aged, so the
/// guard keeps it much longer than the week a timed one needs).
pub const UNTIMED_WINDOW_MS: u64 = 90 * 24 * 3600 * 1000;
/// From this moment (2027-03-01 00:00 UTC) a payload without `"ts"` is refused as stale: every
/// sender since the timestamp was added includes it, and a captured untimed blob could otherwise be
/// replayed once its digest is forgotten. Until then old senders keep working (compatibility).
pub const UNTIMED_REFUSED_FROM_MS: u64 = 1_803_859_200_000;
/// Marks a remembered entry whose payload had no timestamp (the top bit of its stored time).
const UNTIMED: u64 = 1 << 63;
/// A call doorbell is only worth showing for a few minutes.
pub const DOORBELL_MAX_AGE_MS: u64 = 10 * 60 * 1000;
/// How far ahead of this device's clock a timestamp may be.
pub const FUTURE_SKEW_MS: u64 = 5 * 60 * 1000;
/// Digests kept per sender.
pub const PER_SENDER: usize = 256;
/// Senders tracked at once.
pub const MAX_SENDERS: usize = 512;

const MAGIC: &[u8; 5] = b"HNRG1";

/// The outcome of checking one notification.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    /// Not seen before and fresh: show it (it is now recorded).
    Fresh,
    /// This exact notification was already shown.
    Replay,
    /// Its own timestamp says it is too old (or from the future) to show.
    Stale,
}

impl Verdict {
    /// Stable wire value for the FFI: 0 fresh, 1 replay, 2 stale.
    pub fn code(self) -> u8 {
        match self {
            Verdict::Fresh => 0,
            Verdict::Replay => 1,
            Verdict::Stale => 2,
        }
    }
}

#[derive(Default)]
pub struct ReplayGuard {
    /// sender hex (lowercase) -> (digest, seen-at ms), oldest first.
    seen: HashMap<String, VecDeque<([u8; 16], u64)>>,
    /// sender hex -> last activity, for dropping the least recently active sender.
    active: HashMap<String, u64>,
}

fn digest(blob: &[u8]) -> [u8; 16] {
    let h = blake3::hash(blob);
    let mut d = [0u8; 16];
    d.copy_from_slice(&h.as_bytes()[..16]);
    d
}

/// The `"ts"` (unix ms) and whether the payload is a call doorbell, read from the signed JSON.
fn read_payload(data: &[u8]) -> (Option<u64>, bool) {
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(data) else { return (None, false) };
    (v.get("ts").and_then(|t| t.as_u64()), v.get("h").is_some())
}

impl ReplayGuard {
    pub fn new() -> Self {
        Self::default()
    }

    /// Check one authenticated notification (`sender_hex` as proven by its signature, `blob` the
    /// sealed bytes as received, `data` the opened plaintext) and, when it is fresh, remember it.
    pub fn check(&mut self, sender_hex: &str, blob: &[u8], data: &[u8], now_ms: u64) -> Verdict {
        let (ts, doorbell) = read_payload(data);
        if ts.is_none() && now_ms >= UNTIMED_REFUSED_FROM_MS {
            return Verdict::Stale;
        }
        if let Some(ts) = ts {
            let max_age = if doorbell { DOORBELL_MAX_AGE_MS } else { WINDOW_MS };
            if ts > now_ms.saturating_add(FUTURE_SKEW_MS) || now_ms.saturating_sub(ts) > max_age {
                return Verdict::Stale;
            }
        }
        let sender = sender_hex.to_ascii_lowercase();
        let d = digest(blob);
        self.expire(now_ms);
        let ring = self.seen.entry(sender.clone()).or_default();
        if ring.iter().any(|(x, _)| *x == d) {
            self.active.insert(sender, now_ms);
            return Verdict::Replay;
        }
        ring.push_back((d, if ts.is_none() { now_ms | UNTIMED } else { now_ms }));
        while ring.len() > PER_SENDER {
            ring.pop_front();
        }
        self.active.insert(sender, now_ms);
        while self.seen.len() > MAX_SENDERS {
            let Some(oldest) = self.active.iter().min_by_key(|(_, t)| **t).map(|(s, _)| s.clone()) else { break };
            self.seen.remove(&oldest);
            self.active.remove(&oldest);
        }
        Verdict::Fresh
    }

    fn expire(&mut self, now_ms: u64) {
        for ring in self.seen.values_mut() {
            // Entries are oldest first, but a long-lived untimed one can sit in front of newer timed ones
            // and the reverse: drop each expired entry wherever it is.
            ring.retain(|(_, t)| {
                let window = if t & UNTIMED != 0 { UNTIMED_WINDOW_MS } else { WINDOW_MS };
                now_ms.saturating_sub(t & !UNTIMED) <= window
            });
        }
        self.seen.retain(|_, r| !r.is_empty());
        let live: std::collections::HashSet<String> = self.seen.keys().cloned().collect();
        self.active.retain(|s, _| live.contains(s));
    }

    /// Bytes to keep between launches: `HNRG1 | u16 senders | per sender: [32 hex id bytes: sender
    /// as 64 ascii][u16 n][n * (16 digest | u64 ms)]`.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = MAGIC.to_vec();
        out.extend_from_slice(&(self.seen.len() as u16).to_le_bytes());
        for (s, ring) in &self.seen {
            let mut id = [0u8; 64];
            let b = s.as_bytes();
            let n = b.len().min(64);
            id[..n].copy_from_slice(&b[..n]);
            out.extend_from_slice(&id);
            out.extend_from_slice(&(ring.len() as u16).to_le_bytes());
            for (d, t) in ring {
                out.extend_from_slice(d);
                out.extend_from_slice(&t.to_le_bytes());
            }
        }
        out
    }

    /// Load kept bytes. Anything malformed yields an EMPTY guard (never a panic, never a partial
    /// load that could be shaped by an attacker): the cost of a bad file is one remembered replay
    /// window, which is the same as having no guard.
    pub fn from_bytes(bytes: &[u8]) -> Self {
        Self::try_from_bytes(bytes).unwrap_or_default()
    }

    fn try_from_bytes(bytes: &[u8]) -> Option<Self> {
        let rest = bytes.strip_prefix(MAGIC.as_slice())?;
        let n = u16::from_le_bytes(rest.get(0..2)?.try_into().ok()?) as usize;
        if n > MAX_SENDERS {
            return None;
        }
        let mut rest = &rest[2..];
        let mut g = Self::new();
        for _ in 0..n {
            let id = rest.get(0..64)?;
            let sender = std::str::from_utf8(id).ok()?.trim_end_matches('\0').to_ascii_lowercase();
            let m = u16::from_le_bytes(rest.get(64..66)?.try_into().ok()?) as usize;
            if m > PER_SENDER {
                return None;
            }
            rest = &rest[66..];
            let mut ring = VecDeque::with_capacity(m);
            let mut last = 0;
            for _ in 0..m {
                let d: [u8; 16] = rest.get(0..16)?.try_into().ok()?;
                let t = u64::from_le_bytes(rest.get(16..24)?.try_into().ok()?);
                rest = &rest[24..];
                last = last.max(t & !UNTIMED);
                ring.push_back((d, t));
            }
            g.active.insert(sender.clone(), last);
            g.seen.insert(sender, ring);
        }
        rest.is_empty().then_some(g)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "aa";
    const T0: u64 = 1_800_000_000_000;

    #[test]
    fn a_blob_is_fresh_once_then_a_replay() {
        let mut g = ReplayGuard::new();
        assert_eq!(g.check(A, b"blob-1", b"{\"t\":\"x\"}", T0), Verdict::Fresh);
        assert_eq!(g.check(A, b"blob-1", b"{\"t\":\"x\"}", T0 + 1), Verdict::Replay);
        assert_eq!(g.check(A, b"blob-2", b"{\"t\":\"x\"}", T0 + 2), Verdict::Fresh);
        // The same bytes from a different sender are that sender's own first sight.
        assert_eq!(g.check("bb", b"blob-1", b"{}", T0 + 3), Verdict::Fresh);
        assert_eq!(g.check("AA", b"blob-1", b"{}", T0 + 4), Verdict::Replay, "sender ids are case-insensitive");
    }

    #[test]
    fn the_timestamp_bounds_what_may_still_be_shown() {
        let mut g = ReplayGuard::new();
        let door = |ts: u64| format!("{{\"h\":\"Alice\",\"ts\":{ts}}}").into_bytes();
        let banner = |ts: u64| format!("{{\"t\":\"Alice\",\"ts\":{ts}}}").into_bytes();
        assert_eq!(g.check(A, b"d1", &door(T0 - 60_000), T0), Verdict::Fresh);
        assert_eq!(g.check(A, b"d2", &door(T0 - DOORBELL_MAX_AGE_MS - 1), T0), Verdict::Stale, "a stale ring");
        assert_eq!(g.check(A, b"b1", &banner(T0 - DOORBELL_MAX_AGE_MS - 1), T0), Verdict::Fresh, "a banner may be older");
        assert_eq!(g.check(A, b"b2", &banner(T0 - WINDOW_MS - 1), T0), Verdict::Stale);
        assert_eq!(g.check(A, b"b3", &banner(T0 + FUTURE_SKEW_MS + 1), T0), Verdict::Stale, "from the future");
        assert_eq!(g.check(A, b"b4", &banner(T0 + FUTURE_SKEW_MS), T0), Verdict::Fresh);
        // A stale one is not remembered as shown, and a payload with no ts is accepted (older builds)
        // until the compatibility date.
        assert_eq!(g.check(A, b"d2", b"{\"h\":\"x\"}", T0), Verdict::Fresh);
    }

    #[test]
    fn memory_is_bounded_and_one_sender_cannot_evict_another() {
        let mut g = ReplayGuard::new();
        assert_eq!(g.check("victim", b"captured", b"{}", T0), Verdict::Fresh);
        for i in 0..(PER_SENDER * 3) {
            g.check("noisy", format!("n{i}").as_bytes(), b"{}", T0 + i as u64);
        }
        assert_eq!(g.check("victim", b"captured", b"{}", T0 + 10_000), Verdict::Replay, "the other sender's entry survived");
        assert!(g.seen["noisy"].len() <= PER_SENDER);
        // Many senders: capped, and the least recently active one is dropped first.
        let mut g = ReplayGuard::new();
        for i in 0..(MAX_SENDERS + 50) {
            g.check(&format!("s{i}"), b"x", b"{}", T0 + i as u64);
        }
        assert!(g.seen.len() <= MAX_SENDERS);
        assert!(!g.seen.contains_key("s0") && g.seen.contains_key(&format!("s{}", MAX_SENDERS + 49)));
    }

    #[test]
    fn entries_expire_after_the_window() {
        let mut g = ReplayGuard::new();
        let at = |ts: u64| format!("{{\"ts\":{ts}}}").into_bytes();
        assert_eq!(g.check(A, b"old", &at(T0), T0), Verdict::Fresh);
        assert_eq!(g.check(A, b"old", &at(T0 + WINDOW_MS), T0 + WINDOW_MS + 1), Verdict::Fresh, "forgotten after the window");
    }

    #[test]
    fn state_round_trips_and_bad_state_is_empty_not_a_crash() {
        let mut g = ReplayGuard::new();
        g.check(A, b"one", b"{}", T0);
        g.check("bb", b"two", b"{}", T0 + 1);
        let bytes = g.to_bytes();
        let mut h = ReplayGuard::from_bytes(&bytes);
        assert_eq!(h.check(A, b"one", b"{}", T0 + 5), Verdict::Replay);
        assert_eq!(h.check("bb", b"two", b"{}", T0 + 5), Verdict::Replay);
        assert_eq!(h.check("bb", b"three", b"{}", T0 + 5), Verdict::Fresh);
        for bad in [&b""[..], b"HNRG1", b"HNRG1\xff\xff", b"nope-nope", &bytes[..bytes.len() - 1], &[bytes.clone(), vec![0]].concat()] {
            assert!(ReplayGuard::from_bytes(bad).seen.is_empty());
        }
    }

    /// A payload with no `"ts"` (an older sender) cannot be aged, so the usual one-week memory would let
    /// a captured copy ring again. It is remembered ninety days, and refused outright from the
    /// compatibility date (2027-03-01).
    #[test]
    fn a_payload_without_a_timestamp_is_remembered_longer_and_refused_after_the_compat_date() {
        let mut g = ReplayGuard::new();
        let untimed = b"{\"t\":\"old build\"}";
        assert_eq!(g.check(A, b"u1", untimed, T0), Verdict::Fresh);
        assert_eq!(g.check(A, b"u1", untimed, T0 + WINDOW_MS + 1), Verdict::Replay, "still remembered after the timed window");
        assert_eq!(g.check(A, b"u1", untimed, T0 + 40 * 24 * 3600 * 1000), Verdict::Replay);
        // A timed payload keeps the one-week memory.
        let timed = |ts: u64| format!("{{\"t\":\"x\",\"ts\":{ts}}}").into_bytes();
        assert_eq!(g.check(A, b"t1", &timed(T0), T0), Verdict::Fresh);
        assert_eq!(g.check(A, b"t1", &timed(T0 + WINDOW_MS), T0 + WINDOW_MS + 1), Verdict::Fresh, "forgotten after a week (its own ts keeps it from being replayed)");
        // The untimed marker survives a save and load.
        let mut h = ReplayGuard::from_bytes(&g.to_bytes());
        assert_eq!(h.check(A, b"u1", untimed, T0 + WINDOW_MS + 2), Verdict::Replay);
        // From the compatibility date an untimed payload is stale, so a captured copy never rings again.
        assert_eq!(g.check(A, b"u2", untimed, UNTIMED_REFUSED_FROM_MS), Verdict::Stale);
        assert_eq!(g.check(A, b"u1", untimed, UNTIMED_REFUSED_FROM_MS + 1), Verdict::Stale);
        assert_eq!(g.check(A, b"t2", &timed(UNTIMED_REFUSED_FROM_MS), UNTIMED_REFUSED_FROM_MS), Verdict::Fresh, "timed payloads are unaffected");
    }
}
