//! Haven Plus on the desktop: where the license and the grandfather marker live, and the three Tauri
//! commands the Plus sheet uses (`plus_status`, `plus_apply`, `plus_clear`).
//!
//! HARD RULES (docs/PAID-TIER.md, security audit):
//! * Entitlement is stored ONLY in the app's local CONFIG dir (`<config_dir>/Haven/plus`), never in the
//!   data dir the engine, backups and sync use.
//! * Entitlement is NEVER sent anywhere: no frame, relay request, push, signed profile, backup or sync.
//!   Only the webview's composer / picker / theme-chooser reads it, through `plus_status`.
//! * Receive, decode and display code never reads this module.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::license::{self, Kind, LicenseError};

const KEY_FILE: &str = "license.key";
const STATE_FILE: &str = "state.json";

/// What the UI gets. Contains no key material, only what the Plus sheet displays.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct PlusStatus {
    pub entitled: bool,
    /// "none" | "grandfathered" | "license" | "store"
    pub source: &'static str,
    pub kind: Option<&'static str>,
    pub expires: Option<i64>,
    /// Masked holder from the license, e.g. `j***@example.com`.
    pub holder: Option<String>,
    /// A stored license that no longer verifies (stable code: malformed|signature|product|expired).
    pub license_error: Option<&'static str>,
    /// False while the compiled-in public key is still the placeholder (no license can verify).
    pub keys_configured: bool,
}

#[derive(Serialize, Deserialize)]
struct Marker {
    v: u32,
    grandfathered: bool,
}

/// The local config dir for Plus. Debug/QA builds honour `HAVEN_DESKTOP_DATA` so scratch runs are hermetic.
fn plus_dir() -> Result<PathBuf, String> {
    #[cfg(debug_assertions)]
    if let Ok(d) = std::env::var("HAVEN_DESKTOP_DATA") {
        if !d.trim().is_empty() {
            return Ok(PathBuf::from(d.trim()).join("plus-config"));
        }
    }
    dirs::config_dir().map(|d| d.join("Haven").join("plus")).ok_or_else(|| "no config dir".to_string())
}

fn now_unix() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// TODO (Microsoft Store packaged MSIX build): ask Store licensing whether the Haven Plus add-on is owned
/// (Windows.Services.Store.StoreContext.GetStoreProductsAsync for the durable/subscription add-ons from
/// docs/paid-tier.json). Needs the Partner Center add-ons first. Returning `None` means "no store here";
/// `Some(true/false)` will override nothing but ADD to entitlement. Interface only; not implemented.
fn store_entitlement() -> Option<bool> {
    None
}

/// Grandfathering: the first time this release runs, record whether the install already held an
/// identity/circles. Written once, local only: a wipe or reinstall loses it (honest, documented).
fn grandfathered(dir: &Path, existing_install: bool) -> bool {
    let f = dir.join(STATE_FILE);
    if let Ok(raw) = std::fs::read(&f) {
        if let Ok(m) = serde_json::from_slice::<Marker>(&raw) {
            return m.grandfathered;
        }
    }
    let m = Marker { v: 1, grandfathered: existing_install };
    if std::fs::create_dir_all(dir).is_ok() {
        let _ = std::fs::write(&f, serde_json::to_vec(&m).unwrap_or_default());
    }
    m.grandfathered
}

pub(crate) fn status_in(dir: &Path, existing_install: bool, now: i64) -> PlusStatus {
    let mut st = PlusStatus { source: "none", keys_configured: !license::public_key_is_placeholder(), ..Default::default() };
    if grandfathered(dir, existing_install) {
        st.entitled = true;
        st.source = "grandfathered";
    }
    if store_entitlement() == Some(true) {
        st.entitled = true;
        st.source = "store";
    }
    if let Ok(tok) = std::fs::read_to_string(dir.join(KEY_FILE)) {
        match license::verify(&tok, now) {
            Ok(c) => {
                st.entitled = true;
                st.source = "license";
                st.kind = Some(c.kind.as_str());
                st.expires = c.exp;
                st.holder = c.holder.as_deref().map(license::mask_holder);
            }
            Err(e) => st.license_error = Some(e.code()),
        }
    }
    st
}

pub(crate) fn apply_in(dir: &Path, existing_install: bool, token: &str, now: i64) -> Result<PlusStatus, LicenseError> {
    license::verify(token, now)?;
    std::fs::create_dir_all(dir).map_err(|_| LicenseError::Malformed)?;
    std::fs::write(dir.join(KEY_FILE), token.trim()).map_err(|_| LicenseError::Malformed)?;
    Ok(status_in(dir, existing_install, now))
}

pub(crate) fn clear_in(dir: &Path, existing_install: bool, now: i64) -> PlusStatus {
    let _ = std::fs::remove_file(dir.join(KEY_FILE));
    status_in(dir, existing_install, now)
}

/// Same test `needs_onboarding` makes, inverted: does this install already hold an identity?
fn existing_install() -> bool {
    let Ok(base) = crate::store::Paths::resolve() else { return false };
    !crate::store::Identities::load(&base).is_empty() || crate::store::load_seed().ok().flatten().is_some()
}

#[tauri::command]
pub fn plus_status() -> Result<PlusStatus, String> {
    Ok(status_in(&plus_dir()?, existing_install(), now_unix()))
}

/// Verify and store a license key. Errors are the stable code (`malformed|signature|product|expired`).
#[tauri::command]
pub fn plus_apply(key: String) -> Result<PlusStatus, String> {
    apply_in(&plus_dir()?, existing_install(), &key, now_unix()).map_err(|e| e.code().to_string())
}

#[tauri::command]
pub fn plus_clear() -> Result<PlusStatus, String> {
    Ok(clear_in(&plus_dir()?, existing_install(), now_unix()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> PathBuf {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let d = std::env::temp_dir().join(format!("haven-plus-test-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn fresh_install_is_free_and_existing_install_is_grandfathered_once() {
        let d = tmp();
        assert!(!status_in(&d, false, 1).entitled);
        // The marker is sticky: a later "existing" answer cannot grandfather a fresh install.
        assert!(!status_in(&d, true, 2).entitled);
        let e = tmp();
        let s = status_in(&e, true, 1);
        assert!(s.entitled && s.source == "grandfathered");
        // And it stays even if the identity check later says otherwise.
        assert!(status_in(&e, false, 2).entitled);
    }

    #[test]
    fn apply_refuses_bad_keys_and_stores_nothing() {
        let d = tmp();
        assert_eq!(apply_in(&d, false, "HVN1.x.y", 1).unwrap_err(), LicenseError::Malformed);
        assert!(!d.join(KEY_FILE).exists());
        // With the placeholder public key every well-formed key is refused (fails closed).
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn clear_removes_the_key() {
        let d = tmp();
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(KEY_FILE), "garbage").unwrap();
        assert_eq!(status_in(&d, false, 1).license_error, Some("malformed"));
        assert!(clear_in(&d, false, 1).license_error.is_none());
        assert!(!d.join(KEY_FILE).exists());
    }
}
