//! Getting something small out at once (Apple `QuickSend`, Android `QuickSend.kt`).
//!
//! Field report (Jan 1, 2027): a small post waited about two minutes for a relay. Every way to a relay was
//! tried only after the one before it had run out of time, every relay after the one before it, and the next
//! try came after 5, 15, 45 and 135 seconds. Now the next way starts beside the first after a moment.

use std::collections::{BTreeMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use futures_util::future::{pending, select, Either};
use futures_util::stream::{FuturesUnordered, StreamExt};

/// Another relay beside the one that says nothing.
pub(crate) const NEXT_RELAY: Duration = Duration::from_millis(2_000);
/// Once one relay has it, the others get this long before the post counts as sent. They go on all the same.
pub(crate) const OTHERS: Duration = Duration::from_millis(1_000);
/// Nothing answers at all: wait a little and begin anew, rather than sit out every time limit there is.
pub(crate) const GIVE_UP: Duration = Duration::from_millis(12_000);

/// For one relay and a body of `bytes`: when the next way to it is tried beside the first, and when it counts as
/// silent. What is not that small gets longer, or a poor connection would carry it two and three times and never
/// get one through.
pub(crate) fn time(bytes: usize) -> (Duration, Duration) {
    let on_two_bars = Duration::from_millis(bytes as u64 * 1_000 / 8_192);
    (Duration::from_millis(2_500) + on_two_bars, GIVE_UP + 4 * on_two_bars)
}

/// Before the next try of something just posted, by how many have failed: seconds.
pub(crate) fn retry_secs(failed: u32) -> u64 {
    const WAITS: [u64; 5] = [3, 5, 10, 20, 30];
    WAITS[(failed as usize).min(WAITS.len() - 1)]
}

/// Ways to one relay, in the order they are tried.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Way {
    Address(String),
    /// The same address over another connection: one that died unnoticed takes what it is given and never answers.
    Again(String),
    Direct,
}

/// `resting`: addresses that failed a moment ago. They come last, but they do come: what failed for a poll in a
/// dead spot says nothing about now.
pub(crate) fn ways(addresses: &[String], resting: &HashSet<String>) -> Vec<Way> {
    let mut out = Vec::new();
    for (i, a) in addresses.iter().filter(|a| !resting.contains(*a)).enumerate() {
        out.push(Way::Address(a.clone()));
        if i == 0 {
            out.push(Way::Again(a.clone()));
        }
    }
    out.push(Way::Direct);
    out.extend(addresses.iter().filter(|a| resting.contains(*a)).cloned().map(Way::Address));
    out
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) type Try<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
/// A browser's futures are not `Send`.
#[cfg(target_arch = "wasm32")]
pub(crate) type Try<'a, T> = Pin<Box<dyn Future<Output = T> + 'a>>;

enum Event<T> {
    Ended(usize, T),
    Next,
    Over,
}

/// Run `tries` side by side, each begun `gap` after the one before it, or at once when none is running any more.
/// Returns what there is as soon as it is `enough`, all have ended or `cap` is over; the rest is dropped.
pub(crate) async fn race<'a, T: 'a>(
    tries: Vec<Try<'a, T>>,
    gap: Duration,
    cap: Duration,
    enough: impl Fn(&BTreeMap<usize, T>) -> bool,
) -> BTreeMap<usize, T> {
    let mut got = BTreeMap::new();
    let mut waiting = tries.into_iter().enumerate();
    let mut left = waiting.len();
    let mut running = FuturesUnordered::new();
    let mut over: Try<'static, ()> = Box::pin(crate::rt::sleep(cap));
    let mut next: Try<'static, ()> = Box::pin(pending());
    let mut begin = true;
    loop {
        if begin {
            let Some((i, t)) = waiting.next() else { return got };
            left -= 1;
            running.push(async move { (i, t.await) });
            next = if left > 0 { Box::pin(crate::rt::sleep(gap)) } else { Box::pin(pending()) };
            begin = false;
        }
        let event = match select(select(running.next(), &mut next), &mut over).await {
            Either::Left((Either::Left((Some((i, v)), _)), _)) => Event::Ended(i, v),
            Either::Left((Either::Left((None, _)), _)) | Either::Left((Either::Right(_), _)) => Event::Next,
            Either::Right(_) => Event::Over,
        };
        match event {
            Event::Ended(i, v) => {
                got.insert(i, v);
                if enough(&got) {
                    return got;
                }
                begin = running.is_empty();
            }
            Event::Next => begin = true,
            Event::Over => return got,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn way(word: &'static str, after_ms: u64) -> Try<'static, &'static str> {
        Box::pin(async move {
            tokio::time::sleep(Duration::from_millis(after_ms)).await;
            word
        })
    }
    async fn timed(tries: Vec<Try<'static, &'static str>>, gap: u64, cap: u64) -> (Vec<(usize, &'static str)>, f64) {
        let t0 = std::time::Instant::now();
        let got = race(tries, Duration::from_millis(gap), Duration::from_millis(cap), |g| g.values().any(|v| *v == "ok")).await;
        (got.into_iter().collect(), t0.elapsed().as_secs_f64())
    }

    #[tokio::test]
    async fn a_way_that_hangs_is_not_waited_out() {
        let (got, secs) = timed(vec![way("late", 60_000), way("ok", 50)], 200, 30_000).await;
        assert_eq!(got, [(1, "ok")]);
        assert!(secs < 5.0, "{secs}");
    }

    #[tokio::test]
    async fn a_way_that_fails_makes_room_at_once_and_a_good_one_is_the_only_one() {
        let (got, secs) = timed(vec![way("no", 0), way("no", 0), way("ok", 0)], 30_000, 60_000).await;
        assert_eq!(got, [(0, "no"), (1, "no"), (2, "ok")]);
        assert!(secs < 5.0, "{secs}");
        assert_eq!(timed(vec![way("ok", 20), way("ok", 0)], 30_000, 60_000).await.0, [(0, "ok")]);
    }

    #[tokio::test]
    async fn nobody_there_is_known_in_time() {
        let (got, secs) = timed(vec![way("late", 60_000), way("late", 60_000)], 50, 300).await;
        assert!(got.is_empty() && secs < 5.0, "{got:?} {secs}");
        assert!(timed(vec![], 50, 30_000).await.1 < 1.0);
        assert_eq!(timed(vec![way("no", 0), way("no", 0)], 30_000, 60_000).await.0.len(), 2, "all failed: no waiting");
    }

    #[test]
    fn an_address_that_failed_a_moment_ago_is_asked_last_but_is_asked() {
        let (a, b) = ("a".to_string(), "b".to_string());
        let both = [a.clone(), b.clone()];
        let none = HashSet::new();
        assert_eq!(ways(&both, &none), [Way::Address(a.clone()), Way::Again(a.clone()), Way::Address(b.clone()), Way::Direct]);
        let resting = HashSet::from([a.clone()]);
        assert_eq!(ways(&both, &resting), [Way::Address(b.clone()), Way::Again(b), Way::Direct, Way::Address(a)]);
    }

    #[test]
    fn a_poor_connection_is_not_made_to_carry_it_twice() {
        assert_eq!(time(1), (Duration::from_millis(2_500), GIVE_UP));
        assert!(time(30_000).0 > Duration::from_secs_f64(30_000.0 / 8_192.0));
        assert_eq!((0..6).map(retry_secs).collect::<Vec<_>>(), [3, 5, 10, 20, 30, 30]);
    }
}
