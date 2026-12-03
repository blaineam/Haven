//! Token buckets. One for requests that carry a good token, and one for failed sign-ins (per peer address,
//! checked BEFORE the token is compared, so a wrong guess costs the guesser).

use std::collections::HashMap;
use std::net::IpAddr;
use std::time::{Duration, Instant};

pub struct Bucket {
    capacity: f64,
    per_sec: f64,
    tokens: f64,
    at: Instant,
}

impl Bucket {
    pub fn new(capacity: f64, per_sec: f64, now: Instant) -> Self {
        Self { capacity, per_sec, tokens: capacity, at: now }
    }

    fn refill(&mut self, now: Instant) {
        let dt = now.saturating_duration_since(self.at).as_secs_f64();
        self.tokens = (self.tokens + dt * self.per_sec).min(self.capacity);
        self.at = now;
    }

    /// Take one token, or say how long until there is one.
    pub fn take(&mut self, now: Instant) -> Result<(), Duration> {
        self.refill(now);
        if self.tokens >= 1.0 {
            self.tokens -= 1.0;
            Ok(())
        } else {
            Err(Duration::from_secs_f64(((1.0 - self.tokens) / self.per_sec).ceil().max(1.0)))
        }
    }

    pub fn has_token(&mut self, now: Instant) -> bool {
        self.refill(now);
        self.tokens >= 1.0
    }
}

pub struct Limits {
    requests: Bucket,
    failures: HashMap<IpAddr, Bucket>,
}

/// 60 requests of burst, 1 a second after that: far above a marketing schedule, far below a flood.
const REQ_CAPACITY: f64 = 60.0;
const REQ_PER_SEC: f64 = 1.0;
/// 8 wrong tokens of burst, then one a 10 seconds.
const FAIL_CAPACITY: f64 = 8.0;
const FAIL_PER_SEC: f64 = 0.1;
const MAX_TRACKED_PEERS: usize = 4096;

impl Limits {
    pub fn new(now: Instant) -> Self {
        Self { requests: Bucket::new(REQ_CAPACITY, REQ_PER_SEC, now), failures: HashMap::new() }
    }

    /// Is this peer still allowed to try tokens? (Does not spend anything.)
    pub fn may_try(&mut self, peer: IpAddr, now: Instant) -> Result<(), Duration> {
        match self.failures.get_mut(&peer) {
            Some(b) => if b.has_token(now) { Ok(()) } else { Err(Duration::from_secs(10)) },
            None => Ok(()),
        }
    }

    pub fn record_failure(&mut self, peer: IpAddr, now: Instant) {
        if self.failures.len() >= MAX_TRACKED_PEERS && !self.failures.contains_key(&peer) {
            // Forget the peers that have fully recovered; if none have, the table is under attack and
            // the oldest-style cleanup would not help, so stop growing and let the global bucket guard.
            let mut full = Vec::new();
            for (ip, b) in self.failures.iter_mut() {
                if b.has_token(now) && b.tokens >= b.capacity {
                    full.push(*ip);
                }
            }
            for ip in full {
                self.failures.remove(&ip);
            }
            if self.failures.len() >= MAX_TRACKED_PEERS {
                return;
            }
        }
        let b = self.failures.entry(peer).or_insert_with(|| Bucket::new(FAIL_CAPACITY, FAIL_PER_SEC, now));
        let _ = b.take(now);
    }

    pub fn request(&mut self, now: Instant) -> Result<(), Duration> {
        self.requests.take(now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bucket_spends_burst_then_waits_and_refills() {
        let t0 = Instant::now();
        let mut b = Bucket::new(2.0, 1.0, t0);
        assert!(b.take(t0).is_ok() && b.take(t0).is_ok());
        let wait = b.take(t0).unwrap_err();
        assert!(wait >= Duration::from_secs(1));
        assert!(b.take(t0 + Duration::from_secs(1)).is_ok());
    }

    #[test]
    fn wrong_tokens_lock_a_peer_out_but_not_another() {
        let t0 = Instant::now();
        let mut l = Limits::new(t0);
        let (a, b): (IpAddr, IpAddr) = ("10.0.0.1".parse().unwrap(), "10.0.0.2".parse().unwrap());
        for _ in 0..8 {
            assert!(l.may_try(a, t0).is_ok());
            l.record_failure(a, t0);
        }
        assert!(l.may_try(a, t0).is_err(), "a is locked out");
        assert!(l.may_try(b, t0).is_ok(), "b is not");
        assert!(l.may_try(a, t0 + Duration::from_secs(11)).is_ok(), "a recovers");
    }
}
