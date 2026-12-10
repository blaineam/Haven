//! qa-cmd v2 driver — the desktop leg of the cross-platform QA contract — **DEBUG BUILDS ONLY**.
//!
//! docs/QA.md ("qa-cmd v2") is the spec; `Scripts/qa-e2e-full.mjs` is the consumer. A DEBUG build
//! watches `<data-dir>/qa-cmd.json` (1.5s poll, deleted after ONE consume — same one-shot contract
//! as the iOS/Android pollers) and executes the op through the SAME engine methods the Tauri UI
//! commands call, so a driven action is indistinguishable from a clicked one. Every op — and a bare
//! `{"op":"dump"}` — refreshes `<data-dir>/qa-dump.json` (`device: "desktop"`). Ops also model a
//! user ACTIVELY using the app: every recognized op resets the adaptive sync cadence, and mutating
//! ops nudge an immediate mailbox poll — but `dump` never does (`Engine::qa_mark_user_active`).
//!
//! Media staging: `photo_path` / `video_path` / `file_path` are ABSOLUTE file paths (the harness
//! stages fixtures into the data dir). `HAVEN_QA_SEED_FILE` identity adoption already lives in
//! `store.rs` / `lib.rs` — it is deliberately not duplicated here.
//!
//! Like `demo.rs`, this must never exist in a release binary: the module is declared under
//! `#[cfg(debug_assertions)]` in lib.rs, and the guard below fails the build if that ever changes.
//! (`HAVEN_QA_DRIVER=1` can therefore only ever force the watcher on where it already exists —
//! a release build has no driver to enable.)

#[cfg(not(debug_assertions))]
compile_error!("qa.rs must never be compiled into a release build (see the module docs)");

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use haven_ffi::{FeedItemFfi, TrackRefFfi};
use serde_json::{json, Value};

use crate::engine::{Engine, DEFAULT_CIRCLE};

/// How many dumps this process has successfully written. Surfaced in the dump itself so the
/// orchestrator can tell a FROZEN file apart from a leg that is merely slow: if the counter is not
/// advancing between polls, the driver is stuck or its writes are failing — which previously looked
/// exactly like "the content never arrived".
static DUMP_WRITES: AtomicU64 = AtomicU64::new(0);

/// 1×1 transparent PNG — the `media:"photo"` fallback when no `photo_path` is staged, so a driver
/// can still exercise the media lanes without a fixture (desktop has no canvas to draw one).
const QA_PNG: &[u8] = &[
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
    0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f,
    0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0x64,
    0x60, 0xf8, 0x5f, 0x0f, 0x00, 0x02, 0x87, 0x01, 0x80, 0xeb, 0x47, 0xba, 0x92, 0x00, 0x00,
    0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
];

/// The last op's outcome, surfaced as the dump's `last_op` so a harness can tell a REJECTED op
/// (`emoji_add` with a bad name or an oversize image) from one that was merely slow.
static LAST_OP: std::sync::Mutex<Vec<(String, (String, Option<String>))>> = std::sync::Mutex::new(Vec::new());

/// Keyed by the engine's data root: one engine per process in the app, many in parallel tests.
fn set_last_op(engine: &Arc<Engine>, op: &str, error: Option<String>) {
    let root = engine.data_root().to_string_lossy().to_string();
    let mut g = LAST_OP.lock().unwrap_or_else(|e| e.into_inner());
    match g.iter_mut().find(|(r, _)| *r == root) {
        Some(slot) => slot.1 = (op.to_string(), error),
        None => g.push((root, (op.to_string(), error))),
    }
}

fn last_op_json(engine: &Arc<Engine>) -> Value {
    let root = engine.data_root().to_string_lossy().to_string();
    let g = LAST_OP.lock().unwrap_or_else(|e| e.into_inner());
    match g.iter().find(|(r, _)| *r == root) {
        Some((_, (op, error))) => json!({ "op": op, "error": error }),
        None => Value::Null,
    }
}

/// `image_b64` of an op, decoded; `Err` is a message for `last_op.error`.
fn image_bytes(cmd: &Value) -> Result<Vec<u8>, String> {
    use base64::Engine as _;
    let b = field(cmd, "image_b64");
    if b.is_empty() {
        return Err("image_b64 missing".into());
    }
    base64::engine::general_purpose::STANDARD.decode(b).map_err(|e| format!("bad image_b64: {e}"))
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// Start the drop-file watcher (mirrors the iOS 1.5s DEBUG poller). An initial dump is written
/// immediately so the orchestrator's first read never races the first op.
pub fn start(engine: Arc<Engine>) {
    std::thread::Builder::new()
        .name("qa-driver".into())
        .spawn(move || {
            let cmd_path = engine.data_root().join("qa-cmd.json");
            write_dump(&engine);
            let mut last_dump = Instant::now();
            loop {
                std::thread::sleep(Duration::from_millis(1500));
                let data = match std::fs::read(&cmd_path) {
                    Ok(d) => {
                        let _ = std::fs::remove_file(&cmd_path); // one-shot: consume before acting
                        d
                    }
                    Err(_) => Vec::new(), // no command pending — the common case
                };
                if !data.is_empty() {
                    match serde_json::from_slice::<Value>(&data) {
                        Ok(cmd) => {
                            let t0 = Instant::now();
                            apply(&engine, &cmd);
                            let op_ms = t0.elapsed().as_millis();
                            let dump = write_dump(&engine); // every op refreshes the dump (spec)
                            last_dump = Instant::now();
                            // A dump that takes longer than the orchestrator's poll interval makes
                            // this leg look slow-or-dead no matter how healthy the engine is, and it
                            // is invisible without a number — and without the PHASE it went into
                            // ("dump took 16 s" says nothing about which engine read parked; the
                            // feed behind a self-sync apply and a slow disk are opposite fixes).
                            let ms = op_ms + dump.total_ms;
                            if ms > 2_000 {
                                log::warn!("qa-cmd: op '{}' took {op_ms} ms + dump {} ms ({}) — slower than the orchestrator polls",
                                           field(&cmd, "op"), dump.total_ms, dump.phases());
                            }
                        }
                        Err(e) => log::warn!("qa-cmd: invalid JSON ({} B): {e}", data.len()),
                    }
                    continue;
                }
                // HEARTBEAT. The dump must never be able to freeze just because a command went
                // missing — and commands DO go missing: the orchestrator's writeFileSync truncates
                // before it writes, so a read landing in that window returns an empty file which is
                // then consumed and dropped. Previously that silently skipped the refresh. Refreshing
                // on a timer decouples the orchestrator's view of this leg from command delivery
                // entirely, so a lost command costs one interval instead of the whole step.
                if last_dump.elapsed() >= Duration::from_secs(5) {
                    let dump = write_dump(&engine);
                    last_dump = Instant::now();
                    // Timed like an op's dump. A heartbeat that parks for 19 s parks the NEXT command
                    // behind it too (the driver is one thread) — the e2e photo post that "took 36 s"
                    // spent 19 of them here, unreported, before the op was even read.
                    if dump.total_ms > 2_000 {
                        log::warn!("qa-dump: heartbeat dump took {} ms ({}) — slower than the orchestrator polls",
                                   dump.total_ms, dump.phases());
                    }
                }
            }
        })
        .expect("spawn qa-driver thread");
}

/// String field accessor: absent / non-string / empty all read as "".
fn field(cmd: &Value, key: &str) -> String {
    cmd.get(key).and_then(Value::as_str).unwrap_or("").trim().to_string()
}

/// The circle a content op (post/story/file/music_post) authors into: an explicit KNOWN
/// `circle_id` wins; missing or unknown keeps current behavior — the default circle, desktop's
/// stand-in for the UI's "active" circle (iOS/Android fall back to their real active circle).
fn content_circle(engine: &Arc<Engine>, cmd: &Value) -> String {
    let cid = field(cmd, "circle_id");
    if cid.is_empty() || cid == DEFAULT_CIRCLE {
        return DEFAULT_CIRCLE.to_string();
    }
    if engine.feed_circles().iter().any(|c| c.id == cid) {
        cid
    } else {
        log::warn!("qa-cmd: unknown circle_id {} — authoring into the default circle", &cid[..cid.len().min(24)]);
        DEFAULT_CIRCLE.to_string()
    }
}

/// Execute one v2 op through the engine (the same methods `commands.rs` routes UI clicks to).
fn apply(engine: &Arc<Engine>, cmd: &Value) {
    let op = field(cmd, "op");
    set_last_op(engine, &op, None);
    match op.as_str() {
        // QA: force the link constraint so the satellite path can be exercised without a satellite.
        // Desktop has no path monitor at all (docs/PREVIEW-TIER-DESIGN.md §2), so this is also the
        // only way to put it into the Low/Ultra profiles from a test.
        // QA: approve every pending connection request. Same reason as the mobile drivers — an
        // automated fleet cannot depend on somebody clicking Approve, and without this the desktop
        // leg stalls on an un-approvable request from the stub.
        "approve_connections" => {
            for req in engine.pending() {
                engine.approve(req.id_hex.clone());
            }
        }
        "link_constraint" => {
            let level = cmd.get("level").and_then(|v| v.as_str()).unwrap_or("normal");
            engine.set_low_data_level(match level {
                "ultra" => "ultra",
                "low" => "low",
                _ => "normal",
            });
        }
        "post" => {
            let circle = content_circle(engine, cmd);
            let refs = stage_media(engine, &circle, cmd);
            engine.post(circle, field(cmd, "body"), refs, None, false, None);
        }
        // ── custom emoji / GIFs (docs/GIFS-AND-CUSTOM-EMOJI.md "Soren QA coverage") ──────────────
        // Every op below goes through the SAME engine methods the UI's commands call: sniffing, the
        // size caps, sealing and the `:name:` rewrite are never bypassed. A rejection is reported in
        // the dump's `last_op.error`, and changes nothing.
        "emoji_add" => {
            let circle = content_circle(engine, cmd);
            match image_bytes(cmd).and_then(|b| engine.emoji_add_image(circle, field(cmd, "name"), b)) {
                Ok(()) => {}
                Err(e) => {
                    log::warn!("qa-cmd emoji_add refused: {e}");
                    set_last_op(engine, &op, Some(e));
                }
            }
        }
        "emoji_remove" => {
            engine.remove_emoji(content_circle(engine, cmd), field(cmd, "name"));
        }
        "gif_react" => {
            let target = field(cmd, "target_id");
            match (find_circle_of(engine, &target), image_bytes(cmd)) {
                (Some(cid), Ok(b)) => {
                    if let Err(e) = engine.gif_react(cid, target, b) {
                        set_last_op(engine, &op, Some(e));
                    }
                }
                (None, _) => set_last_op(engine, &op, Some("no circle holds target_id".into())),
                (_, Err(e)) => set_last_op(engine, &op, Some(e)),
            }
        }
        "gif_post" => {
            let circle = content_circle(engine, cmd);
            match image_bytes(cmd).and_then(|b| engine.stage_gif(&circle, &b, 16 * 1024 * 1024)) {
                Ok((r, ..)) => engine.post(circle, field(cmd, "body"), vec![r], None, false, None),
                Err(e) => {
                    log::warn!("qa-cmd gif_post refused: {e}");
                    set_last_op(engine, &op, Some(e));
                }
            }
        }
        "motion" => engine.set_motion_mode(&field(cmd, "mode")),
        // Fetch every adopted relay's emoji packs NOW (bypass the 15-minute poll) — the same call
        // the picker makes. The driver thread is synchronous, so it blocks on the engine's runtime.
        "relay_emoji_refresh" => {
            let e = engine.clone();
            haven_client::rt::block_on(async move {
                e.relay_emoji_refresh(true).await;
            });
        }
        // Adopt a relay the way Settings ▸ Relays ▸ paste does (the owner typed it: their relay, their
        // network), so an owner-added loopback/LAN relay gets its http door. Mirrors Android's
        // `add_relay`; without it the e2e `relay emoji` step could never give the desktop R_A.
        "add_relay" => {
            let raw = match cmd.get("relay") {
                Some(v) if v.is_object() => v.to_string(),
                _ => field(cmd, "relay"),
            };
            if raw.trim().is_empty() {
                log::warn!("qa-cmd add_relay: no relay");
            } else {
                let e = engine.clone();
                haven_client::rt::block_on(async move { e.adopt_relay(raw).await });
            }
        }
        "story" => {
            // UI stories live in the default circle; an explicit circle_id overrides (spec).
            let circle = content_circle(engine, cmd);
            let caption = {
                let c = field(cmd, "caption");
                if c.is_empty() { field(cmd, "body") } else { c }
            };
            let refs = stage_media(engine, &circle, cmd);
            engine.post_story(circle, caption, refs.into_iter().next(), None);
        }
        "dm" => {
            let to = field(cmd, "dm_to").to_lowercase();
            if to.len() != 64 {
                log::warn!("qa-cmd dm: dm_to is not a 64-hex account id");
                return;
            }
            let name = engine
                .contacts()
                .into_iter()
                .find(|c| c.id_hex.eq_ignore_ascii_case(&to))
                .map(|c| c.name)
                .unwrap_or_else(|| "Friend".into());
            let cid = engine.start_dm(to, name);
            let refs = stage_media(engine, &cid, cmd);
            engine.send_dm(cid, field(cmd, "body"), refs, None, None);
        }
        "react" => {
            let target = field(cmd, "target_id");
            let emoji = {
                let e = field(cmd, "emoji");
                if e.is_empty() { "❤️".to_string() } else { e }
            };
            match find_circle_of(engine, &target) {
                Some(cid) => engine.react(cid, target, emoji),
                None => log::warn!("qa-cmd react: no circle holds target {}", &target[..target.len().min(12)]),
            }
        }
        "comment" => {
            let target = field(cmd, "target_id");
            match find_circle_of(engine, &target) {
                Some(cid) => engine.comment(cid, target, field(cmd, "body")),
                None => log::warn!("qa-cmd comment: no circle holds target {}", &target[..target.len().min(12)]),
            }
        }
        "profile" => {
            let mut p = engine.get_profile();
            let name = field(cmd, "name");
            if !name.is_empty() {
                p.name = name;
            }
            engine.set_profile(p);
        }
        "circle_create" => {
            engine.create_circle(field(cmd, "name"));
        }
        "circle_invite" => {
            // No default-circle fallback here: silently inviting into `default` would leak the
            // personal circle, so a missing circle_id is a refused op, not a guess.
            let cid = field(cmd, "circle_id");
            let to = field(cmd, "dm_to").to_lowercase();
            if cid.is_empty() || to.len() != 64 {
                log::warn!("qa-cmd circle_invite: needs circle_id + 64-hex dm_to");
                return;
            }
            engine.add_to_circle(cid, to);
        }
        "file" => {
            let circle = content_circle(engine, cmd);
            let path = field(cmd, "file_path");
            match std::fs::read(&path) {
                Ok(bytes) => {
                    let r = engine.add_local_file(&circle, &bytes);
                    engine.post(circle, field(cmd, "body"), vec![r], None, false, None);
                }
                Err(e) => log::warn!("qa-cmd file: {path}: {e}"),
            }
        }
        "music_post" => {
            let m = cmd.get("music").cloned().unwrap_or(Value::Null);
            let g = |k: &str| m.get(k).and_then(Value::as_str).unwrap_or("").to_string();
            let track = TrackRefFfi {
                catalog_id: {
                    let c = g("catalog_id");
                    if c.is_empty() { "qa".to_string() } else { c }
                },
                title: g("title"),
                artist: g("artist"),
                artwork_url: g("artwork_url"),
                duration_ms: m.get("duration_ms").and_then(Value::as_u64).unwrap_or(0),
            };
            engine.post(content_circle(engine, cmd), field(cmd, "body"), vec![], Some(track), false, None);
        }
        // Settings ▸ Devices ▸ "Load history from your relays", headless (dump `relay_history`).
        "relay_history_resync" => {
            if cmd.get("reset_journal").and_then(Value::as_bool).unwrap_or(false) {
                engine.relay_history_reset_journal();
            }
            engine.relay_history_start();
        }
        "relay_history_cancel" => engine.relay_history_cancel(),
        "mark_read" => {
            let cid = field(cmd, "circle_id");
            if cid.is_empty() {
                for (cid, ..) in engine.dm_threads() {
                    engine.mark_dm_read(cid);
                }
                engine.mark_activity_seen();
            } else {
                engine.mark_dm_read(cid);
            }
        }
        // Drive the WEBVIEW deterministically — calls live in JS on desktop (WebRTC in the page),
        // so engine-side ops can't answer or place one. The webview listens for `haven:qa-ui` and
        // routes: call_start (dm_to = account hex), call_accept, call_end, call_minimize,
        // call_expand. This is what lets E2E cover the desktop leg JOINING a call instead of only
        // observing one, and drives the call-screen states for visual QA.
        "ui" => {
            engine.qa_ui(field(cmd, "action"), field(cmd, "dm_to"));
        }
        "dump" => {} // the refresh after `apply` is the whole op
        other => {
            log::warn!("qa-cmd: unknown op {other:?}");
            return; // not a user action — leave the sync cadence untouched
        }
    }
    // Every recognized op models a user actively using the app; `dump` is the one non-mutating
    // op — it marks activity but must NOT force a poll (see `Engine::qa_mark_user_active`).
    engine.qa_mark_user_active(op != "dump");
}

/// Stage the cmd's photo/video attachments (absolute paths, staged into the data dir by the
/// harness) into the sealed local store via the SAME file→file seal the drop path uses; returns
/// the refs to post. `media:"photo"` with no path falls back to the built-in PNG; synthetic video
/// is not supported here (no encoder) — pass `video_path`.
fn stage_media(engine: &Arc<Engine>, circle_id: &str, cmd: &Value) -> Vec<String> {
    let kind = field(cmd, "media").to_lowercase();
    let photo = field(cmd, "photo_path");
    let video = field(cmd, "video_path");
    let mut refs = Vec::new();
    if !photo.is_empty() {
        match engine.add_local_media_file(circle_id, &photo, false) {
            Some(r) => refs.push(r),
            None => log::warn!("qa-cmd: photo_path stage failed: {photo}"),
        }
    } else if kind == "photo" {
        refs.push(engine.add_local_media(circle_id, QA_PNG, false));
    }
    if !video.is_empty() {
        match engine.add_local_media_file(circle_id, &video, true) {
            Some(r) => refs.push(r),
            None => log::warn!("qa-cmd: video_path stage failed: {video}"),
        }
    } else if kind == "video" {
        log::warn!("qa-cmd: synthetic video unsupported on desktop — stage a video_path");
    }
    refs
}

/// Which circle holds event `target` — v2 cmds carry only the event id, while the engine's
/// react/comment need the circle. Posts first (the common case), then DM threads.
fn find_circle_of(engine: &Arc<Engine>, target: &str) -> Option<String> {
    if target.is_empty() {
        return None;
    }
    for c in engine.feed_circles() {
        if engine.feed(&c.id).iter().any(|i| i.id == target) {
            return Some(c.id);
        }
    }
    for (cid, ..) in engine.dm_threads() {
        if engine.messages(&cid).iter().any(|i| i.id == target) {
            return Some(cid);
        }
    }
    None
}

/// The other account in a 1:1 `dm:<a>-<b>` id; group DMs key by the whole circle id (the
/// orchestrator flattens the map, so any stable key works there).
fn dm_peer(circle_id: &str, me: &str) -> String {
    let parts: Vec<&str> = circle_id.trim_start_matches("dm:").split('-').collect();
    if parts.len() == 2 {
        if let Some(p) = parts.iter().find(|p| !p.eq_ignore_ascii_case(me)) {
            return (*p).to_string();
        }
    }
    circle_id.to_string()
}

/// Fetchable blobs only — `thumb:`/`poster:`-style synthetic markers aren't bytes and must not
/// be able to fail the orchestrator's media-blob gate (Android `realRefs` / Apple FeedView dump
/// parity: both reduce `media_refs` AND `media_present` to the real refs).
/// `preview:<content>:<companion>` / `thumb:` / `poster:` / `orig:` -> the companion ref it names.
fn parse_marker_companion(marker: &str) -> Option<String> {
    for scheme in ["preview:", "thumb:", "poster:", "orig:"] {
        if let Some(rest) = marker.strip_prefix(scheme) {
            let colon = rest.rfind(':')?;
            let companion = &rest[colon + 1..];
            if !companion.is_empty() {
                return Some(companion.to_string());
            }
        }
    }
    None
}

fn real_refs(media: &[String]) -> Vec<String> {
    media.iter().filter(|r| !crate::localmedia::LocalMedia::is_synthetic(r)).cloned().collect()
}

/// One dump's `media_present` answers, memoised: the same ref shows up as a post's media, a
/// comment's, a marker's companion and again in a DM, and each answer is a filesystem stat.
struct PresentCache<'a> {
    engine: &'a Arc<Engine>,
    seen: std::collections::HashMap<String, bool>,
}

impl<'a> PresentCache<'a> {
    fn new(engine: &'a Arc<Engine>) -> Self {
        Self { engine, seen: std::collections::HashMap::new() }
    }
    fn has(&mut self, reference: &str) -> bool {
        if let Some(&v) = self.seen.get(reference) {
            return v;
        }
        let v = self.engine.media_present(reference);
        self.seen.insert(reference.to_string(), v);
        v
    }
}

fn item_json(present: &mut PresentCache<'_>, circle_id: &str, it: &FeedItemFfi) -> Value {
    let mut reactions = serde_json::Map::new();
    for r in &it.reactions {
        reactions.insert(r.emoji.clone(), json!(r.count));
    }
    let real = real_refs(&it.media);
    let media_present: Vec<bool> = real.iter().map(|r| present.has(r)).collect();
    let mut companions_present = serde_json::Map::new();
    for m in &it.media {
        if let Some(companion) = parse_marker_companion(m) {
            let here = present.has(&companion);
            companions_present.insert(companion, Value::from(here));
        }
    }
    json!({
        "id": it.id,
        "body": it.body,
        "circle": circle_id,
        "story": it.story,
        "caption": if it.story { Value::from(it.body.clone()) } else { Value::Null },
        "media_present": media_present,
        "media_refs": real,
        // Companion MARKERS and whether the blobs they name are here.
        //
        // real_refs() drops synthetic refs and a post never lists the bare companion ref, so without
        // these a preview is invisible to QA on this leg even when it has arrived — the satellite
        // assertions could not pass against desktop no matter what the product did. Apple parity
        // (FeedView qaWriteDump).
        "media_markers": it.media.iter()
            .filter(|r| crate::localmedia::LocalMedia::is_synthetic(r))
            .cloned().collect::<Vec<String>>(),
        "companions_present": companions_present,
        "reactions": reactions,
        "comments": it.comments.iter().map(|c| json!({ "id": c.id, "body": c.body })).collect::<Vec<Value>>(),
    })
}

/// Where one dump's time went, in ms. Every phase is an engine read behind a lock except `write`, so
/// a slow dump names the lock it waited on: `feed` (feed circles + every post) and `dms` wait on the
/// engine state and prefs, `meta` (circles' members, profile, call facts) on prefs, `diag` (parked
/// envelopes + the tree chain) on the engine state, `write` is serialise + the atomic file swap.
pub struct DumpTiming {
    pub feed_ms: u128,
    pub dms_ms: u128,
    pub meta_ms: u128,
    pub diag_ms: u128,
    pub write_ms: u128,
    pub total_ms: u128,
}

impl DumpTiming {
    pub fn phases(&self) -> String {
        format!(
            "feed={}ms dms={}ms meta={}ms diag={}ms write={}ms",
            self.feed_ms, self.dms_ms, self.meta_ms, self.diag_ms, self.write_ms
        )
    }
}

/// Refresh `<data-dir>/qa-dump.json`: every circle's posts (stories included — the tray filter is
/// a UI concern), every DM thread keyed by peer, profile + circles. Written atomically (tmp +
/// rename) so the orchestrator can never read half a dump.
fn write_dump(engine: &Arc<Engine>) -> DumpTiming {
    let started = Instant::now();
    let root = engine.data_root();
    let me = engine.node_id_hex().to_lowercase();
    let mut present = PresentCache::new(engine);
    // One circle listing serves both the posts and the `circles` section below — it was fetched
    // twice, and each fetch is a prefs + engine read.
    let feed_circles = engine.feed_circles();
    let mut posts = Vec::new();
    for c in &feed_circles {
        for it in engine.feed(&c.id) {
            posts.push(item_json(&mut present, &c.id, &it));
        }
    }
    let feed_ms = started.elapsed().as_millis();
    let mut dms = serde_json::Map::new();
    for (cid, ..) in engine.dm_threads() {
        let msgs: Vec<Value> = engine
            .messages(&cid)
            .iter()
            .map(|m| {
                // Same real-refs reduction as posts (Apple/Android dump parity).
                let real = real_refs(&m.media);
                let media_present: Vec<bool> = real.iter().map(|r| present.has(r)).collect();
                json!({
                    "id": m.id,
                    "body": m.body,
                    "media_present": media_present,
                })
            })
            .collect();
        dms.insert(dm_peer(&cid, &me), Value::Array(msgs));
    }
    let dms_ms = started.elapsed().as_millis() - feed_ms;
    let circles: Vec<Value> = feed_circles
        .iter()
        .map(|c| json!({ "id": c.id, "name": c.name, "members": engine.circle_member_ids(&c.id) }))
        .collect();
    let profile_name = engine.get_profile().name;
    let call_engine = json!({
        "last_event": engine.qa_last_call_event(),
        "session": engine.qa_call_session(),
        "trail": engine.qa_call_trail(),
    });
    let call = match engine.qa_call_state() {
        Some((ringing, in_call)) => serde_json::json!({
            "ringing": ringing, "in_call": in_call,
            // WHICH session, and the last frame the engine handled ("recv:35" / "recv-unopenable:…"
            // / "none"). `in_call` alone cannot distinguish a leg that ignored a teardown from one
            // in a DIFFERENT session, or from one the frame never reached.
            "session": engine.qa_call_session(),
            "last_event": engine.qa_last_call_event(),
            "trail": engine.qa_call_trail(),
        }),
        None => serde_json::Value::Null,
    };
    let meta_ms = started.elapsed().as_millis() - feed_ms - dms_ms;
    let delivery = serde_json::from_str::<serde_json::Value>(&engine.diag_delivery_json())
        .unwrap_or(serde_json::Value::Null);
    let tree_chain = serde_json::from_str::<serde_json::Value>(&engine.debug_tree_chain_json())
        .unwrap_or(serde_json::Value::Null);
    let diag_ms = started.elapsed().as_millis() - feed_ms - dms_ms - meta_ms;
    let dump = json!({
        "device": "desktop",
        "account_hex": me,
        "ts_ms": now_ms(),
        "posts": posts,
        "dms": dms,
        "profile": { "name": profile_name },
        // null until the webview has reported — deliberately NOT a healthy-looking default.
        // ALWAYS present, webview or no webview: when the webview has never pushed (or died), these
        // are the only call facts left — and "engine received recv:35, webview reported nothing" vs
        // "engine received nothing" is precisely the fork that matters.
        "call_engine": call_engine,
        "call": call,
        // Relay-first media counters (e2e step `relayfirst`).
        "relay_first": crate::engine::qa_media::snapshot(),
        "relay_history": engine.relay_history_status(),
        "circles": circles,
        // Custom emoji + GIF state (circle sets, token resolution, chips, motion, last staged GIF).
        "emoji": engine.emoji_qa_section(),
        "last_op": last_op_json(engine),
        // What the engine is HOLDING BACK: parked (received-but-unopenable) envelopes per circle,
        // plus the rosters we know. A short feed alone cannot tell "never arrived" from "arrived and
        // could not be opened", and those have opposite fixes.
        "delivery": delivery,
        // Fork forensics: the stored commit chain per circle. Session-only state, so the dump is the
        // ONLY window into it — offline analysis of persisted files sees an empty chain.
        "tree_chain": tree_chain,
        // Liveness: strictly increasing while the driver is healthy. A stuck value means the file
        // is frozen, not that the fleet is quiet.
        "dump_seq": DUMP_WRITES.load(Ordering::Relaxed),
    });
    let tmp = root.join("qa-dump.json.tmp");
    // EVERY failure here is reported. All three steps used to be able to fail silently — a failed
    // `write` skipped the rename because it was wrapped in `if ... .is_ok()`, and the rename itself
    // was `let _ =`. The result was a dump file frozen at its last good write while the app went on
    // running perfectly: the orchestrator polls a stale file, every assertion against this leg reads
    // "never", and nothing anywhere says why. That cost a full QA run — desktop had the content
    // twelve minutes before the step it "failed" gave up.
    let before_write = started.elapsed().as_millis();
    match serde_json::to_vec(&dump) {
        Ok(bytes) => {
            let n = bytes.len();
            if let Err(e) = std::fs::write(&tmp, bytes) {
                log::warn!("qa-dump: write of {n} B to {} failed: {e} — dump is now STALE", tmp.display());
            } else if let Err(e) = std::fs::rename(&tmp, root.join("qa-dump.json")) {
                log::warn!("qa-dump: rename into place failed: {e} — dump is now STALE");
            } else {
                DUMP_WRITES.fetch_add(1, Ordering::Relaxed);
            }
        }
        Err(e) => log::warn!("qa-dump: serialize failed: {e} — dump is now STALE"),
    }
    let total_ms = started.elapsed().as_millis();
    DumpTiming {
        feed_ms,
        dms_ms,
        meta_ms,
        diag_ms,
        write_ms: total_ms - before_write,
        total_ms,
    }
}

#[cfg(test)]
#[path = "tests_qa.rs"]
mod cov_qa_tests;
