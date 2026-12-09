//! Shelf accounting for the three lanes strangers may write to (self-sync slots, invite blobs,
//! discovery records): an in-memory index with ATOMIC reservations.
//!
//! Before, every PUT walked the lane and `stat`-ed every file to learn what was held, and the
//! check (`*_room`) and the write were separate steps, so concurrent strangers could each pass the
//! check and together overshoot a cap, at O(files) disk work per request. Now one index per store
//! root holds the counts. A PUT reserves its space under the index lock in a single step (check and
//! count together), writes, then commits; a reservation that is dropped without a commit (refused,
//! failed or abandoned write) is undone. The index is rebuilt from disk when first used, after every
//! sweep, and at most once per [`REFRESH`] otherwise, which bounds drift from anything that wrote
//! outside these paths (mesh replication, an operator).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::{
    invite_key, safe_path, self_sync_account, walk_keys, INVITE_PREFIX, MAX_DISCOVERY_RECORDS, MAX_INVITES_PER_ACCOUNT,
    MAX_INVITES_TOTAL, MAX_SELF_BLOB, SELF_KNOWN_BYTES, SELF_KNOWN_KEYS, SELF_STRANGER_BYTES, SELF_STRANGER_KEYS,
    SELF_STRANGER_TOTAL_BYTES, SELF_TOTAL_BYTES,
};

/// The index is trusted for this long before it is rebuilt from disk.
const REFRESH: Duration = Duration::from_secs(60);

#[derive(Default)]
struct AcctUse {
    keys: usize,
    bytes: u64,
    /// Whether the relay served this account when it last wrote (a stranger's bytes count against
    /// the stranger ceiling).
    served: bool,
}

#[derive(Default)]
struct Index {
    built: Option<Instant>,
    /// How many times this index was rebuilt from disk (tests).
    rebuilds: usize,
    self_slots: HashMap<String, (String, u64)>,
    accts: HashMap<String, AcctUse>,
    self_total: u64,
    stranger_total: u64,
    invites: HashMap<String, String>,
    invites_per_acct: HashMap<String, usize>,
    discovery: HashSet<String>,
}

impl Index {
    fn add_bytes(&mut self, acct: &str, delta: i64) {
        let u = self.accts.entry(acct.to_string()).or_default();
        let apply = |v: u64| (v as i64 + delta).max(0) as u64;
        u.bytes = apply(u.bytes);
        self.self_total = apply(self.self_total);
        if !u.served {
            self.stranger_total = apply(self.stranger_total);
        }
    }

    fn set_served(&mut self, acct: &str, served: bool) {
        let u = self.accts.entry(acct.to_string()).or_default();
        if u.served != served {
            if served {
                self.stranger_total = self.stranger_total.saturating_sub(u.bytes);
            } else {
                self.stranger_total += u.bytes;
            }
            u.served = served;
        }
    }

    fn put_self(&mut self, key: &str, acct: &str, len: u64) -> Option<u64> {
        let old = self.self_slots.insert(key.to_string(), (acct.to_string(), len)).map(|(_, l)| l);
        if old.is_none() {
            self.accts.entry(acct.to_string()).or_default().keys += 1;
        }
        self.add_bytes(acct, len as i64 - old.unwrap_or(0) as i64);
        old
    }

    fn drop_self(&mut self, key: &str) {
        if let Some((acct, len)) = self.self_slots.remove(key) {
            self.add_bytes(&acct, -(len as i64));
            if let Some(u) = self.accts.get_mut(&acct) {
                u.keys = u.keys.saturating_sub(1);
            }
        }
    }

    fn rebuild(&mut self, root: &Path, serves: &dyn Fn(&str) -> bool) {
        let rebuilds = self.rebuilds + 1;
        *self = Index { rebuilds, ..Default::default() };
        if let Ok(dir) = safe_path(root, "haven/self") {
            walk_keys(root, &dir, &mut |k, path| {
                let len = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                let acct = self_sync_account(&k).unwrap_or("").to_string();
                if !self.accts.contains_key(&acct) {
                    let served = serves(&acct);
                    self.accts.insert(acct.clone(), AcctUse { served, ..Default::default() });
                }
                self.put_self(&k, &acct, len);
            });
        }
        if let Ok(dir) = safe_path(root, INVITE_PREFIX) {
            walk_keys(root, &dir, &mut |k, _| {
                let acct = invite_key(&k).map(|(a, _, _)| a.to_string());
                if let Some(acct) = acct {
                    *self.invites_per_acct.entry(acct.clone()).or_insert(0) += 1;
                    self.invites.insert(k, acct);
                }
            });
        }
        if let Ok(dir) = safe_path(root, crate::discovery::DISCOVERY_PREFIX) {
            walk_keys(root, &dir, &mut |k, _| {
                self.discovery.insert(k);
            });
        }
        self.built = Some(Instant::now());
    }

    fn fresh(&self) -> bool {
        self.built.is_some_and(|b| b.elapsed() < REFRESH)
    }
}

/// How many times the index for `root` was rebuilt from disk (tests: reservations must not walk the shelf).
#[cfg(test)]
fn rebuilds_of(root: &Path) -> usize {
    index_for(root).lock().unwrap_or_else(|e| e.into_inner()).rebuilds
}

fn index_for(root: &Path) -> Arc<Mutex<Index>> {
    static M: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<Index>>>>> = OnceLock::new();
    let mut m = M.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
    m.entry(root.to_path_buf()).or_default().clone()
}

/// A hold on shelf space. Call [`commit`](Self::commit) once the write landed; dropping it without
/// that gives the space back.
pub(crate) struct Reservation {
    idx: Option<Arc<Mutex<Index>>>,
    undo: Undo,
    committed: bool,
}

enum Undo {
    None,
    SelfNew(String),
    SelfRewrite { key: String, acct: String, was: u64 },
    InviteNew(String),
    DiscoveryNew(String),
}

impl Reservation {
    fn inert() -> Self {
        Reservation { idx: None, undo: Undo::None, committed: true }
    }
    pub(crate) fn commit(mut self) {
        self.committed = true;
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        if self.committed {
            return;
        }
        let Some(idx) = &self.idx else { return };
        let mut i = idx.lock().unwrap_or_else(|e| e.into_inner());
        match std::mem::replace(&mut self.undo, Undo::None) {
            Undo::None => {}
            Undo::SelfNew(key) => i.drop_self(&key),
            Undo::SelfRewrite { key, acct, was } => {
                i.put_self(&key, &acct, was);
            }
            Undo::InviteNew(key) => {
                if let Some(acct) = i.invites.remove(&key) {
                    if let Some(n) = i.invites_per_acct.get_mut(&acct) {
                        *n = n.saturating_sub(1);
                    }
                }
            }
            Undo::DiscoveryNew(key) => {
                i.discovery.remove(&key);
            }
        }
    }
}

/// Reserve room for a self-sync write of `new_len` bytes at `key`. `None` = no room (or too big).
/// A key outside the self-sync lane needs no reservation. A re-write of a held slot is charged for
/// the bytes it adds (account, relay-wide and stranger budgets); a NEW slot must fit the account's budget (large for an account the
/// relay serves, small for a stranger) and the relay-wide ceilings.
pub(crate) fn self_reserve(root: &Path, key: &str, new_len: u64, serves: &dyn Fn(&str) -> bool) -> Option<Reservation> {
    let Some(acct) = self_sync_account(key) else { return Some(Reservation::inert()) };
    if new_len > MAX_SELF_BLOB {
        return None;
    }
    let arc = index_for(root);
    let mut i = arc.lock().unwrap_or_else(|e| e.into_inner());
    if !i.fresh() {
        i.rebuild(root, serves);
    }
    let served = serves(acct);
    i.set_served(acct, served);
    let (max_keys, max_bytes) = if served { (SELF_KNOWN_KEYS, SELF_KNOWN_BYTES) } else { (SELF_STRANGER_KEYS, SELF_STRANGER_BYTES) };
    let (keys, bytes) = i.accts.get(acct).map(|u| (u.keys, u.bytes)).unwrap_or((0, 0));
    if let Some((_, was)) = i.self_slots.get(key).cloned() {
        // A rewrite is charged for what it ADDS: the account's bytes, the relay-wide total and, for a
        // stranger, the stranger total must all hold the growth. A rewrite that does not grow the slot
        // is always allowed (an account over a budget can still replace what it already has).
        let grow = new_len.saturating_sub(was);
        let fits = grow == 0
            || (bytes + grow <= max_bytes
                && i.self_total + grow <= SELF_TOTAL_BYTES
                && (served || i.stranger_total + grow <= SELF_STRANGER_TOTAL_BYTES));
        if !fits {
            return None;
        }
        i.put_self(key, acct, new_len);
        drop(i);
        return Some(Reservation { idx: Some(arc), undo: Undo::SelfRewrite { key: key.to_string(), acct: acct.to_string(), was }, committed: false });
    }
    let fits = keys < max_keys
        && bytes + new_len <= max_bytes
        && i.self_total + new_len <= SELF_TOTAL_BYTES
        && (served || i.stranger_total + new_len <= SELF_STRANGER_TOTAL_BYTES);
    if !fits {
        return None;
    }
    i.put_self(key, acct, new_len);
    drop(i);
    Some(Reservation { idx: Some(arc), undo: Undo::SelfNew(key.to_string()), committed: false })
}

/// Reserve one more invite blob at `key` (a re-PUT of a held key always fits).
pub(crate) fn invite_reserve(root: &Path, key: &str) -> Option<Reservation> {
    let (acct, _, _) = invite_key(key)?;
    let arc = index_for(root);
    let mut i = arc.lock().unwrap_or_else(|e| e.into_inner());
    if !i.fresh() {
        i.rebuild(root, &|_| false);
    }
    if i.invites.contains_key(key) {
        return Some(Reservation::inert());
    }
    if i.invites_per_acct.get(acct).copied().unwrap_or(0) >= MAX_INVITES_PER_ACCOUNT || i.invites.len() >= MAX_INVITES_TOTAL {
        return None;
    }
    i.invites.insert(key.to_string(), acct.to_string());
    *i.invites_per_acct.entry(acct.to_string()).or_insert(0) += 1;
    drop(i);
    Some(Reservation { idx: Some(arc), undo: Undo::InviteNew(key.to_string()), committed: false })
}

/// Reserve a discovery record at `key`: always for a refresh and for a served publisher up to a
/// higher ceiling, otherwise only while the shelf is under [`MAX_DISCOVERY_RECORDS`].
pub(crate) fn discovery_reserve(root: &Path, key: &str, publisher_known: bool) -> Option<Reservation> {
    let arc = index_for(root);
    let mut i = arc.lock().unwrap_or_else(|e| e.into_inner());
    if !i.fresh() {
        i.rebuild(root, &|_| false);
    }
    if i.discovery.contains(key) {
        return Some(Reservation::inert());
    }
    if i.discovery.len() >= if publisher_known { MAX_DISCOVERY_RECORDS * 4 } else { MAX_DISCOVERY_RECORDS } {
        return None;
    }
    i.discovery.insert(key.to_string());
    drop(i);
    Some(Reservation { idx: Some(arc), undo: Undo::DiscoveryNew(key.to_string()), committed: false })
}

/// Something outside the reservation path removed files from these lanes (the hourly sweep): the
/// index is rebuilt from disk on its next use.
pub(crate) fn invalidate(root: &Path) {
    let arc = index_for(root);
    arc.lock().unwrap_or_else(|e| e.into_inner()).built = None;
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("haven-shelf-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// Many strangers writing at once: the check and the count are one step, so the caps hold exactly.
    #[test]
    fn concurrent_stranger_writes_cannot_overshoot_the_account_caps() {
        let dir = tmp("conc");
        let acct = "ab".repeat(32);
        let accepted = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let mut handles = Vec::new();
        for t in 0..16 {
            let (dir, acct, accepted) = (dir.clone(), acct.clone(), accepted.clone());
            handles.push(std::thread::spawn(move || {
                for i in 0..16 {
                    let key = format!("haven/self/{acct}/state/{t}-{i}");
                    if let Some(hold) = self_reserve(&dir, &key, 1024, &|_| false) {
                        hold.commit();
                        accepted.fetch_add(1, Ordering::SeqCst);
                    }
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(accepted.load(Ordering::SeqCst), SELF_STRANGER_KEYS, "256 racing PUTs, exactly the stranger key cap held");
        // The byte budget binds the same way under a race.
        let dir2 = tmp("conc-bytes");
        let bytes_ok = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let mut hs = Vec::new();
        for t in 0..8 {
            let (dir2, acct, bytes_ok) = (dir2.clone(), acct.clone(), bytes_ok.clone());
            hs.push(std::thread::spawn(move || {
                let key = format!("haven/self/{acct}/state/b{t}");
                if let Some(hold) = self_reserve(&dir2, &key, SELF_STRANGER_BYTES / 4, &|_| false) {
                    hold.commit();
                    bytes_ok.fetch_add(1, Ordering::SeqCst);
                }
            }));
        }
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(bytes_ok.load(Ordering::SeqCst), 4, "a quarter of the budget each: four fit, never five");
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::remove_dir_all(&dir2);
    }

    /// Racing invite and discovery PUTs hold their ceilings too.
    #[test]
    fn concurrent_invites_hold_the_per_account_cap() {
        let dir = tmp("inv");
        let acct = "cd".repeat(32);
        let ok = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let hs: Vec<_> = (0..(MAX_INVITES_PER_ACCOUNT * 2))
            .map(|i| {
                let (dir, acct, ok) = (dir.clone(), acct.clone(), ok.clone());
                std::thread::spawn(move || {
                    if let Some(h) = invite_reserve(&dir, &format!("{INVITE_PREFIX}{acct}/{i:064x}")) {
                        h.commit();
                        ok.fetch_add(1, Ordering::SeqCst);
                    }
                })
            })
            .collect();
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(ok.load(Ordering::SeqCst), MAX_INVITES_PER_ACCOUNT);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A reservation that is dropped (refused or failed write) gives its space back; a re-write is undone to
    /// the old size; and reserving does not walk the shelf again.
    #[test]
    fn dropped_reservations_are_undone_and_reserving_does_not_walk_the_disk() {
        let dir = tmp("undo");
        let acct = "ef".repeat(32);
        let key = |i: usize| format!("haven/self/{acct}/state/{i}");
        
        for i in 0..SELF_STRANGER_KEYS {
            drop(self_reserve(&dir, &key(i), 10, &|_| false).expect("room"));   // never committed: every one is undone
        }
        for i in 0..SELF_STRANGER_KEYS {
            self_reserve(&dir, &key(i), 10, &|_| false).expect("the failed writes left nothing held").commit();
        }
        assert!(self_reserve(&dir, &key(SELF_STRANGER_KEYS), 10, &|_| false).is_none(), "now the cap is real");
        // A rewrite that fails goes back to its old size.
        {
            let g = self_reserve(&dir, &key(0), SELF_STRANGER_BYTES / 2, &|_| false).expect("a held slot may be re-written");
            drop(g);
        }
        assert!(self_reserve(&dir, &key(1), SELF_STRANGER_BYTES - 1000, &|_| false).is_some(), "the abandoned rewrite did not keep its bytes");
        assert_eq!(rebuilds_of(&dir), 1, "one walk to build the index, none per request");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A stranger cannot create tiny slots and grow each: a rewrite is charged for the bytes it adds,
    /// so the account's byte budget binds rewrites exactly as it binds new slots.
    #[test]
    fn rewrites_of_a_held_slot_are_charged_to_the_budgets() {
        let dir = tmp("rewrite");
        let acct = "12".repeat(32);
        let key = |i: usize| format!("haven/self/{acct}/state/{i}");
        for i in 0..4 {
            self_reserve(&dir, &key(i), 10, &|_| false).expect("tiny slots are cheap").commit();
        }
        let quarter = SELF_STRANGER_BYTES / 4;
        for i in 0..4 {
            self_reserve(&dir, &key(i), quarter, &|_| false).expect("four quarters of the budget fit").commit();
        }
        // The budget is now used: growing any slot by even a byte is refused, and refusing changes nothing.
        assert!(self_reserve(&dir, &key(0), quarter + 1, &|_| false).is_none(), "growth past the account budget is refused");
        assert!(self_reserve(&dir, &key(3), MAX_SELF_BLOB, &|_| false).is_none());
        // Rewrites that do not grow a slot (or shrink it) always go through, even at the limit.
        self_reserve(&dir, &key(0), quarter, &|_| false).expect("same size").commit();
        self_reserve(&dir, &key(0), 5, &|_| false).expect("shrinking").commit();
        // The freed bytes can be used by another slot's growth, and no more than that.
        assert!(self_reserve(&dir, &key(1), quarter + (quarter - 5), &|_| false).is_some());
        assert!(self_reserve(&dir, &key(1), quarter + (quarter - 5) + 1, &|_| false).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The same across many slots: tiny slots each rewritten as large as the per-slot cap allows never
    /// add up to more than the stranger account budget.
    #[test]
    fn many_slots_rewritten_large_stay_inside_the_account_budget() {
        let dir = tmp("rewrite-cap");
        let acct = "34".repeat(32);
        let key = |i: usize| format!("haven/self/{acct}/state/{i}");
        for i in 0..SELF_STRANGER_KEYS {
            self_reserve(&dir, &key(i), 1, &|_| false).expect("a tiny slot").commit();
        }
        let mut held = SELF_STRANGER_KEYS as u64;
        for i in 0..SELF_STRANGER_KEYS {
            if let Some(g) = self_reserve(&dir, &key(i), MAX_SELF_BLOB, &|_| false) {
                g.commit();
                held += MAX_SELF_BLOB - 1;
            }
        }
        assert!(held <= SELF_STRANGER_BYTES, "{held} bytes held through rewrites against a {SELF_STRANGER_BYTES} budget");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
