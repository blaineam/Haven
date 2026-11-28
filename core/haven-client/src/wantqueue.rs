//! The order a page's media is downloaded in. In a browser the page says what it is showing
//! ([`crate::engine::Engine::media_want`]) and this decides what is fetched next: a few at a time,
//! whatever was asked for most recently first, and nothing the reader has since scrolled away from.
//!
//! Starting every download as it was asked for left the thing on screen waiting behind everything
//! ever scrolled past, all at once on one connection.

use std::collections::{HashMap, VecDeque};

/// Downloads under way at once.
pub(crate) const SLOTS: usize = 6;
/// A request still waiting this long was not repeated, so it is no longer on screen: the page asks
/// again every 12 s for what is.
pub(crate) const STALE_MS: u64 = 20_000;
/// A download running this long stops counting against [`SLOTS`]: it may finish, but six that
/// hang must not stop everything behind them.
pub(crate) const SLOT_LEASE_MS: u64 = 60_000;
/// The most requests kept waiting.
const MAX_PENDING: usize = 300;
/// How many of the latest requests are remembered, to try again when new keys arrive.
const MAX_RECENT: usize = 60;
/// How old a remembered request may be and still be tried again.
const RECENT_MS: u64 = 10 * 60 * 1000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Want {
    pub circle: String,
    pub reference: String,
    asked_ms: u64,
}

#[derive(Default)]
pub(crate) struct WantQueue {
    /// Next to be fetched at the front.
    pending: VecDeque<Want>,
    active: HashMap<String, u64>,
    recent: VecDeque<Want>,
}

impl WantQueue {
    /// The page shows these now: ahead of everything asked for earlier, in the order given.
    pub fn ask(&mut self, circle: &str, references: &[String], now: u64) {
        for r in references.iter().rev() {
            let want = Want { circle: circle.to_string(), reference: r.clone(), asked_ms: now };
            self.recent.retain(|w| w.reference != *r);
            self.recent.push_front(want.clone());
            self.pending.retain(|w| w.reference != *r);
            if !self.active.contains_key(r) {
                self.pending.push_front(want);
            }
        }
        self.pending.truncate(MAX_PENDING);
        self.recent.truncate(MAX_RECENT);
    }

    /// The next download to start, if a slot is free. Call [`Self::done`] when it ends.
    pub fn take(&mut self, now: u64) -> Option<Want> {
        if self.active.values().filter(|&&at| now.saturating_sub(at) < SLOT_LEASE_MS).count() >= SLOTS {
            return None;
        }
        while let Some(want) = self.pending.pop_front() {
            if now.saturating_sub(want.asked_ms) <= STALE_MS {
                self.active.insert(want.reference.clone(), now);
                return Some(want);
            }
        }
        None
    }

    pub fn is_active(&self, reference: &str) -> bool {
        self.active.contains_key(reference)
    }

    pub fn is_pending(&self, reference: &str) -> bool {
        self.pending.iter().any(|w| w.reference == reference)
    }

    pub fn done(&mut self, reference: &str) {
        self.active.remove(reference);
    }

    /// Something changed that may let a failed download succeed (new keys): line up the latest
    /// requests again, BEHIND whatever is waiting. `skip` leaves out what is already held.
    pub fn ask_again(&mut self, now: u64, skip: impl Fn(&str) -> bool) {
        for w in &self.recent {
            if now.saturating_sub(w.asked_ms) > RECENT_MS
                || skip(&w.reference)
                || self.active.contains_key(&w.reference)
                || self.pending.iter().any(|p| p.reference == w.reference)
            {
                continue;
            }
            self.pending.push_back(Want { asked_ms: now, ..w.clone() });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refs(names: &[&str]) -> Vec<String> {
        names.iter().map(|s| s.to_string()).collect()
    }

    fn drain(q: &mut WantQueue, now: u64) -> Vec<String> {
        std::iter::from_fn(|| q.take(now)).map(|w| w.reference).collect()
    }

    #[test]
    fn only_a_few_run_at_once_and_what_was_asked_last_goes_first() {
        let mut q = WantQueue::default();
        let old: Vec<String> = (0..40).map(|i| format!("old{i}")).collect();
        q.ask("c", &old, 1_000);
        assert_eq!(drain(&mut q, 1_000), old[..SLOTS].to_vec());
        // The reader scrolls: what is on screen now takes the next free slots.
        q.ask("c", &refs(&["new-a", "new-b"]), 2_000);
        assert_eq!(drain(&mut q, 2_000), refs(&[]), "no slot free");
        q.done("old0");
        q.done("old1");
        assert_eq!(drain(&mut q, 2_000), refs(&["new-a", "new-b"]));
    }

    #[test]
    fn what_was_scrolled_past_is_not_downloaded() {
        let mut q = WantQueue::default();
        q.ask("c", &refs(&["gone", "still-here"]), 1_000);
        q.ask("c", &refs(&["still-here"]), 13_000);
        assert_eq!(drain(&mut q, 1_000 + STALE_MS + 1), refs(&["still-here"]));
    }

    #[test]
    fn asking_again_moves_ahead_without_a_second_download() {
        let mut q = WantQueue::default();
        q.ask("c", &refs(&["a"]), 1);
        assert_eq!(drain(&mut q, 1), refs(&["a"]));
        q.ask("c", &refs(&["a"]), 2);
        assert!(q.take(2).is_none(), "already under way");
        q.ask("c", &refs(&["b", "c"]), 3);
        q.ask("c", &refs(&["c"]), 4);
        assert_eq!(drain(&mut q, 4), refs(&["c", "b"]));
    }

    #[test]
    fn hung_downloads_do_not_stop_the_rest() {
        let mut q = WantQueue::default();
        let stuck: Vec<String> = (0..SLOTS).map(|i| format!("stuck{i}")).collect();
        q.ask("c", &stuck, 0);
        assert_eq!(drain(&mut q, 0).len(), SLOTS);
        q.ask("c", &refs(&["next"]), SLOT_LEASE_MS);
        assert_eq!(drain(&mut q, SLOT_LEASE_MS), refs(&["next"]));
    }

    #[test]
    fn new_keys_line_up_the_latest_requests_behind_what_is_on_screen() {
        let mut q = WantQueue::default();
        q.ask("c", &refs(&["failed", "held"]), 1_000);
        for r in drain(&mut q, 1_000) {
            q.done(&r);
        }
        q.ask("c", &refs(&["on-screen"]), 100_000);
        q.ask_again(100_000, |r| r == "held");
        assert_eq!(drain(&mut q, 100_000), refs(&["on-screen", "failed"]));
    }
}
