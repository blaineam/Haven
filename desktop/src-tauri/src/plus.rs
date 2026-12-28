//! Haven Plus on the desktop: buying it on Stripe's page through the Licensing service, redeeming a code, and where the
//! licence lives. The Plus sheet uses the Tauri commands here (`plus_status`, `plus_checkout`, `plus_claim`, `plus_apply`,
//! `plus_clear`); `plus_sync` runs once after start.
//!
//! HARD RULES (docs/PAID-TIER.md, security audit):
//! * Entitlement is stored ONLY in the app's local CONFIG dir (`<config_dir>/Haven/plus`), never in the
//!   data dir the engine, backups and sync use.
//! * Entitlement is NEVER sent to a relay or a person: no frame, relay request, push, signed profile, backup or sync.
//!   Only the webview's composer / picker / theme-chooser reads it, through `plus_status`.
//! * The Licensing service is contacted only when the owner buys, redeems or refreshes, and hears nothing about Haven:
//!   a plan or code, the app's name and a random install id made for this purpose.
//! * Receive, decode and display code never reads this module.

use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::license::{self, LicenseError};

const KEY_FILE: &str = "license.key";
const INSTALL_FILE: &str = "install-id";
/// A started checkout, kept until it is claimed so that a paid one is never lost, even if the app was closed meanwhile.
const CHECKOUT_FILE: &str = "checkout";
const REFRESH_WITHIN_SECS: i64 = 5 * 24 * 3600;
/// Where Stripe sends people afterwards. The app claims the checkout itself, so the page needs no code.
const RETURN_URL: &str = "https://wemiller.com/apps/haven/";
const MAX_ANSWER: usize = 64 * 1024;

/// What the UI gets. Contains no key material, only what the Plus sheet displays.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct PlusStatus {
    pub entitled: bool,
    /// "none" | "license"
    pub source: &'static str,
    /// "lifetime" (bought once) | "yearly"
    pub kind: Option<&'static str>,
    pub expires: Option<i64>,
    /// Masked holder from the licence, e.g. `j***@example.com`.
    pub holder: Option<String>,
    /// A stored licence that no longer verifies (stable code: malformed|signature|product|expired).
    pub license_error: Option<&'static str>,
    /// A checkout was started here and not claimed yet.
    pub checkout: bool,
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

fn read(dir: &Path, name: &str) -> Option<String> {
    std::fs::read_to_string(dir.join(name)).ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
}
fn write(dir: &Path, name: &str, text: &str) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!("{name}.tmp"));
    std::fs::write(&tmp, text.trim())?;
    std::fs::rename(tmp, dir.join(name))
}

/// The keys to check against. A parameter so tests can use their own key without one ever being trusted by a build.
type Keys = [ed25519_dalek::VerifyingKey];

pub(crate) fn status_in(dir: &Path, keys: &Keys, now: i64) -> PlusStatus {
    let mut st = PlusStatus { source: "none", checkout: read(dir, CHECKOUT_FILE).is_some(), ..Default::default() };
    if let Some(tok) = read(dir, KEY_FILE) {
        match license::verify_with(&tok, keys, now) {
            Ok(c) => {
                st.entitled = true;
                st.source = "license";
                st.kind = Some(if c.exp == 0 { "lifetime" } else { "yearly" });
                st.expires = (c.exp != 0).then_some(c.exp);
                st.holder = Some(c.holder).filter(|h| !h.is_empty());
            }
            Err(e) => st.license_error = Some(e.code()),
        }
    }
    st
}

/// Verify first, then keep: a licence that does not verify against the pinned keys is never stored.
pub(crate) fn apply_in(dir: &Path, token: &str, keys: &Keys, now: i64) -> Result<PlusStatus, LicenseError> {
    license::verify_with(token, keys, now)?;
    write(dir, KEY_FILE, token).map_err(|_| LicenseError::Malformed)?;
    Ok(status_in(dir, keys, now))
}

pub(crate) fn clear_in(dir: &Path, keys: &Keys, now: i64) -> PlusStatus {
    let _ = std::fs::remove_file(dir.join(KEY_FILE));
    status_in(dir, keys, now)
}

/// A random id for this install, made the first time it is needed. A purchase made once covers a few installs, and this is
/// how the service tells them apart. It is used for nothing else.
fn install_id(dir: &Path) -> String {
    if let Some(id) = read(dir, INSTALL_FILE) {
        return id;
    }
    let id = hex::encode(rand::random::<[u8; 16]>());
    let _ = write(dir, INSTALL_FILE, &id);
    id
}

fn json_str(body: &str, key: &str) -> Option<String> {
    serde_json::from_str::<serde_json::Value>(body).ok()?.get(key)?.as_str().map(str::to_string)
}

/// (page, session) of a started checkout. Only a Stripe page is ever opened.
fn checkout_from(status: u16, body: &str) -> Option<(String, String)> {
    if status != 200 {
        return None;
    }
    let (url, session) = (json_str(body, "url")?, json_str(body, "session_id").filter(|s| !s.is_empty())?);
    let host = url.strip_prefix("https://")?.split(['/', '?', '#']).next()?;
    // No user info, port or anything else that could make another host look like Stripe's.
    let plain = host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
    (plain && (host == "stripe.com" || host.ends_with(".stripe.com"))).then_some((url, session))
}

/// What a claim's answer means: the licence, or a stable code for the UI (`pending|install_limit|code|not_entitled|rejected`).
fn claim_from(status: u16, body: &str) -> Result<String, &'static str> {
    if status == 200 {
        return json_str(body, "licence").ok_or("rejected");
    }
    Err(match (status, json_str(body, "error").as_deref()) {
        (202, _) => "pending",
        (_, Some("install_limit")) => "install_limit",
        (_, Some("not_entitled")) => "not_entitled",
        (404, _) | (_, Some("invalid_code")) => "code",
        _ => "rejected",
    })
}

/// An eight character code like `ABCD-EFGH`, as the service hands out. Anything else in the box is a licence key.
fn as_code(raw: &str) -> Option<String> {
    let s = raw.trim().to_ascii_uppercase();
    let b = s.as_bytes();
    (b.len() == 9 && b[4] == b'-' && b.iter().enumerate().all(|(i, c)| i == 4 || c.is_ascii_alphanumeric())).then_some(s)
}

/// (status, body), or None when the service could not be reached. No redirects, small answers only.
async fn post(path: &str, json: serde_json::Value, bearer: Option<&str>) -> Option<(u16, String)> {
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(std::time::Duration::from_secs(10))
        .timeout(std::time::Duration::from_secs(20))
        .build()
        .ok()?;
    let mut req = client.post(format!("{}{path}", license::endpoint().base_url)).header("Content-Type", "application/json").body(json.to_string());
    if let Some(b) = bearer {
        req = req.header("Authorization", format!("Bearer {b}"));
    }
    let mut resp = req.send().await.ok()?;
    let status = resp.status().as_u16();
    let mut out = Vec::new();
    while let Some(chunk) = resp.chunk().await.ok()? {
        if out.len() + chunk.len() > MAX_ANSWER {
            return Some((status, String::new()));
        }
        out.extend_from_slice(&chunk);
    }
    Some((status, String::from_utf8_lossy(&out).into_owned()))
}

/// Which plan the sheet's two buttons mean (the live catalog's ids for product `haven`).
fn plan_id(plan: &str) -> Option<&'static str> {
    match plan {
        "yearly" => Some("plus-yearly"),
        "once" => Some("plus-lifetime"),
        _ => None,
    }
}

fn claim_body(dir: &Path, what: &str, value: &str) -> serde_json::Value {
    let label = if cfg!(target_os = "windows") { "Haven Windows" } else if cfg!(target_os = "macos") { "Haven Mac" } else { "Haven Linux" };
    serde_json::json!({ what: value, "app": license::APP, "install_id": install_id(dir), "label": label })
}

/// Claim the checkout started here. The session is forgotten only once it became a licence, or the service no longer knows it.
async fn claim_pending(dir: &Path) -> Result<PlusStatus, String> {
    let session = read(dir, CHECKOUT_FILE).ok_or("rejected")?;
    let (status, body) = post("/v1/claim", claim_body(dir, "session_id", &session), None).await.ok_or("offline")?;
    settle_claim(dir, status, &body, &license::trusted_keys(), now_unix())
}

fn settle_claim(dir: &Path, status: u16, body: &str, keys: &Keys, now: i64) -> Result<PlusStatus, String> {
    if status == 404 {
        let _ = std::fs::remove_file(dir.join(CHECKOUT_FILE)); // a week old and never paid
    }
    let token = claim_from(status, body).map_err(|e| if e == "code" { "pending" } else { e })?;
    apply_in(dir, &token, keys, now).map_err(|_| "rejected")?;
    let _ = std::fs::remove_file(dir.join(CHECKOUT_FILE));
    Ok(status_in(dir, keys, now))
}

#[tauri::command]
pub fn plus_status() -> Result<PlusStatus, String> {
    Ok(status_in(&plus_dir()?, &license::trusted_keys(), now_unix()))
}

/// Start paying for `plan` ("yearly" | "once"): answers the address of Stripe's page, which shows the price first.
#[tauri::command]
pub async fn plus_checkout(plan: String) -> Result<String, String> {
    let dir = plus_dir()?;
    let plan = plan_id(&plan).ok_or("rejected")?;
    let ask = serde_json::json!({ "product": "haven", "plan": plan, "success_url": RETURN_URL, "cancel_url": RETURN_URL });
    let (status, body) = post("/v1/checkout", ask, None).await.ok_or("offline")?;
    let (url, session) = checkout_from(status, &body).ok_or("rejected")?;
    write(&dir, CHECKOUT_FILE, &session).map_err(|_| "rejected")?;
    Ok(url)
}

/// "I've paid": turn the started checkout into a licence. Errors are the stable codes of [`claim_from`], or `offline`.
#[tauri::command]
pub async fn plus_claim() -> Result<PlusStatus, String> {
    claim_pending(&plus_dir()?).await
}

/// Redeem a code (online) or keep a licence key (offline). Errors are stable codes for the UI.
#[tauri::command]
pub async fn plus_apply(key: String) -> Result<PlusStatus, String> {
    let dir = plus_dir()?;
    let keys = license::trusted_keys();
    let token = match as_code(&key) {
        Some(code) => {
            let (status, body) = post("/v1/claim", claim_body(&dir, "code", &code), None).await.ok_or("offline")?;
            claim_from(status, &body)?
        }
        None => key,
    };
    apply_in(&dir, &token, &keys, now_unix()).map_err(|e| e.code().to_string())
}

#[tauri::command]
pub fn plus_clear() -> Result<PlusStatus, String> {
    Ok(clear_in(&plus_dir()?, &license::trusted_keys(), now_unix()))
}

/// Does this licence need a fresh copy now? Only a yearly one close to (or past) its date.
fn refresh_due(expires: i64, now: i64) -> bool {
    expires != 0 && expires - now < REFRESH_WITHIN_SECS
}

/// After start, in the background: pick up a checkout paid before the app was closed, and refresh a yearly licence near its
/// date. Any failure changes nothing; a yearly licence keeps working for a week past its date.
#[tauri::command]
pub async fn plus_sync() -> Result<PlusStatus, String> {
    let dir = plus_dir()?;
    let keys = license::trusted_keys();
    if read(&dir, CHECKOUT_FILE).is_some() {
        let _ = claim_pending(&dir).await;
    } else if let Some(tok) = read(&dir, KEY_FILE) {
        let now = now_unix();
        if license::verify_with(&tok, &keys, now).is_ok_and(|c| refresh_due(c.exp, now)) {
            if let Some((200, body)) = post("/v1/licence/refresh", serde_json::json!({ "app": license::APP }), Some(&tok)).await {
                if let Some(fresh) = json_str(&body, "licence") {
                    let _ = apply_in(&dir, &fresh, &keys, now);
                }
            }
        }
    }
    Ok(status_in(&dir, &keys, now_unix()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::license::tests::{claims, dev_key};
    use crate::license::{sign, Claims};

    fn tmp() -> PathBuf {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let d = std::env::temp_dir().join(format!("haven-plus-test-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&d);
        d
    }
    fn keys() -> Vec<ed25519_dalek::VerifyingKey> {
        vec![dev_key().verifying_key()]
    }
    fn answer(token: &str) -> String {
        serde_json::json!({ "licence": token }).to_string()
    }

    #[test]
    fn an_install_with_no_licence_is_free_and_never_grandfathered() {
        let d = tmp();
        let s = status_in(&d, &keys(), 1);
        assert!(!s.entitled && s.source == "none" && !s.checkout, "Haven was never sold on desktop: no grandfathering");
        assert!(!d.exists(), "asking writes nothing");
    }

    #[test]
    fn apply_refuses_bad_keys_and_stores_nothing() {
        let d = tmp();
        assert_eq!(apply_in(&d, "HVL1.x.y", &keys(), 1).unwrap_err(), LicenseError::Malformed);
        let good = sign(&dev_key(), claims()).unwrap();
        assert_eq!(apply_in(&d, &good, &license::trusted_keys(), 1).unwrap_err(), LicenseError::Signature);
        assert!(!d.join(KEY_FILE).exists());
    }

    #[test]
    fn a_paid_checkout_becomes_plus_and_the_session_is_forgotten() {
        let d = tmp();
        write(&d, CHECKOUT_FILE, "cs_1").unwrap();
        assert!(status_in(&d, &keys(), 1).checkout);
        // Stripe has not confirmed yet: keep the session and say so.
        assert_eq!(settle_claim(&d, 202, r#"{"status":"pending"}"#, &keys(), 1).unwrap_err(), "pending");
        assert_eq!(settle_claim(&d, 500, "", &keys(), 1).unwrap_err(), "rejected");
        assert_eq!(settle_claim(&d, 409, r#"{"error":"install_limit"}"#, &keys(), 1).unwrap_err(), "install_limit");
        assert!(d.join(CHECKOUT_FILE).exists(), "a paid checkout is never lost to a failed claim");
        // A licence that does not verify is not stored, and the session stays.
        assert_eq!(settle_claim(&d, 200, &answer("HVL1.a.b"), &keys(), 1).unwrap_err(), "rejected");
        assert!(d.join(CHECKOUT_FILE).exists() && !d.join(KEY_FILE).exists());
        let s = settle_claim(&d, 200, &answer(&sign(&dev_key(), claims()).unwrap()), &keys(), 1).unwrap();
        assert!(s.entitled && s.kind == Some("lifetime") && s.expires.is_none() && !s.checkout);
        assert!(status_in(&d, &keys(), i64::MAX).entitled, "bought once: for good, also offline");
    }

    #[test]
    fn a_checkout_the_service_no_longer_knows_is_dropped() {
        let d = tmp();
        write(&d, CHECKOUT_FILE, "cs_old").unwrap();
        assert_eq!(settle_claim(&d, 404, r#"{"error":"unknown_session"}"#, &keys(), 1).unwrap_err(), "pending");
        assert!(!d.join(CHECKOUT_FILE).exists());
    }

    #[test]
    fn a_yearly_licence_shows_its_date_and_is_refreshed_near_it() {
        let d = tmp();
        let t = sign(&dev_key(), Claims { exp: 1_000_000, ..claims() }).unwrap();
        let s = apply_in(&d, &t, &keys(), 1).unwrap();
        assert_eq!((s.kind, s.expires), (Some("yearly"), Some(1_000_000)));
        assert!(!refresh_due(0, i64::MAX), "bought once needs no refresh");
        assert!(!refresh_due(1_000_000, 1_000_000 - REFRESH_WITHIN_SECS));
        assert!(refresh_due(1_000_000, 1_000_001 - REFRESH_WITHIN_SECS) && refresh_due(1_000_000, 1_200_000));
    }

    #[test]
    fn only_a_stripe_page_is_opened() {
        let j = |u: &str, s: &str| serde_json::json!({ "url": u, "session_id": s }).to_string();
        assert_eq!(checkout_from(200, &j("https://checkout.stripe.com/c/pay/x#y", "cs")).unwrap().1, "cs");
        for u in ["http://checkout.stripe.com/x", "https://checkout.stripe.com.evil.example/x", "https://evilstripe.com/x",
            "https://checkout.stripe.com@evil.example/x", "https://evil.example\\.stripe.com/", "javascript:alert(1)", ""] {
            assert!(checkout_from(200, &j(u, "cs")).is_none(), "{u}");
        }
        assert!(checkout_from(200, &j("https://checkout.stripe.com/x", "")).is_none());
        assert!(checkout_from(500, &j("https://checkout.stripe.com/x", "cs")).is_none());
        assert!(checkout_from(200, "not json").is_none());
    }

    #[test]
    fn a_code_is_told_from_a_key_and_each_refusal_has_its_own_word() {
        assert_eq!(as_code(" abcd-ef12 ").as_deref(), Some("ABCD-EF12"));
        assert!(as_code("HVL1.a.b").is_none() && as_code("ABCDEFGHI").is_none() && as_code("").is_none() && as_code("ÄBCD-EFG").is_none());
        assert_eq!(claim_from(404, r#"{"error":"invalid_code"}"#), Err("code"));
        assert_eq!(claim_from(403, r#"{"error":"not_entitled"}"#), Err("not_entitled"));
        assert_eq!(claim_from(200, "{}"), Err("rejected"));
        assert_eq!((plan_id("yearly"), plan_id("once"), plan_id("x")), (Some("plus-yearly"), Some("plus-lifetime"), None));
    }

    /// The service ties a purchase made once to an install, so the id has to be there and stay the same.
    #[test]
    fn a_claim_always_carries_a_stable_install_id() {
        let d = tmp();
        let a = claim_body(&d, "session_id", "cs");
        assert_eq!((a["session_id"].as_str(), a["app"].as_str()), (Some("cs"), Some("haven-desktop")));
        assert_eq!(a["install_id"].as_str().unwrap().len(), 32);
        assert_eq!(a["install_id"], claim_body(&d, "code", "ABCD-EFGH")["install_id"]);
    }

    #[test]
    fn clear_removes_the_key() {
        let d = tmp();
        write(&d, KEY_FILE, "garbage").unwrap();
        assert_eq!(status_in(&d, &keys(), 1).license_error, Some("malformed"));
        assert!(clear_in(&d, &keys(), 1).license_error.is_none());
        assert!(!d.join(KEY_FILE).exists());
    }
}
