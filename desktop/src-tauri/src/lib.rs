//! Haven desktop — Tauri 2 GUI client plus a headless circle-relay mode, both built on the
//! shared Rust core (`haven_ffi`). The GUI is the WebView2 frontend in `../ui`; `--headless`
//! runs only the in-process relay/mailbox (the "invisible relay", like the Mac app).

// The platform-independent client layer lives in `core/haven-client` (shared with the browser
// build). Re-exported under the names these modules had here, so `crate::wire::…` still resolves.
#[allow(unused_imports)] // each is used by a subset of the modules below
pub(crate) use haven_client::{
    callwire, engine, localmedia, mediaholding, mediaresume, netgate, postgroups, preview, relayhealth, relayintro,
    relayparking, relayscope, reoptimize, roster, scheduled, secret, seenjournal, selfsync, selfsyncrot, store, wire,
};
#[cfg(test)]
pub(crate) use haven_client::covtest_util;
mod commands;
// Haven Plus (optional paid tier): offline license verify + local entitlement. Never on the wire.
pub mod license;
mod plus;
// The PII-free screenshot dataset. `cfg` — NOT a runtime check — so the seeder and every synthetic
// identity in it are absent from a release binary: no env var can reach code that isn't compiled.
#[cfg(debug_assertions)]
mod demo;
// The Instagram "Download your information" importer: archive parser, song suggester, runner.
// Apple parity — apple/HavenApp/Instagram{Archive,Importer,ImportView}.swift.
mod igencode;
mod igimport;
mod instagram;
// qa-cmd v2 driver (docs/QA.md) — same rule as demo: `cfg`, not a runtime check, so no release
// binary carries a file-drop remote control. See qa.rs for the contract.
#[cfg(debug_assertions)]
mod qa;
mod songsuggest;
#[cfg(test)]
mod tests_lib;

use std::sync::Arc;

use anyhow::{anyhow, Result};
use haven_ffi::Account;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{Emitter, Manager};

use crate::engine::Engine;

/// The web client this build carries (`web-client/dist`), if any: `HAVEN_WEB_APP_DIR` for a
/// development build, else the `web-client` directory among the app's bundled resources. A build
/// without one simply has no "Web access" switch.
fn load_web_client(app: &tauri::AppHandle) -> Option<haven_client::net::WebBundle> {
    let dir = std::env::var_os("HAVEN_WEB_APP_DIR")
        .map(std::path::PathBuf::from)
        .or_else(|| app.path().resource_dir().ok().map(|d| d.join("web-client")))?;
    if !dir.is_dir() {
        return None;
    }
    match haven_client::net::load_web_bundle(&dir) {
        Ok(b) => {
            log::info!("web client available ({} files, digest {})", b.len(), &b.digest()[..16]);
            Some(b)
        }
        Err(e) => {
            log::warn!("web client at {} not usable: {e}", dir.display());
            None
        }
    }
}

/// The engine's view of this application: UI events go to the webview, notifications to the OS.
struct TauriHost(tauri::AppHandle);

impl haven_client::host::Host for TauriHost {
    fn emit(&self, event: &str, payload: serde_json::Value) -> Result<(), String> {
        self.0.emit(event, payload).map_err(|e| e.to_string())
    }
    fn notify(&self, title: &str, body: &str) {
        use tauri_plugin_notification::NotificationExt;
        let _ = self.0.notification().builder().title(title).body(body).show();
    }
}
use crate::store::Paths;

/// Minimal stderr backend for the `log` facade. The crate logged through `log::info!`/`warn!`
/// everywhere but never installed a backend, so EVERY log line was silently dropped and
/// `RUST_LOG=debug` did nothing — which is what made the dead self-sync lane undebuggable
/// (tauri.log stayed empty no matter what failed). Zero new deps; QA harnesses capture stderr.
/// Honors `RUST_LOG` as a plain level word (error|warn|info|debug|trace), default `info`.
struct StderrLogger(log::LevelFilter);

impl log::Log for StderrLogger {
    fn enabled(&self, m: &log::Metadata) -> bool {
        m.level() <= self.0
    }
    fn log(&self, r: &log::Record) {
        if !self.enabled(r.metadata()) {
            return;
        }
        // Only OUR crate's records below Warn — dependency debug chatter stays out even at debug.
        let ours = r.target().starts_with("haven_desktop") || r.target().starts_with("haven_");
        if r.level() >= log::Level::Info && !ours {
            return;
        }
        let ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        eprintln!("[{ms} {:5} {}] {}", r.level(), r.target(), r.args());
    }
    fn flush(&self) {}
}

/// Install the stderr logger (idempotent — the second call's `set_boxed_logger` just errs).
fn init_logging() {
    let level = match std::env::var("RUST_LOG").unwrap_or_default().to_lowercase() {
        s if s.contains("trace") => log::LevelFilter::Trace,
        s if s.contains("debug") => log::LevelFilter::Debug,
        s if s.contains("error") => log::LevelFilter::Error,
        s if s.contains("warn") => log::LevelFilter::Warn,
        _ => log::LevelFilter::Info,
    };
    if log::set_boxed_logger(Box::new(StderrLogger(level))).is_ok() {
        log::set_max_level(level);
    }
}

/// `haven://…` URLs the OS has handed us that the frontend hasn't routed yet.
///
/// A queue rather than an event payload because a deep link is often what LAUNCHED Haven: it arrives
/// before the webview exists, and an event emitted then is dropped on the floor. The frontend drains
/// this at boot AND on the `haven:deep-link` ping, so either order works.
#[derive(Default)]
/// Non-poisoning: a panic while draining deep links would otherwise poison this permanently and
/// make every subsequent link open panic instead of working.
pub struct DeepLinks(pub parking_lot::Mutex<Vec<String>>);

/// Files the person handed Haven in THIS session: dropped onto the window, or chosen in the
/// archive picker. The commands that read a file by path (`read_media_file_b64`, `instagram_read`)
/// read only these, so the webview cannot name an arbitrary file on disk and have it read back.
/// Paths are stored canonicalized, so `..` and symlinks cannot reach outside a granted file.
#[derive(Default)]
pub struct GrantedPaths(pub parking_lot::Mutex<std::collections::HashSet<std::path::PathBuf>>);

impl GrantedPaths {
    /// Record a file the person chose. A path that does not resolve is ignored.
    pub fn grant(&self, p: &std::path::Path) {
        if let Ok(c) = std::fs::canonicalize(p) {
            self.0.lock().insert(c);
        }
    }

    /// The canonical form of `p`, if the person chose it this session.
    pub fn check(&self, p: &str) -> Result<std::path::PathBuf, String> {
        let c = std::fs::canonicalize(p).map_err(|e| format!("{p}: {e}"))?;
        if self.0.lock().contains(&c) {
            Ok(c)
        } else {
            Err("this file was not chosen in Haven".into())
        }
    }
}

/// When matrix QA injects a seed, force THAT account (not the prior active roster entry).
/// Uses a dedicated `qa-matrix` data dir so we never clobber the user's daily-driver identity state.
/// Minimal percent-decoding for the two path segments — refs can contain ':' (legacy `v:`/`a:`).
#[cfg(test)]
fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn force_qa_seed_identity() -> Result<Option<([u8; 32], Paths)>> {
    let Some(seed) = store::qa_seed_override()? else {
        return Ok(None);
    };
    let hex = Account::from_seed(seed.to_vec())
        .map_err(|e| anyhow!("QA seed derive node id: {e}"))?
        .node_id_hex();
    // No keyring writes here: the harness's HAVEN_QA_SEED_FILE is the QA identity's
    // source of truth and is re-read on every launch. Persisting it would (a) wedge
    // headless QA forever on the macOS keychain-ACL prompt a re-signed dev binary
    // triggers, and (b) pollute the user's real keychain with throwaway QA seeds.
    let base = Paths::resolve()?;
    let mut ids = store::Identities::load(&base);
    // Keep the QA identity in the roster under a fixed dir so re-runs stay isolated from
    // the user's daily-driver identity at the legacy root.
    if ids.find(&hex).is_none() {
        ids.items.push(store::IdentityEntry {
            node_hex: hex.clone(),
            label: "QA linked".into(),
            dir: "qa-matrix".into(),
        });
    } else if let Some(e) = ids.items.iter_mut().find(|i| i.node_hex.eq_ignore_ascii_case(&hex)) {
        // Ensure prior runs still land in qa-matrix (not the personal root).
        e.dir = "qa-matrix".into();
        e.label = "QA linked".into();
    }
    ids.active = hex.clone();
    ids.save(&base)?;
    let paths = Paths::resolve_for("qa-matrix")?;
    eprintln!(
        "qa-seed override active account={} dir=qa-matrix",
        &hex[..hex.len().min(12)]
    );
    Ok(Some((seed, paths)))
}

/// Resolve the active identity's seed + data dir, migrating a legacy single-identity install
/// into the roster on first run (the legacy identity keeps the existing flat data dir).
fn ensure_active_identity() -> Result<([u8; 32], Paths)> {
    if let Some(forced) = force_qa_seed_identity()? {
        return Ok(forced);
    }
    let base = Paths::resolve()?;
    let mut ids = store::Identities::load(&base);

    if ids.is_empty() {
        // First run (or pre-roster install): adopt the legacy seed, or mint a fresh identity.
        let seed = match store::load_seed()? {
            Some(s) => s,
            None => {
                let acct: Arc<Account> = Account::generate();
                let s: [u8; 32] = acct
                    .secret_seed()
                    .try_into()
                    .map_err(|_| anyhow!("generated seed is not 32 bytes"))?;
                store::save_seed(&s)?;
                s
            }
        };
        let hex = Account::from_seed(seed.to_vec())
            .map_err(|e| anyhow!("derive node id: {e}"))?
            .node_id_hex();
        store::save_identity_seed(&hex, &seed)?;
        ids.add(&hex, "Identity 1"); // first identity → legacy root, active
        ids.save(&base)?;
        return Ok((seed, Paths::resolve_for("")?));
    }

    let entry = ids
        .active_entry()
        .cloned()
        .ok_or_else(|| anyhow!("roster has no active identity"))?;
    let seed = match store::load_identity_seed(&entry.node_hex)? {
        Some(s) => s,
        None => store::load_seed()?.ok_or_else(|| anyhow!("active identity seed missing"))?,
    };
    // Keep the legacy `master-seed` mirrored to the active identity so the headless relay follows.
    let _ = store::save_seed(&seed);
    Ok((seed, Paths::resolve_for(&entry.dir)?))
}

/// How the GUI should boot the active identity: with an account seed (primary/legacy) or seedless
/// (seed-drop S4 — the identity holds only a granted public bundle + self-sync key, no master seed).
pub enum Startup {
    Seeded { seed: [u8; 32], paths: Paths },
    Seedless { paths: Paths },
}

/// GUI variant of `ensure_active_identity`: returns `None` on a truly fresh install (empty roster
/// + no legacy seed) instead of auto-minting. The GUI then shows a welcome screen and the user
/// explicitly creates or links an identity (which persists the seed/seedless state and relaunches
/// into the normal startup path). A legacy single-seed install is still migrated and counts as
/// existing. A seedless identity (no keyring seed, but a `seedless.json` marker) boots seedless.
fn active_identity_if_exists() -> Result<Option<Startup>> {
    // Matrix QA seed must win over any existing multi-identity roster — otherwise linked Tauri
    // boots the previous personal account and never opens iOS-sealed events (account hex mismatch).
    if let Some((seed, paths)) = force_qa_seed_identity()? {
        return Ok(Some(Startup::Seeded { seed, paths }));
    }
    let base = Paths::resolve()?;
    let ids = store::Identities::load(&base);

    if ids.is_empty() {
        if let Some(seed) = store::load_seed()? {
            // Pre-roster install: migrate the legacy seed into the roster (keeps its flat dir).
            let hex = Account::from_seed(seed.to_vec())
                .map_err(|e| anyhow!("derive node id: {e}"))?
                .node_id_hex();
            store::save_identity_seed(&hex, &seed)?;
            let mut ids = ids;
            ids.add(&hex, "Identity 1");
            ids.save(&base)?;
            return Ok(Some(Startup::Seeded { seed, paths: Paths::resolve_for("")? }));
        }
        return Ok(None); // fresh — no auto-create; the frontend onboards.
    }

    let entry = ids
        .active_entry()
        .cloned()
        .ok_or_else(|| anyhow!("roster has no active identity"))?;
    let paths = Paths::resolve_for(&entry.dir)?;
    match store::load_identity_seed(&entry.node_hex)? {
        Some(seed) => {
            let _ = store::save_seed(&seed);
            Ok(Some(Startup::Seeded { seed, paths }))
        }
        None => {
            // No keyring seed for this identity. A seedless device is expected to have none — it boots
            // from its `seedless.json` marker instead. Otherwise fall back to the legacy master seed.
            if crate::roster::Seedless::is_enabled(&paths) {
                return Ok(Some(Startup::Seedless { paths }));
            }
            let seed = store::load_seed()?.ok_or_else(|| anyhow!("active identity seed missing"))?;
            let _ = store::save_seed(&seed);
            Ok(Some(Startup::Seeded { seed, paths }))
        }
    }
}

/// Give the main window the chrome its OS actually uses.
///
/// Only macOS wants `decorations: false` (the config's default): its traffic lights sit in the same
/// row as the tab pill, and the brand gradient runs to the top edge. Windows and Linux get the OS's
/// OWN titlebar, because a hand-drawn one can only ever imitate theirs — and ours imitated *macOS*,
/// so Windows shipped round red/amber/green lights on the left. Native decorations also carry what
/// we cannot draw: Win11 Snap Layouts on maximize-hover, the Alt-Space system menu, the user's
/// titlebar accent/high-contrast colours, and RTL mirroring. The tab pill is unaffected either way —
/// it lives in our own bar, which is why `decorations` was never what put it there.
fn apply_window_chrome<R: tauri::Runtime>(app: &tauri::AppHandle<R>) {
    #[cfg(not(target_os = "macos"))]
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.set_decorations(true);
    }
    #[cfg(target_os = "macos")]
    let _ = app;
}

/// Bring the main window back — from the tray's "Open Haven" or a `haven://` deep link.
///
/// The order, and the second attempt, are both Linux's doing. tao's GTK `set_focus` early-returns
/// unless the window is ALREADY visible (`tao/src/platform_impl/linux/window.rs`: `if !minimized &&
/// self.window.get_visible()`), but `show()` and `unminimize()` only QUEUE a request onto the GTK
/// main loop — nothing has run by the time the next line executes. So show+focus issued in one tick
/// asks for focus while the window is still hidden, tao drops the request on the floor, and the
/// window is mapped but never presented: it comes back unraised, behind everything, which is what
/// "can't open Haven into a full window" was. Hence: show first, then re-assert focus from a short
/// timer, once GTK has actually mapped it. The re-assert is idempotent when the first one landed.
fn restore_window<R: tauri::Runtime>(app: &tauri::AppHandle<R>) {
    let Some(w) = app.get_webview_window("main") else {
        return;
    };
    let _ = w.unminimize();
    let _ = w.show();
    let _ = w.set_focus();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
        let _ = w.unminimize();
        let _ = w.set_focus();
    });
}

/// True when this run must talk to NOTHING — the demo/screenshot capture, whose synthetic cast must
/// never reach a real peer. Always false in release; see `netgate` for why, and for the list of
/// transports that enforce it. The skip below is now a courtesy rather than the guarantee: every
/// outbound lane refuses on its own, so a UI-driven command cannot go around it.
fn no_net() -> bool {
    netgate::offline()
}

/// The identity to run as: normally the roster's active one, but `HAVEN_DEMO=1` (debug only) swaps in
/// the demo identity, which lives in its OWN data dir — so seeding can't write into the real store.
fn startup_identity() -> Result<Option<Startup>> {
    #[cfg(debug_assertions)]
    if demo::is_demo() {
        return demo::identity().map(|(seed, paths)| Some(Startup::Seeded { seed, paths }));
    }
    active_identity_if_exists()
}

/// An exclusive advisory lock on `<data base>/instance.lock`, held for the life of the process.
///
/// Two engines on one data directory would both write the sealed state and the prefs (last writer
/// wins) and fight over the relay port, so a second process must never get as far as building one.
/// The lock is released by the OS when the process ends, however it ends. A relaunch (the app's own
/// restart) can overlap its predecessor for a moment, so a held lock is retried for a few seconds.
struct InstanceLock(#[allow(dead_code)] std::fs::File);

fn acquire_instance_lock(paths: &store::Paths, wait: std::time::Duration) -> Option<InstanceLock> {
    let _ = std::fs::create_dir_all(&paths.base);
    let file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(paths.base.join("instance.lock"))
        .ok()?;
    let deadline = std::time::Instant::now() + wait;
    loop {
        match file.try_lock() {
            Ok(()) => return Some(InstanceLock(file)),
            Err(std::fs::TryLockError::WouldBlock) if std::time::Instant::now() < deadline => {
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Err(std::fs::TryLockError::WouldBlock) => return None,
            // The filesystem cannot lock (some network mounts): do not stop the app from starting.
            Err(std::fs::TryLockError::Error(_)) => return Some(InstanceLock(file)),
        }
    }
}

/// A second launch. On Windows/Linux the single-instance plugin passes this process's arguments
/// (including a `haven://` URL) to the running app and exits; elsewhere there is nothing to pass to.
fn forward_to_running_instance() {
    #[cfg(any(target_os = "linux", windows))]
    {
        let _ = tauri::Builder::default()
            .plugin(tauri_plugin_single_instance::init(|_, _, _| {}))
            .plugin(tauri_plugin_deep_link::init())
            .build(tauri::generate_context!())
            .map(|app| app.run(|_, _| {}));
    }
}

/// Run the full GUI app.
pub fn run() {
    // The shared client layer spawns its background work here — on Tauri's runtime, exactly where
    // it ran when the engine lived in this crate.
    haven_client::rt::set_runtime(tauri::async_runtime::handle().inner().clone());
    init_logging();
    // Fresh install → no engine; the frontend shows the welcome screen and `onboard_*` relaunches.
    let existing = startup_identity().expect("resolve identity");
    // One process per data directory. The guard lives until `run` returns.
    let _instance = match existing.as_ref() {
        Some(Startup::Seeded { paths, .. }) | Some(Startup::Seedless { paths }) => {
            match acquire_instance_lock(paths, std::time::Duration::from_secs(5)) {
                Some(l) => Some(l),
                None => {
                    forward_to_running_instance();
                    return;
                }
            }
        }
        None => None,
    };

    let builder = tauri::Builder::default();
    // Registered FIRST (the plugin's rule): a second launch forwards its arguments here, and the
    // `deep-link` feature turns a `haven://` argument into the same event an OS-delivered URL makes.
    #[cfg(any(target_os = "linux", windows))]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, _argv, _cwd| {
        restore_window(app);
    }));
    let builder = builder
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_deep_link::init())
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            None,
        ))
        // Closing the window HIDES it; it must not be destroyed. The relay keeps serving in the
        // background (that's the whole point of the tray), and the tray's "Open Haven" brings the
        // window back with `get_webview_window("main")`. Without this, closing DESTROYS the window,
        // that lookup returns None, and "Open Haven" silently does nothing forever — the window can
        // never be reopened and the only way back is to kill and relaunch the app. Quit goes through
        // the tray's Quit item (or Cmd-Q), which calls `app.exit` and bypasses this.
        .on_window_event(|window, event| match event {
            tauri::WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                let _ = window.hide();
            }
            // A drop onto the window is the person choosing those files: only these may be read
            // back by path (see `GrantedPaths`).
            tauri::WindowEvent::DragDrop(tauri::DragDropEvent::Drop { paths, .. }) => {
                if let Some(g) = window.try_state::<GrantedPaths>() {
                    for p in paths {
                        g.grant(p);
                    }
                }
            }
            _ => {}
        })
        // Managed before the identity check so `take_deep_links` answers even on the welcome screen.
        .manage(DeepLinks::default())
        .manage(GrantedPaths::default());

    let builder = match existing {
        Some(startup) => {
            let engine = match startup {
                Startup::Seeded { seed, paths } => Engine::new(paths, seed),
                Startup::Seedless { paths } => Engine::new_seedless(paths),
            };
            // The history is there and can't be read right now (the key store is locked, or another
            // program holds the file). Going on would show an empty Haven, so say so and close.
            let engine = match engine {
                Ok(e) => e,
                Err(e) => return explain_and_close(builder, &e),
            };
            let setup_engine = engine.clone();
            builder.manage(engine).setup(move |app| {
                let handle = app.handle().clone();
                apply_window_chrome(&handle);
                // The engine reaches the UI and the OS through this app; its background work runs
                // on Tauri's runtime (which, unlike a bare `tokio::spawn`, is reachable from the
                // transport's callback threads).
                setup_engine.set_app(haven_client::host::AppHandle::new(Arc::new(TauriHost(handle.clone()))));
                // The web client, if this build ships it: handed to the engine so its hosted relay
                // CAN serve it. Whether it does is the user's "Web access" switch (off by default).
                if let Some(bundle) = load_web_client(&handle) {
                    setup_engine.set_hosting_options(haven_client::engine::HostingOptions {
                        web_app: Some(Arc::new(bundle)),
                        ..Default::default()
                    });
                }
                // haven:// deep links (a tapped invite, or a shared post) — surface the window and hand
                // the URL to the frontend (parity with the iOS URL scheme / Android intent filter).
                // Windows/Linux register the scheme at install time via the plugin; register_all covers
                // dev builds.
                //
                // The URL is QUEUED for the frontend rather than routed here: `haven://p/<c>/<p>` (a post)
                // and `haven://invite#<id>.<verify>` are different destinations, and one parser has to
                // decide which — feeding them all to `connect_by_link` is how a post link gets swallowed
                // by the invite flow. That parser lives in app.js (`DeepLink`), next to the UI it drives.
                //
                // NOTE: the OS only ever gives us `haven://` links. Desktop CANNOT claim
                // https://wemiller.com/apps/haven/… — the deep-link plugin matches on scheme only on
                // desktop (its config takes `schemes`, and Universal Links / App Links are mobile-only),
                // so the shareable https post link reaches us the same way an https invite already does:
                // the landing page resolves the fragment client-side and bounces to `haven://p/…`
                // (web/index.html), or the user pastes it into Connect. app.js parses both forms.
                {
                    use tauri_plugin_deep_link::DeepLinkExt;
                    #[cfg(any(target_os = "linux", windows))]
                    let _ = app.deep_link().register_all();
                    let link_handle = handle.clone();
                    app.deep_link().on_open_url(move |event| {
                        if let Some(q) = link_handle.try_state::<DeepLinks>() {
                            let mut pending = q.0.lock();
                            pending.extend(event.urls().iter().map(|u| u.to_string()));
                        }
                        let _ = link_handle.emit("haven:deep-link", ());
                        restore_window(&link_handle);
                    });
                }
                // Seed the demo dataset BEFORE the node would come up, and only ever instead of it —
                // `no_net()` is true whenever the seeder runs, so the synthetic cast has no wire to
                // reach. No-op unless HAVEN_DEMO=1 (and absent entirely from release).
                #[cfg(debug_assertions)]
                demo::seed(&setup_engine);

                // qa-cmd v2 driver (DEBUG builds only): watch <data-dir>/qa-cmd.json and answer
                // with qa-dump.json — the desktop leg of `Scripts/qa-e2e-full.mjs`.
                #[cfg(debug_assertions)]
                qa::start(setup_engine.clone());

                let e = setup_engine.clone();
                tauri::async_runtime::spawn(async move {
                    if no_net() {
                        return; // offline demo/capture run: never bind the node
                    }
                    e.start().await;
                    // If the user opted in, host the relay automatically — combined with
                    // launch-on-login this makes the desktop app a reboot-surviving relay.
                    if e.host_on_launch() {
                        let _ = e.start_hosting().await;
                    }
                    // Pick a half-finished Instagram import back up. Silent when there is nothing
                    // pending, and silent when the archive has moved — an import they can simply
                    // run again is not worth nagging about on every cold start.
                    crate::igimport::resume_if_needed(e.clone());
                });

                // System tray: show the window, toggle the relay, or quit. The relay keeps running
                // when the window is closed, so the tray is the "invisible background relay" surface.
                //
                // This is the ONLY tray. tauri.conf.json must NOT also declare a `trayIcon` block:
                // Tauri auto-creates one from that at startup, so declaring it there AND building
                // one here put TWO icons in the macOS menu bar — and the config-declared one has no
                // menu, so it was a dead duplicate.
                let show = MenuItem::with_id(app, "show", "Open Haven", true, None::<&str>)?;
                let relay = MenuItem::with_id(app, "relay", "Host relay", true, None::<&str>)?;
                let quit = MenuItem::with_id(app, "quit", "Quit Haven", true, None::<&str>)?;
                let menu = Menu::with_items(app, &[&show, &relay, &quit])?;
                let tray_engine = setup_engine.clone();
                TrayIconBuilder::with_id("haven-tray")
                    .icon(app.default_window_icon().unwrap().clone())
                    .tooltip("Haven")
                    .menu(&menu)
                    .show_menu_on_left_click(true)
                    .on_menu_event(move |app, event| match event.id().as_ref() {
                        "show" => restore_window(app),
                        "relay" => {
                            let e = tray_engine.clone();
                            tauri::async_runtime::spawn(async move {
                                let _ = e.start_hosting().await;
                            });
                        }
                        "quit" => app.exit(0),
                        _ => {}
                    })
                    .build(app)?;
                Ok(())
            })
        }
        // No identity yet: bring up the window with no engine. The frontend's `needs_onboarding`
        // check renders the welcome screen; `onboard_create`/`onboard_link` relaunch into the app.
        // The welcome screen is a real window, so it needs its platform chrome too.
        None => builder.setup(|app| {
            apply_window_chrome(app.handle());
            Ok(())
        }),
    };

    builder
        .invoke_handler(tauri::generate_handler![
            // Every engine command the browser build shares (haven_client::commands), by name.
            commands::engine_invoke,
            commands::needs_onboarding,
            commands::demo_mode,
            commands::klipy_app_key,
            commands::klipy_gif,
            commands::qa_fleet,
            commands::onboard_create,
            commands::onboard_link,
            commands::self_test,
            commands::onboard_link_seedless,
            commands::finish_enroll,
            commands::take_deep_links,
            commands::autostart_status,
            commands::set_autostart,
            commands::read_media_file_b64,
            commands::switch_identity,
            commands::instagram_read,
            commands::instagram_pick,
            commands::instagram_status,
            commands::instagram_run,
            commands::instagram_cancel,
            commands::instagram_resume,
            commands::instagram_reset,
            commands::instagram_encoded,
            commands::ui_log,
            commands::music_search,
            commands::music_suggestions,
            commands::music_resolve,
            plus::plus_status,
            plus::plus_checkout,
            plus::plus_claim,
            plus::plus_sync,
            plus::plus_apply,
            plus::plus_clear,
        ])
        .build(tauri::generate_context!())
        .expect("error while building Haven")
        .run(|app, event| {
            // Quit (tray Quit / Cmd-Q): land any coalesced state write before the process goes.
            if let tauri::RunEvent::Exit = event {
                if let Some(engine) = app.try_state::<Arc<Engine>>() {
                    engine.flush_pending_persist();
                }
            }
        });
}

/// No engine could be started for an identity that exists: one message, nothing else, and the app ends.
/// The window stays hidden, since without an engine it would offer to create a new identity.
fn explain_and_close(builder: tauri::Builder<tauri::Wry>, why: &anyhow::Error) {
    log::error!("not starting: {why:#}");
    let text = format!(
        "Haven can't open your posts and messages right now, so it has not started. Nothing was changed or \
         deleted.\n\nUnlock your computer's password store or restart the computer, then open Haven again.\n\n{why:#}"
    );
    builder
        .setup(move |app| {
            use tauri_plugin_dialog::{DialogExt, MessageDialogKind};
            if let Some(w) = app.get_webview_window("main") {
                let _ = w.hide();
            }
            let handle = app.handle().clone();
            app.dialog().message(text).title("Haven").kind(MessageDialogKind::Error).show(move |_| handle.exit(1));
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while showing why Haven did not start");
}

/// Run with no window. Serves the circle relay/mailbox (E2E-sealed blobs it can never read) AND
/// runs the active identity's engine so **scheduled messages dispatch and the mailbox syncs even
/// with the GUI closed** — leave this running on an always-on machine and "send later" works
/// without the app open. The messaging keys stay on this machine (the relay still never sees
/// plaintext); the relay node id is derived from a distinct relay-specific seed.
pub fn run_headless() {
    init_logging();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime");
    haven_client::rt::set_runtime(rt.handle().clone());
    rt.block_on(async {
        let (seed, paths) = ensure_active_identity().expect("load or create identity");
        // One process per data directory (the GUI holds the same lock while it runs).
        let _instance = match acquire_instance_lock(&paths, std::time::Duration::ZERO) {
            Some(l) => l,
            None => {
                eprintln!("Haven is already running on this data directory; not starting a second copy.");
                std::process::exit(1);
            }
        };

        let dir = paths.relay_dir();
        std::fs::create_dir_all(&dir).ok();

        // Build + start the engine for the active identity: this brings up the messaging node,
        // the 15s mailbox poll, and the scheduled-message dispatcher (which also flushes anything
        // overdue on launch). No AppHandle → notifications/UI events are simply no-ops.
        let engine = match Engine::new(paths.clone(), seed) {
            Ok(e) => e,
            Err(e) => {
                eprintln!("Haven did not start, and changed nothing: {e:#}");
                std::process::exit(1);
            }
        };
        engine.start().await;
        // Attach the relay to the engine's messaging node (ONE iroh node, two ALPNs) — a separate relay
        // node in the same process is what made iroh churn paths unboundedly (the tens-of-GB leak).
        // `start_hosting` also starts media HTTP + embedded DERP (dual free trycloudflare when auto)
        // and writes `<relay_dir>/interface.json` (CLI parity).
        let node_hex = engine.start_hosting().await.expect("attach relay host");

        let prefs = store::Prefs::load(&paths);
        let members: Vec<String> = prefs.contacts.iter().map(|c| c.id_hex.clone()).collect();
        let link = haven_ffi::make_relay_link(node_hex.clone(), members);
        let pending = engine.list_scheduled().len();
        let (http_urls, derp, turn_urls, turn_user) = {
            let e = prefs.relay_entries.get(&node_hex);
            let urls = e.map(|r| r.http_urls.clone()).unwrap_or_default();
            let derp = e.map(|r| r.derp_url.clone()).unwrap_or_default();
            let turn_urls = e.map(|r| r.turn_urls.clone()).unwrap_or_default();
            let turn_user = e.map(|r| r.turn_user.clone()).unwrap_or_default();
            (urls, derp, turn_urls, turn_user)
        };
        let interface_path = dir.join("interface.json");

        println!("Haven relay + scheduler running.");
        println!("  relay node id : {node_hex}");
        println!("  relay link    : {link}");
        println!("  storage       : {}", dir.display());
        if !http_urls.is_empty() {
            println!("  media URLs    : {}", http_urls.join(", "));
        }
        if !derp.is_empty() {
            println!("  derp public   : {derp}");
            println!("  (circle clients prefer this DERP over n0 once they learn it)");
        } else {
            println!("  derp          : listening locally — set relay_derp_url / public front door for fabric");
        }
        if !turn_urls.is_empty() {
            println!("  turn urls     : {}", turn_urls.join(", "));
            println!("  turn auth     : user={turn_user}");
        } else {
            println!("  turn          : not announced — check UDP 3478 / port-forward");
        }
        println!("  scheduled     : {pending} message(s) queued — they'll send while this runs");
        // The paste blob carries the relay token and the TURN password, so it is NOT printed (service
        // logs and CI captures keep stdout); it is already on disk, owner-only, from `start_hosting`.
        println!("\n  Connection details for other devices (Storage → Connect external relay):");
        println!("  {}  (owner-only file; copy it from there)", interface_path.display());
        println!("Share the relay link with your circle, then leave this running. Ctrl-C to stop.");

        let _ = tokio::signal::ctrl_c().await;
        println!("\nStopping.");
        drop(engine); // stops the relay (attached to the engine's node) + the messaging node
    });
}
