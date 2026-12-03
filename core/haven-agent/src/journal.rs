//! The idempotency journal: what lets the agent promise that one `Idempotency-Key` makes at most one post.
//!
//! An append-only file of JSON lines, `fsync`ed after every line, replayed on start:
//!
//! ```text
//! {"op":"begin","key":"..","circle":"..","fp":"..","ts":1700000000123,"at":1700000000}   intent, BEFORE authoring
//! {"op":"done","key":"..","id":".."}                                                      the post exists
//! {"op":"abort","key":".."}                                                               nothing was authored
//! ```
//!
//! **Crash safety.** The agent writes `begin` (with the post's `created_at`, `ts`) and syncs it BEFORE it
//! authors anything. A post's id is content-addressed from its author and `ts`, so a request that finds
//! its own `begin` without a `done` (the process died in between) can ask the engine whether it holds a
//! post at that `ts`, and if it does not, author at the SAME `ts`: the same id, which every device folds
//! into one item. There is no ordering of "post" and "record" in which a crash yields two posts.
//!
//! **Retention.** Entries are kept [`RETENTION_SECS`] (90 days; the contract asks for at least 30).
//! Compaction on open rewrites the file with a temp file, `fsync` and `rename`, so a crash while
//! compacting leaves the old file whole. A torn last line (power cut mid-write) is ignored and cut off.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// How long a key is remembered. The contract's floor is 30 days.
pub const RETENTION_SECS: u64 = 90 * 24 * 3600;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Entry {
    /// Intent recorded; the post may or may not exist yet.
    Pending { circle: String, fp: String, ts: u64, at: u64 },
    /// The post exists with this id.
    Done { circle: String, fp: String, ts: u64, id: String, at: u64 },
}

impl Entry {
    pub fn fp(&self) -> &str {
        match self {
            Entry::Pending { fp, .. } | Entry::Done { fp, .. } => fp,
        }
    }
    fn at(&self) -> u64 {
        match self {
            Entry::Pending { at, .. } | Entry::Done { at, .. } => *at,
        }
    }
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Line {
    Begin { key: String, circle: String, fp: String, ts: u64, at: u64 },
    Done { key: String, id: String },
    Abort { key: String },
}

pub struct Journal {
    inner: std::sync::Mutex<Inner>,
    clock: Box<dyn Fn() -> (u64, u64) + Send + Sync>,
    /// Tests only: make every write fail, as a full or failing disk would.
    pub fail_writes: std::sync::atomic::AtomicBool,
}

struct Inner {
    path: PathBuf,
    file: File,
    map: HashMap<String, Entry>,
    last_ts: u64,
}

fn sync_dir(path: &Path) {
    #[cfg(unix)]
    if let Some(dir) = path.parent() {
        if let Ok(d) = File::open(dir) {
            let _ = d.sync_all();
        }
    }
    #[cfg(not(unix))]
    let _ = path;
}

fn apply(map: &mut HashMap<String, Entry>, last_ts: &mut u64, line: Line) {
    match line {
        Line::Begin { key, circle, fp, ts, at } => {
            *last_ts = (*last_ts).max(ts);
            map.insert(key, Entry::Pending { circle, fp, ts, at });
        }
        Line::Done { key, id } => {
            if let Some(Entry::Pending { circle, fp, ts, at }) = map.get(&key).cloned() {
                map.insert(key, Entry::Done { circle, fp, ts, id, at });
            }
        }
        Line::Abort { key } => {
            if matches!(map.get(&key), Some(Entry::Pending { .. })) {
                map.remove(&key);
            }
        }
    }
}

fn render(map: &HashMap<String, Entry>) -> Vec<u8> {
    let mut keys: Vec<_> = map.keys().cloned().collect();
    keys.sort();
    let mut out = Vec::new();
    for key in keys {
        match &map[&key] {
            Entry::Pending { circle, fp, ts, at } => {
                let l = Line::Begin { key, circle: circle.clone(), fp: fp.clone(), ts: *ts, at: *at };
                out.extend(serde_json::to_vec(&l).unwrap());
                out.push(b'\n');
            }
            Entry::Done { circle, fp, ts, id, at } => {
                let b = Line::Begin { key: key.clone(), circle: circle.clone(), fp: fp.clone(), ts: *ts, at: *at };
                let d = Line::Done { key, id: id.clone() };
                for l in [b, d] {
                    out.extend(serde_json::to_vec(&l).unwrap());
                    out.push(b'\n');
                }
            }
        }
    }
    out
}

impl Journal {
    /// Open (creating) the journal at `path`, replaying it and dropping entries older than the retention.
    /// `clock` returns `(unix seconds, unix milliseconds)`.
    pub fn open(path: &Path, clock: Box<dyn Fn() -> (u64, u64) + Send + Sync>) -> std::io::Result<Self> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut text = String::new();
        if path.exists() {
            let mut f = File::open(path)?;
            let mut raw = Vec::new();
            f.read_to_end(&mut raw)?;
            // A torn tail (no newline, or not JSON) is the write that was cut off: it never completed, so
            // nothing was promised from it.
            text = String::from_utf8_lossy(&raw).into_owned();
        }
        let mut map = HashMap::new();
        let mut last_ts = 0u64;
        for raw_line in text.split_inclusive('\n') {
            if !raw_line.ends_with('\n') {
                break;
            }
            match serde_json::from_str::<Line>(raw_line.trim_end()) {
                Ok(line) => apply(&mut map, &mut last_ts, line),
                Err(_) => break,
            }
        }
        let (now_s, _) = clock();
        map.retain(|_, e| now_s.saturating_sub(e.at()) < RETENTION_SECS);
        // Compact: write the survivors to a temp file, sync, rename over the journal, sync the directory.
        let tmp = path.with_extension("tmp");
        {
            let mut t = File::create(&tmp)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                t.set_permissions(std::fs::Permissions::from_mode(0o600))?;
            }
            t.write_all(&render(&map))?;
            t.sync_all()?;
        }
        std::fs::rename(&tmp, path)?;
        sync_dir(path);
        let file = OpenOptions::new().append(true).open(path)?;
        Ok(Self { inner: std::sync::Mutex::new(Inner { path: path.to_path_buf(), file, map, last_ts }), clock, fail_writes: Default::default() })
    }

    fn append(&self, inner: &mut Inner, line: &Line) -> std::io::Result<()> {
        if self.fail_writes.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(std::io::Error::other("write failed"));
        }
        let mut bytes = serde_json::to_vec(line).unwrap();
        bytes.push(b'\n');
        inner.file.write_all(&bytes)?;
        inner.file.sync_data()
    }

    pub fn lookup(&self, key: &str) -> Option<Entry> {
        self.inner.lock().unwrap().map.get(key).cloned()
    }

    /// Record the intent to post, durably, and hand back the post's `created_at` (strictly greater than
    /// every earlier one, so two posts never share an id). Fails if a key already has an entry.
    pub fn begin(&self, key: &str, circle: &str, fp: &str) -> std::io::Result<u64> {
        let mut g = self.inner.lock().unwrap();
        if g.map.contains_key(key) {
            return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "key already recorded"));
        }
        let (now_s, now_ms) = (self.clock)();
        let ts = now_ms.max(g.last_ts + 1);
        let line = Line::Begin { key: key.into(), circle: circle.into(), fp: fp.into(), ts, at: now_s };
        self.append(&mut g, &line)?;
        g.last_ts = ts;
        g.map.insert(key.into(), Entry::Pending { circle: circle.into(), fp: fp.into(), ts, at: now_s });
        Ok(ts)
    }

    /// The post exists. Only after this returns does a request answer 201.
    pub fn done(&self, key: &str, id: &str) -> std::io::Result<()> {
        let mut g = self.inner.lock().unwrap();
        self.append(&mut g, &Line::Done { key: key.into(), id: id.into() })?;
        if let Some(Entry::Pending { circle, fp, ts, at }) = g.map.get(key).cloned() {
            g.map.insert(key.into(), Entry::Done { circle, fp, ts, id: id.into(), at });
        }
        Ok(())
    }

    /// Nothing was authored (the core refused): forget the intent so a later retry starts fresh.
    pub fn abort(&self, key: &str) -> std::io::Result<()> {
        let mut g = self.inner.lock().unwrap();
        self.append(&mut g, &Line::Abort { key: key.into() })?;
        if matches!(g.map.get(key), Some(Entry::Pending { .. })) {
            g.map.remove(key);
        }
        Ok(())
    }

    /// Intents that never reached `done` (a crash, or a request whose answer is still being decided).
    pub fn pending(&self) -> Vec<(String, Entry)> {
        let g = self.inner.lock().unwrap();
        g.map.iter().filter(|(_, e)| matches!(e, Entry::Pending { .. })).map(|(k, e)| (k.clone(), e.clone())).collect()
    }

    pub fn len(&self) -> usize {
        self.inner.lock().unwrap().map.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn path(&self) -> PathBuf {
        self.inner.lock().unwrap().path.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::Arc;

    fn dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("haven-agent-j-{tag}-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn clock(secs: Arc<AtomicU64>) -> Box<dyn Fn() -> (u64, u64) + Send + Sync> {
        Box::new(move || {
            let s = secs.load(Ordering::SeqCst);
            (s, s * 1000)
        })
    }

    #[test]
    fn a_done_key_survives_a_restart() {
        let p = dir("restart").join("idem.jsonl");
        let now = Arc::new(AtomicU64::new(1_800_000_000));
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        let ts = j.begin("k1", "default", "fp1").unwrap();
        j.done("k1", "m-1").unwrap();
        drop(j);
        let j = Journal::open(&p, clock(now)).unwrap();
        assert_eq!(j.lookup("k1"), Some(Entry::Done { circle: "default".into(), fp: "fp1".into(), ts, id: "m-1".into(), at: 1_800_000_000 }));
    }

    #[test]
    fn a_key_is_kept_for_the_whole_retention_and_dropped_after() {
        let p = dir("retention").join("idem.jsonl");
        let now = Arc::new(AtomicU64::new(1_800_000_000));
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        j.begin("k", "c", "f").unwrap();
        j.done("k", "m").unwrap();
        drop(j);
        for days in [1u64, 30, 31, 89] {
            now.store(1_800_000_000 + days * 86_400, Ordering::SeqCst);
            let j = Journal::open(&p, clock(now.clone())).unwrap();
            assert!(j.lookup("k").is_some(), "still remembered after {days} days");
        }
        now.store(1_800_000_000 + 91 * 86_400, Ordering::SeqCst);
        let j = Journal::open(&p, clock(now)).unwrap();
        assert!(j.lookup("k").is_none(), "dropped only after the retention");
        assert!(RETENTION_SECS >= 30 * 86_400);
    }

    #[test]
    fn a_crash_between_begin_and_done_leaves_a_pending_intent_with_its_timestamp() {
        let p = dir("crash").join("idem.jsonl");
        let now = Arc::new(AtomicU64::new(1_800_000_000));
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        let ts = j.begin("k", "default", "f").unwrap();
        drop(j); // the process dies here: authored or not, no `done`
        let j = Journal::open(&p, clock(now)).unwrap();
        assert_eq!(j.lookup("k"), Some(Entry::Pending { circle: "default".into(), fp: "f".into(), ts, at: 1_800_000_000 }));
        assert_eq!(j.pending().len(), 1);
    }

    #[test]
    fn a_torn_last_line_is_ignored_and_earlier_keys_survive() {
        let p = dir("torn").join("idem.jsonl");
        let now = Arc::new(AtomicU64::new(1_800_000_000));
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        j.begin("a", "c", "f").unwrap();
        j.done("a", "m-a").unwrap();
        drop(j);
        let mut f = OpenOptions::new().append(true).open(&p).unwrap();
        f.write_all(b"{\"op\":\"begin\",\"key\":\"b\",\"circ").unwrap();
        drop(f);
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        assert!(matches!(j.lookup("a"), Some(Entry::Done { .. })));
        assert!(j.lookup("b").is_none());
        // And the journal still accepts new lines after the repair.
        j.begin("b", "c", "f").unwrap();
        drop(j);
        let j = Journal::open(&p, clock(now)).unwrap();
        assert!(j.lookup("b").is_some());
    }

    #[test]
    fn timestamps_never_repeat_even_within_one_millisecond_or_after_a_clock_step_back() {
        let p = dir("ts").join("idem.jsonl");
        let now = Arc::new(AtomicU64::new(1_800_000_000));
        let j = Journal::open(&p, clock(now.clone())).unwrap();
        let a = j.begin("a", "c", "f").unwrap();
        let b = j.begin("b", "c", "f").unwrap();
        assert!(b > a);
        drop(j);
        now.store(1_700_000_000, Ordering::SeqCst); // the clock jumps back
        let j = Journal::open(&p, clock(now)).unwrap();
        assert!(j.begin("c", "c", "f").unwrap() > b);
    }

    #[test]
    fn a_begun_key_cannot_be_begun_again_and_an_abort_frees_it() {
        let p = dir("abort").join("idem.jsonl");
        let j = Journal::open(&p, clock(Arc::new(AtomicU64::new(1_800_000_000)))).unwrap();
        j.begin("k", "c", "f").unwrap();
        assert!(j.begin("k", "c", "f").is_err());
        j.abort("k").unwrap();
        assert!(j.begin("k", "c", "f").is_ok());
    }

    #[test]
    fn the_journal_file_is_private() {
        let p = dir("mode").join("idem.jsonl");
        let _j = Journal::open(&p, clock(Arc::new(AtomicU64::new(1_800_000_000)))).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o077, 0);
        }
    }
}
