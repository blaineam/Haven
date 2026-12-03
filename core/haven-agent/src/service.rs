//! What the agent does for each request, apart from HTTP: the idempotent post.
//!
//! The order of a new post, for one key, is the whole safety argument:
//!
//! 1. take the key's lock (a second identical request waits here, then finds the answer);
//! 2. look the key up. `Done` -> answer `200 created:false` with the first id, authoring nothing;
//! 3. `Pending` (an earlier attempt died, or its answer was lost before `done`): ask the engine whether it
//!    already holds a post at the journalled `ts`. If so, record `done` and answer with it. If not, author at
//!    that SAME `ts` (same id: see `journal.rs`), so even a post that left this machine before the crash
//!    is folded into one item by every device;
//! 4. otherwise write `begin` (fsync) -> author -> flush the engine's state -> write `done` (fsync) -> `201`.
//!
//! When the engine refuses (not in the circle, offline) the intent is aborted so a retry starts clean.
//! When the journal cannot be written, nothing is authored at all.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use sha2::{Digest, Sha256};

use crate::journal::{Entry, Journal};
use crate::media::{self, Kind, MediaError};

pub const MAX_TEXT_CHARS: usize = 10_000;
pub const MAX_KEY_LEN: usize = 200;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Circle {
    pub id: String,
    pub name: String,
    pub members: u32,
}

#[derive(Clone, Debug)]
pub struct Attach {
    pub kind: Kind,
    /// What is sealed: a picture with its metadata removed, a video as uploaded.
    pub bytes: Vec<u8>,
    /// SHA-256 of the bytes as UPLOADED. The key's fingerprint uses this, so a retry matches however the
    /// cleaning is later implemented.
    pub raw_sha: [u8; 32],
}

#[derive(Debug, PartialEq, Eq)]
pub enum PostError {
    NoCircle,
    NotMember,
    /// The device is not linked / not running, so nothing could be authored.
    Offline,
    Failed(String),
}

/// The Haven side: an `Engine` in production, an in-memory stand-in in tests.
pub trait Poster: Send + Sync + 'static {
    fn ready(&self) -> bool;
    /// Circles this device can post to (never direct messages).
    fn circles(&self) -> Vec<Circle>;
    /// Author ONE post at exactly `ts`. Authoring the same post at the same `ts` again must give the same id.
    fn author(&self, circle: &str, text: &str, attach: Option<&Attach>, ts: u64) -> Result<String, PostError>;
    /// The id of the post this device holds in `circle` at `ts`, if any.
    fn find(&self, circle: &str, ts: u64) -> Option<String>;
    /// Make what was authored durable before it is recorded as done.
    fn flush(&self);
    fn device_name(&self) -> String;
    fn account(&self) -> String;
}

#[derive(Debug, PartialEq, Eq)]
pub struct ApiError {
    pub status: u16,
    pub code: &'static str,
    pub message: String,
    pub retry_after: Option<u64>,
}

impl ApiError {
    pub fn new(status: u16, code: &'static str, message: impl Into<String>) -> Self {
        Self { status, code, message: message.into(), retry_after: None }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct Posted {
    pub id: String,
    pub created: bool,
}

pub struct Service<P: Poster> {
    pub poster: Arc<P>,
    pub journal: Arc<Journal>,
    key_locks: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
    /// One authoring at a time: the engine's state and the `ts` order are one sequence.
    author_lock: tokio::sync::Mutex<()>,
}

fn fingerprint(circle: &str, text: &str, attach: Option<&Attach>) -> String {
    let mut h = Sha256::new();
    h.update(circle.as_bytes());
    h.update([0]);
    h.update(text.as_bytes());
    h.update([0]);
    if let Some(a) = attach {
        h.update([a.kind as u8 + 1]);
        h.update(a.raw_sha);
    }
    hex::encode(h.finalize())
}

pub fn valid_key(key: &str) -> bool {
    !key.is_empty() && key.len() <= MAX_KEY_LEN && key.bytes().all(|b| (0x21..0x7f).contains(&b))
}

impl<P: Poster> Service<P> {
    pub fn new(poster: Arc<P>, journal: Arc<Journal>) -> Self {
        Self { poster, journal, key_locks: Mutex::new(HashMap::new()), author_lock: tokio::sync::Mutex::new(()) }
    }

    pub fn hello(&self) -> serde_json::Value {
        serde_json::json!({ "agent": "haven-agent", "api": 1, "device": self.poster.device_name(), "account": self.poster.account() })
    }

    pub fn circles(&self) -> serde_json::Value {
        let list: Vec<_> = self.poster.circles().into_iter().map(|c| serde_json::json!({ "id": c.id, "name": c.name, "members": c.members })).collect();
        serde_json::json!({ "circles": list })
    }

    /// Startup: settle intents a crash left behind, as far as the engine can tell without a request. An
    /// intent whose post the engine holds becomes `done`; one it does not hold stays pending until the
    /// client asks again with the same key (only the request carries the text to author).
    pub fn recover(&self) -> usize {
        let mut settled = 0;
        for (key, entry) in self.journal.pending() {
            if let Entry::Pending { circle, ts, .. } = entry {
                if let Some(id) = self.poster.find(&circle, ts) {
                    if self.journal.done(&key, &id).is_ok() {
                        settled += 1;
                    }
                }
            }
        }
        settled
    }

    fn lock_for(&self, key: &str) -> Arc<tokio::sync::Mutex<()>> {
        self.key_locks.lock().unwrap().entry(key.to_string()).or_default().clone()
    }

    fn release(&self, key: &str) {
        let mut m = self.key_locks.lock().unwrap();
        if let Some(l) = m.get(key) {
            // The map's copy plus nobody else: no request is waiting on this key.
            if Arc::strong_count(l) == 1 {
                m.remove(key);
            }
        }
    }

    /// Check an upload and turn it into what is sealed (CPU work for a picture: call from a blocking
    /// thread). Never touches the journal.
    pub fn prepare(text: String, upload: Option<(String, Vec<u8>)>) -> Result<(String, Option<Attach>), ApiError> {
        if text.chars().count() > MAX_TEXT_CHARS {
            return Err(ApiError::new(413, "too_large", "That text is too long for one post."));
        }
        let attach = match upload {
            None => None,
            Some((mime, bytes)) => {
                let kind = Kind::from_mime(&mime).ok_or_else(|| ApiError::new(400, "bad_media", "Only image/jpeg, image/png and video/mp4 can be posted."))?;
                let raw_sha: [u8; 32] = Sha256::digest(&bytes).into();
                Some(Attach { kind, bytes: media::clean(kind, &bytes)?, raw_sha })
            }
        };
        if text.trim().is_empty() && attach.is_none() {
            return Err(ApiError::new(400, "empty", "There is nothing to post."));
        }
        Ok((text, attach))
    }

    pub async fn post(&self, key: &str, circle: &str, text: String, attach: Option<Attach>) -> Result<Posted, ApiError> {
        if !valid_key(key) {
            return Err(ApiError::new(400, "key", "An Idempotency-Key header (printable, up to 200 characters) is required."));
        }
        let lock = self.lock_for(key);
        let result = {
            let _held = lock.lock().await;
            self.post_locked(key, circle, text, attach).await
        };
        drop(lock);
        self.release(key);
        result
    }

    async fn post_locked(&self, key: &str, circle: &str, text: String, attach: Option<Attach>) -> Result<Posted, ApiError> {
        let fp = fingerprint(circle, &text, attach.as_ref());
        let mismatch = || ApiError::new(422, "key_reused", "That Idempotency-Key was already used for a different post.");
        let ts = match self.journal.lookup(key) {
            Some(Entry::Done { fp: first, id, .. }) => {
                return if first == fp { Ok(Posted { id, created: false }) } else { Err(mismatch()) };
            }
            Some(Entry::Pending { fp: first, ts, circle: first_circle, .. }) => {
                if first != fp {
                    return Err(mismatch());
                }
                // An earlier attempt died between intent and record. Did it author?
                if let Some(id) = self.poster.find(&first_circle, ts) {
                    self.record_done(key, &id)?;
                    return Ok(Posted { id, created: false });
                }
                ts // not found: author at the SAME ts, so the id is the one any earlier send used
            }
            None => {
                if !self.poster.ready() {
                    return Err(offline());
                }
                if !self.poster.circles().iter().any(|c| c.id == circle) {
                    return Err(no_circle());
                }
                self.journal.begin(key, circle, &fp).map_err(journal_error)?
            }
        };
        let _a = self.author_lock.lock().await;
        // Re-check under the author lock: a request that was waiting on the same pending entry is
        // impossible (the key lock serialises it), but the engine may have been unlinked meanwhile.
        if !self.poster.ready() {
            return Err(offline());
        }
        match self.poster.author(circle, &text, attach.as_ref(), ts) {
            Ok(id) => {
                self.poster.flush();
                self.record_done(key, &id)?;
                Ok(Posted { id, created: true })
            }
            Err(e) => {
                // The core refused before authoring anything: forget the intent so a retry is a fresh post.
                let _ = self.journal.abort(key);
                Err(match e {
                    PostError::NoCircle => no_circle(),
                    PostError::NotMember => ApiError::new(409, "not_member", "This device is not allowed to post in that circle."),
                    PostError::Offline => offline(),
                    PostError::Failed(_) => ApiError::new(500, "internal", "The post could not be made. Try again with the same key."),
                })
            }
        }
    }

    fn record_done(&self, key: &str, id: &str) -> Result<(), ApiError> {
        // The post exists. If the record cannot be written the answer is "unknown" (500): the client
        // retries with the same key, finds the pending intent, finds the post by its `ts`, and records it.
        self.journal.done(key, id).map_err(|_| ApiError::new(500, "internal", "The post was made but could not be recorded yet. Try again with the same key."))
    }
}

fn offline() -> ApiError {
    let mut e = ApiError::new(503, "offline", "The agent cannot reach this circle's relays right now.");
    e.retry_after = Some(60);
    e
}

fn no_circle() -> ApiError {
    ApiError::new(404, "no_circle", "No such circle, or this device left it.")
}

fn journal_error(_: std::io::Error) -> ApiError {
    // Nothing was authored: without a durable intent the agent will not post.
    ApiError::new(500, "internal", "The agent could not write its key journal, so it did not post.")
}

impl From<MediaError> for ApiError {
    fn from(e: MediaError) -> Self {
        match e {
            MediaError::TooLarge => ApiError::new(413, "too_large", "That file is too big."),
            MediaError::BadType => ApiError::new(400, "bad_media", "The file is not the type it says it is."),
            MediaError::Unreadable => ApiError::new(400, "bad_media", "That picture could not be read."),
        }
    }
}

#[cfg(test)]
pub(crate) mod fake {
    use super::*;
    use std::collections::BTreeMap;

    /// An in-memory Haven. Ids are content-addressed from `(circle, ts)` like the real engine's, and a
    /// post authored twice at the same ts is ONE item. `lost` models an engine that dies before it
    /// persists what it authored (the post is gone from this device but may have been sent).
    pub struct FakePoster {
        pub circles: Vec<Circle>,
        pub posts: Mutex<BTreeMap<String, (String, String, usize)>>, // id -> (circle, text, media bytes)
        pub sent: Mutex<Vec<String>>,                                // every authoring call, by id (what left the machine)
        pub ready: std::sync::atomic::AtomicBool,
        pub refuse: Mutex<Option<PostError>>,
        pub delay_ms: u64,
    }

    impl FakePoster {
        pub fn new() -> Arc<Self> {
            Arc::new(Self {
                circles: vec![
                    Circle { id: "default".into(), name: "Family".into(), members: 5 },
                    Circle { id: "c-7f3a".into(), name: "Shop regulars".into(), members: 41 },
                ],
                posts: Mutex::new(BTreeMap::new()),
                sent: Mutex::new(Vec::new()),
                ready: std::sync::atomic::AtomicBool::new(true),
                refuse: Mutex::new(None),
                delay_ms: 0,
            })
        }
        pub fn id(circle: &str, ts: u64) -> String {
            format!("m-{circle}-{ts}")
        }
        pub fn count(&self) -> usize {
            self.posts.lock().unwrap().len()
        }
        pub fn sent_count(&self) -> usize {
            self.sent.lock().unwrap().len()
        }
        /// The engine lost its unpersisted state (a crash before the flush).
        pub fn forget_unpersisted(&self, id: &str) {
            self.posts.lock().unwrap().remove(id);
        }
    }

    impl Poster for FakePoster {
        fn ready(&self) -> bool {
            self.ready.load(std::sync::atomic::Ordering::SeqCst)
        }
        fn circles(&self) -> Vec<Circle> {
            self.circles.clone()
        }
        fn author(&self, circle: &str, text: &str, attach: Option<&Attach>, ts: u64) -> Result<String, PostError> {
            if let Some(e) = self.refuse.lock().unwrap().take() {
                return Err(e);
            }
            if self.delay_ms > 0 {
                std::thread::sleep(std::time::Duration::from_millis(self.delay_ms));
            }
            let id = Self::id(circle, ts);
            self.sent.lock().unwrap().push(id.clone());
            self.posts.lock().unwrap().insert(id.clone(), (circle.into(), text.into(), attach.map_or(0, |a| a.bytes.len())));
            Ok(id)
        }
        fn find(&self, circle: &str, ts: u64) -> Option<String> {
            let id = Self::id(circle, ts);
            self.posts.lock().unwrap().contains_key(&id).then_some(id)
        }
        fn flush(&self) {}
        fn device_name(&self) -> String {
            "Test agent".into()
        }
        fn account(&self) -> String {
            "ab12cd34".into()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::FakePoster;
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("haven-agent-s-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn journal(path: &std::path::Path, secs: Arc<AtomicU64>) -> Arc<Journal> {
        Arc::new(Journal::open(path, Box::new(move || { let s = secs.load(Ordering::SeqCst); (s, s * 1000) })).unwrap())
    }

    fn setup(tag: &str) -> (Service<FakePoster>, Arc<FakePoster>, std::path::PathBuf, Arc<AtomicU64>) {
        let d = dir(tag);
        let secs = Arc::new(AtomicU64::new(1_800_000_000));
        let poster = FakePoster::new();
        let svc = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs.clone()));
        (svc, poster, d, secs)
    }

    #[tokio::test]
    async fn a_new_key_posts_once_and_a_repeat_returns_the_first_result_without_posting() {
        let (svc, poster, _d, _) = setup("repeat");
        let a = svc.post("shoutfetti-1-1", "default", "Fresh bread today!".into(), None).await.unwrap();
        assert!(a.created);
        let b = svc.post("shoutfetti-1-1", "default", "Fresh bread today!".into(), None).await.unwrap();
        assert_eq!(b, Posted { id: a.id.clone(), created: false });
        let c = svc.post("shoutfetti-1-1", "default", "Fresh bread today!".into(), None).await.unwrap();
        assert_eq!(c.id, a.id);
        assert_eq!(poster.count(), 1);
        assert_eq!(poster.sent_count(), 1, "authored exactly once, not just deduplicated afterwards");
    }

    #[tokio::test]
    async fn the_answer_was_lost_and_the_client_asks_again() {
        // The first request authored and recorded, then its response never arrived. The retry is the
        // same call; nothing about the server can tell, which is the point.
        let (svc, poster, _d, _) = setup("lost");
        let _lost = svc.post("k-lost", "c-7f3a", "Hello".into(), None).await.unwrap();
        let retry = svc.post("k-lost", "c-7f3a", "Hello".into(), None).await.unwrap();
        assert!(!retry.created);
        assert_eq!(poster.sent_count(), 1);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn many_identical_requests_racing_make_exactly_one_post() {
        let (svc, poster, _d, _) = {
            let (_, _, d, secs) = setup("race");
            let mut p = FakePoster::new();
            Arc::get_mut(&mut p).unwrap().delay_ms = 30; // widen the window
            let svc = Service::new(p.clone(), journal(&d.join("race.jsonl"), secs.clone()));
            (svc, p, d, secs)
        };
        let svc = Arc::new(svc);
        let mut tasks = Vec::new();
        for _ in 0..16 {
            let svc = svc.clone();
            tasks.push(tokio::spawn(async move { svc.post("k-race", "default", "Once".into(), None).await.unwrap() }));
        }
        let results: Vec<Posted> = futures_collect(tasks).await;
        assert_eq!(results.iter().filter(|r| r.created).count(), 1, "one winner");
        assert!(results.iter().all(|r| r.id == results[0].id), "everyone gets the same id");
        assert_eq!(poster.sent_count(), 1);
        assert_eq!(poster.count(), 1);
    }

    async fn futures_collect(tasks: Vec<tokio::task::JoinHandle<Posted>>) -> Vec<Posted> {
        let mut out = Vec::new();
        for t in tasks {
            out.push(t.await.unwrap());
        }
        out
    }

    #[tokio::test]
    async fn a_restart_remembers_the_key() {
        let (svc, poster, d, secs) = setup("restart");
        let first = svc.post("k-r", "default", "Hi".into(), None).await.unwrap();
        drop(svc);
        let svc = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs));
        let again = svc.post("k-r", "default", "Hi".into(), None).await.unwrap();
        assert_eq!(again, Posted { id: first.id, created: false });
        assert_eq!(poster.sent_count(), 1);
    }

    #[tokio::test]
    async fn a_crash_after_the_intent_but_before_authoring_still_posts_exactly_once_at_the_recorded_time() {
        let (svc, poster, d, secs) = setup("crash-before");
        // What the dying process managed: the durable intent. It never authored.
        let fp = fingerprint("default", "Hi", None);
        let ts = svc.journal.begin("k-c1", "default", &fp).unwrap();
        drop(svc);
        let svc = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs));
        assert_eq!(svc.recover(), 0, "nothing to find, so it waits for the client");
        let r = svc.post("k-c1", "default", "Hi".into(), None).await.unwrap();
        assert_eq!(r.id, FakePoster::id("default", ts), "authored at the journalled time");
        assert_eq!(poster.count(), 1);
        let r2 = svc.post("k-c1", "default", "Hi".into(), None).await.unwrap();
        assert!(!r2.created);
        assert_eq!(poster.sent_count(), 1);
    }

    #[tokio::test]
    async fn a_crash_after_authoring_but_before_the_record_does_not_post_again() {
        let (svc, poster, d, secs) = setup("crash-after");
        let fp = fingerprint("default", "Hi", None);
        let ts = svc.journal.begin("k-c2", "default", &fp).unwrap();
        poster.author("default", "Hi", None, ts).unwrap(); // authored and persisted, then the process died before `done`
        drop(svc);
        let svc = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs));
        assert_eq!(svc.recover(), 1, "startup finds the post and records it");
        let r = svc.post("k-c2", "default", "Hi".into(), None).await.unwrap();
        assert!(!r.created);
        assert_eq!(poster.sent_count(), 1, "no second authoring at all");
        assert_eq!(poster.count(), 1);
    }

    #[tokio::test]
    async fn a_crash_after_sending_but_before_the_engine_saved_it_cannot_show_two_posts() {
        // The worst window: the post left the machine, the engine lost it, the record says only "pending".
        // The retry authors again, at the same ts, so it is the same id: one item for every reader.
        let (svc, poster, d, secs) = setup("crash-lost");
        let fp = fingerprint("default", "Hi", None);
        let ts = svc.journal.begin("k-c3", "default", &fp).unwrap();
        let id = poster.author("default", "Hi", None, ts).unwrap();
        poster.forget_unpersisted(&id);
        drop(svc);
        let svc = Service::new(poster.clone(), journal(&d.join("idem.jsonl"), secs));
        let r = svc.post("k-c3", "default", "Hi".into(), None).await.unwrap();
        assert_eq!(r.id, id);
        assert_eq!(poster.count(), 1, "one distinct post");
        let ids: std::collections::BTreeSet<_> = poster.sent.lock().unwrap().iter().cloned().collect();
        assert_eq!(ids.len(), 1, "every send carried the same id");
    }

    #[tokio::test]
    async fn two_keys_never_share_a_timestamp() {
        let (svc, poster, _d, _) = setup("ts");
        let a = svc.post("k-a", "default", "Same words".into(), None).await.unwrap();
        let b = svc.post("k-b", "default", "Same words".into(), None).await.unwrap();
        assert_ne!(a.id, b.id);
        assert_eq!(poster.count(), 2);
    }

    #[tokio::test]
    async fn a_key_reused_for_something_else_is_refused_not_answered_with_the_wrong_post() {
        let (svc, poster, _d, _) = setup("reuse");
        svc.post("k", "default", "One".into(), None).await.unwrap();
        let e = svc.post("k", "default", "Two".into(), None).await.unwrap_err();
        assert_eq!((e.status, e.code), (422, "key_reused"));
        let e = svc.post("k", "c-7f3a", "One".into(), None).await.unwrap_err();
        assert_eq!(e.code, "key_reused");
        assert_eq!(poster.count(), 1);
    }

    #[tokio::test]
    async fn refusals_map_to_the_contract_and_leave_the_key_usable() {
        let (svc, poster, _d, _) = setup("errors");
        assert_eq!(svc.post("k1", "nope", "x".into(), None).await.unwrap_err().code, "no_circle");
        *poster.refuse.lock().unwrap() = Some(PostError::NotMember);
        let e = svc.post("k2", "default", "x".into(), None).await.unwrap_err();
        assert_eq!((e.status, e.code), (409, "not_member"));
        // The refused key was aborted: the same key now posts.
        assert!(svc.post("k2", "default", "x".into(), None).await.unwrap().created);
        poster.ready.store(false, Ordering::SeqCst);
        let e = svc.post("k3", "default", "x".into(), None).await.unwrap_err();
        assert_eq!((e.status, e.code, e.retry_after), (503, "offline", Some(60)));
        assert_eq!(poster.count(), 1);
        assert_eq!(svc.post("", "default", "x".into(), None).await.unwrap_err().code, "key");
        assert_eq!(svc.post("has space", "default", "x".into(), None).await.unwrap_err().code, "key");
    }

    #[tokio::test]
    async fn a_journal_that_cannot_be_written_means_no_post_at_all() {
        let (svc, poster, _d, _) = setup("jfail");
        svc.journal.fail_writes.store(true, Ordering::SeqCst);
        let e = svc.post("kj", "default", "x".into(), None).await.unwrap_err();
        assert_eq!(e.status, 500);
        assert_eq!(poster.sent_count(), 0, "no durable intent, no authoring");
    }

    #[tokio::test]
    async fn a_record_that_fails_after_authoring_is_settled_by_the_retry_without_a_second_post() {
        let (svc, poster, _d, _) = setup("jdone");
        // Let `begin` through, then fail `done`: authored, but not recorded, and the answer is an error.
        let fp = fingerprint("default", "x", None);
        let ts = svc.journal.begin("kd", "default", &fp).unwrap();
        poster.author("default", "x", None, ts).unwrap();
        svc.journal.fail_writes.store(true, Ordering::SeqCst);
        assert_eq!(svc.post("kd", "default", "x".into(), None).await.unwrap_err().status, 500);
        svc.journal.fail_writes.store(false, Ordering::SeqCst);
        let r = svc.post("kd", "default", "x".into(), None).await.unwrap();
        assert_eq!((r.id, r.created), (FakePoster::id("default", ts), false));
        assert_eq!(poster.sent_count(), 1);
    }

    #[test]
    fn upload_checks() {
        assert_eq!(Service::<FakePoster>::prepare("  ".into(), None).unwrap_err().code, "empty");
        assert_eq!(Service::<FakePoster>::prepare("x".repeat(MAX_TEXT_CHARS + 1), None).unwrap_err().status, 413);
        assert_eq!(Service::<FakePoster>::prepare("x".into(), Some(("image/gif".into(), vec![1]))).unwrap_err().code, "bad_media");
        let img = image::RgbImage::from_pixel(4, 4, image::Rgb([1, 2, 3]));
        let mut png = Vec::new();
        image::DynamicImage::ImageRgb8(img).write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png).unwrap();
        assert!(Service::<FakePoster>::prepare("".into(), Some(("image/png".into(), png))).is_ok(), "a picture alone is a post");
        assert_eq!(Service::<FakePoster>::prepare("x".into(), Some(("image/png".into(), vec![1, 2, 3]))).unwrap_err().code, "bad_media");
    }
}
