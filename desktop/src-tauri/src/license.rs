//! Haven Plus licence (Windows, Linux and every other desktop build).
//!
//! The Licensing service signs a licence `HVL1.<base64url JSON claims>.<base64url Ed25519 signature>` after a purchase or a
//! redeemed code. The signature covers the ASCII text `HVL1.<claims>` exactly as written. The app embeds only the PUBLIC keys
//! pinned in docs/licensing-endpoints.json, so checking a licence needs no network and no account. Same format and rules as
//! the direct Android build (android/app/src/direct/.../HavenLicence.kt).
//!
//! HARD RULE (docs/PAID-TIER.md): the result of this module is read by the composer / picker /
//! theme-chooser UI only. It never reaches a wire frame, relay request, push call, signed profile,
//! backup or sync. Nothing in this module (or `plus.rs`) is imported from core/ or any wire code.

use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use base64::{alphabet, Engine};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};

const PREFIX: &str = "HVL1";
/// The app a licence must name (`p`); one for another app is refused.
pub const APP: &str = "haven-desktop";
const FEATURE: &str = "plus";
/// How long an expired yearly licence keeps working, so a missed background refresh never locks anyone out.
pub const GRACE_SECS: i64 = 7 * 24 * 3600;

const ENDPOINTS: &str = include_str!("../../../docs/licensing-endpoints.json");

/// Where the Licensing service is and which keys sign its licences.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Endpoint {
    pub base_url: String,
    pub keys: Vec<String>,
}

fn parse_endpoint(raw: &str, over: Option<&str>) -> Option<Endpoint> {
    let j: serde_json::Value = serde_json::from_str(raw).ok()?;
    let envs = j.get("environments")?;
    let env = over.and_then(|o| envs.get(o)).or_else(|| envs.get(j.get("active")?.as_str()?))?;
    Some(Endpoint {
        base_url: env.get("baseUrl")?.as_str()?.trim_end_matches('/').to_string(),
        keys: env.get("publicKeys")?.as_array()?.iter().filter_map(|k| k.as_str().map(str::to_string)).collect(),
    })
}

/// The active environment. `LICENSING_ENV=test` is honoured by debug builds only.
pub fn endpoint() -> Endpoint {
    let over = if cfg!(debug_assertions) { std::env::var("LICENSING_ENV").ok() } else { None };
    parse_endpoint(ENDPOINTS, over.as_deref()).unwrap_or(Endpoint { base_url: String::new(), keys: Vec::new() })
}

/// Strict base64url: no padding, no trailing bits, no whitespace; the canonical form only.
const STRICT_B64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::URL_SAFE,
    GeneralPurposeConfig::new()
        .with_encode_padding(false)
        .with_decode_padding_mode(DecodePaddingMode::RequireNone)
        .with_decode_allow_trailing_bits(false),
);

/// The signed payload (Licensing/docs/LICENCE-FORMAT.md).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Claims {
    pub v: u32,
    pub id: String,
    /// The app this licence is for.
    #[serde(rename = "p")]
    pub product: String,
    #[serde(default, rename = "f")]
    pub features: Vec<String>,
    #[serde(default, rename = "a")]
    pub account: String,
    /// Issued, unix seconds.
    #[serde(default)]
    pub iat: i64,
    /// Expiry, unix seconds; 0 = never (bought once).
    #[serde(default)]
    pub exp: i64,
    /// Masked holder shown in the app, e.g. `j***@example.com`.
    #[serde(default, rename = "h")]
    pub holder: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum LicenseError {
    #[error("that is not a Haven Plus key")]
    Malformed,
    #[error("the key's signature is not valid")]
    Signature,
    #[error("this key is for a different app")]
    Product,
    #[error("this key has expired")]
    Expired,
    #[error("the purchase behind this key is no longer active")]
    Revoked,
}

impl LicenseError {
    /// Stable code for the UI to map to a translated message.
    pub fn code(self) -> &'static str {
        match self {
            LicenseError::Malformed => "malformed",
            LicenseError::Signature => "signature",
            LicenseError::Product => "product",
            LicenseError::Expired => "expired",
            LicenseError::Revoked => "not_entitled",
        }
    }
}

/// The pinned keys that parse. None would mean no licence verifies (fails closed); a test pins that there is one.
pub fn trusted_keys() -> Vec<VerifyingKey> {
    endpoint().keys.iter().filter_map(|s| parse_public_key(s)).collect()
}

pub fn parse_public_key(s: &str) -> Option<VerifyingKey> {
    let b = STRICT_B64.decode(s.trim()).ok()?;
    let arr: [u8; 32] = b.try_into().ok()?;
    VerifyingKey::from_bytes(&arr).ok()
}

pub fn encode_public_key(k: &VerifyingKey) -> String {
    STRICT_B64.encode(k.to_bytes())
}

/// Mint a token. Used by `examples/plus_mint.rs` and tests, never by the app: only the service holds the real seed.
pub fn sign(sk: &SigningKey, mut c: Claims) -> Result<String, &'static str> {
    if c.id.is_empty() || c.account.is_empty() {
        return Err("id and account are required");
    }
    c.v = 1;
    let body = serde_json::to_vec(&c).map_err(|_| "claims do not serialize")?;
    let payload = format!("{PREFIX}.{}", STRICT_B64.encode(body));
    let sig = sk.sign(payload.as_bytes());
    Ok(format!("{payload}.{}", STRICT_B64.encode(sig.to_bytes())))
}

/// Verify against the pinned keys.
pub fn verify(token: &str, now_unix: i64) -> Result<Claims, LicenseError> {
    verify_with(token, &trusted_keys(), now_unix)
}

/// Verify against an explicit key set: signature, then app and feature, then expiry with its grace. Offline.
pub fn verify_with(token: &str, keys: &[VerifyingKey], now_unix: i64) -> Result<Claims, LicenseError> {
    let parts: Vec<&str> = token.trim().split('.').collect();
    if parts.len() != 3 || parts[0] != PREFIX {
        return Err(LicenseError::Malformed);
    }
    let sig_bytes = STRICT_B64.decode(parts[2]).map_err(|_| LicenseError::Malformed)?;
    let sig_arr: [u8; 64] = sig_bytes.try_into().map_err(|_| LicenseError::Malformed)?;
    let sig = Signature::from_bytes(&sig_arr);
    let msg = format!("{}.{}", parts[0], parts[1]);
    if !keys.iter().any(|k| k.verify_strict(msg.as_bytes(), &sig).is_ok()) {
        return Err(LicenseError::Signature);
    }
    let raw = STRICT_B64.decode(parts[1]).map_err(|_| LicenseError::Malformed)?;
    let c: Claims = serde_json::from_slice(&raw).map_err(|_| LicenseError::Malformed)?;
    if c.v != 1 || c.id.is_empty() || c.account.is_empty() {
        return Err(LicenseError::Malformed);
    }
    if c.product != APP || !c.features.iter().any(|f| f == FEATURE) {
        return Err(LicenseError::Product);
    }
    if c.exp != 0 && now_unix >= c.exp.saturating_add(GRACE_SECS) {
        return Err(LicenseError::Expired);
    }
    Ok(c)
}

const LIST_PREFIX: &str = "HVLR1.";

/// The service's signed list of withdrawn licences: `HVLR1.<base64url {"iat":..,"ids":[..]}>.<base64url signature>`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct Revocations {
    /// Issued, unix seconds. Only a newer list replaces an older one.
    pub iat: i64,
    pub ids: Vec<String>,
}

/// The list in `text`, if one of `keys` signed it. Offline.
pub fn revocations_with(text: &str, keys: &[VerifyingKey]) -> Option<Revocations> {
    let (signed, sig) = text.trim().rsplit_once('.')?;
    let body = signed.strip_prefix(LIST_PREFIX)?;
    let sig_arr: [u8; 64] = STRICT_B64.decode(sig).ok()?.try_into().ok()?;
    let sig = Signature::from_bytes(&sig_arr);
    if !keys.iter().any(|k| k.verify_strict(signed.as_bytes(), &sig).is_ok()) {
        return None;
    }
    serde_json::from_slice(&STRICT_B64.decode(body).ok()?).ok()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    // DEV KEYS, TESTS ONLY. Fixed seeds so the vectors are reproducible; these are not the real keys.
    pub(crate) fn dev_key() -> SigningKey {
        SigningKey::from_bytes(&[7u8; 32])
    }
    fn other_key() -> SigningKey {
        SigningKey::from_bytes(&[9u8; 32])
    }
    pub(crate) fn claims() -> Claims {
        Claims { v: 1, id: "lic-1".into(), product: APP.into(), features: vec!["plus".into()], account: "acct-1".into(), iat: 1_000, exp: 0, holder: "j***@example.com".into() }
    }
    fn keys() -> Vec<VerifyingKey> {
        vec![dev_key().verifying_key()]
    }
    /// A signed list as the service writes it (Licensing/src/licence.ts).
    pub(crate) fn list(sk: &SigningKey, iat: i64, ids: &[&str]) -> String {
        let signed = format!("{LIST_PREFIX}{}", STRICT_B64.encode(serde_json::json!({ "iat": iat, "ids": ids }).to_string()));
        format!("{signed}.{}", STRICT_B64.encode(sk.sign(signed.as_bytes()).to_bytes()))
    }

    #[test]
    fn only_a_signed_list_of_withdrawn_licences_is_read() {
        let l = list(&dev_key(), 10, &["lic-1", "lic-2"]);
        assert_eq!(revocations_with(&format!("{l}\n"), &keys()), Some(Revocations { iat: 10, ids: vec!["lic-1".into(), "lic-2".into()] }));
        assert_eq!(revocations_with(&list(&other_key(), 10, &["lic-1"]), &keys()), None);
        assert_eq!(revocations_with(&l, &[]), None);
        // A licence is not a list, and neither is anything cut or changed.
        for bad in [sign(&dev_key(), claims()).unwrap(), l.replacen("HVLR1", "HVL1", 1), format!("{l}.x"), l[..l.len() - 4].into(), "HVLR1".into(), String::new()] {
            assert_eq!(revocations_with(&bad, &keys()), None, "{bad}");
        }
    }

    #[test]
    fn a_licence_bought_once_never_expires() {
        let t = sign(&dev_key(), claims()).unwrap();
        assert!(t.starts_with("HVL1."));
        let c = verify_with(&t, &keys(), i64::MAX).unwrap();
        assert_eq!((c.id.as_str(), c.exp), ("lic-1", 0));
        // Surrounding whitespace from a paste is fine.
        assert!(verify_with(&format!("  {t}\n"), &keys(), 2_000).is_ok());
    }

    /// The claims exactly as the service writes them (Licensing/src/licence.ts), so a change of format shows here.
    #[test]
    fn the_services_own_json_verifies() {
        let body = STRICT_B64.encode(r#"{"v":1,"id":"x1","p":"haven-desktop","f":["plus"],"a":"acc","iat":1,"exp":0,"h":""}"#);
        let msg = format!("HVL1.{body}");
        let t = format!("{msg}.{}", STRICT_B64.encode(dev_key().sign(msg.as_bytes()).to_bytes()));
        assert_eq!(verify_with(&t, &keys(), 5).unwrap().id, "x1");
    }

    #[test]
    fn tampered_claims_or_signature_are_refused() {
        let t = sign(&dev_key(), claims()).unwrap();
        let p: Vec<&str> = t.split('.').collect();
        let forged = Claims { id: "lic-2".into(), ..claims() };
        let body = STRICT_B64.encode(serde_json::to_vec(&forged).unwrap());
        assert_eq!(verify_with(&format!("HVL1.{body}.{}", p[2]), &keys(), 2_000), Err(LicenseError::Signature));
        let mut sig = STRICT_B64.decode(p[2]).unwrap();
        sig[0] ^= 1;
        assert_eq!(verify_with(&format!("HVL1.{}.{}", p[1], STRICT_B64.encode(sig)), &keys(), 2_000), Err(LicenseError::Signature));
    }

    #[test]
    fn a_licence_for_another_app_or_without_plus_is_refused() {
        for c in [Claims { product: "haven-android".into(), ..claims() }, Claims { features: vec!["pro".into()], ..claims() }, Claims { features: vec![], ..claims() }] {
            assert_eq!(verify_with(&sign(&dev_key(), c).unwrap(), &keys(), 2_000), Err(LicenseError::Product));
        }
    }

    #[test]
    fn a_yearly_licence_works_until_expiry_plus_the_grace() {
        let t = sign(&dev_key(), Claims { exp: 5_000, ..claims() }).unwrap();
        assert!(verify_with(&t, &keys(), 4_999).is_ok());
        assert!(verify_with(&t, &keys(), 5_000 + GRACE_SECS - 1).is_ok(), "a missed refresh does not lock anyone out");
        assert_eq!(verify_with(&t, &keys(), 5_000 + GRACE_SECS), Err(LicenseError::Expired));
    }

    #[test]
    fn non_canonical_encodings_are_refused() {
        let t = sign(&dev_key(), claims()).unwrap();
        let p: Vec<&str> = t.split('.').collect();
        // Wrong prefix (also the never-issued HVN1), wrong part count, padded signature, standard-alphabet characters, garbage.
        assert_eq!(verify_with(&format!("HVN1.{}.{}", p[1], p[2]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("{t}.x"), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVL1.{}", p[1]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVL1.{}.{}=", p[1], p[2]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVL1.{}.{}+", p[1], &p[2][..p[2].len() - 1]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with("", &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with("not a key", &keys(), 0), Err(LicenseError::Malformed));
        // Signature of 63 bytes.
        let short = STRICT_B64.encode(&STRICT_B64.decode(p[2]).unwrap()[..63]);
        assert_eq!(verify_with(&format!("HVL1.{}.{short}", p[1]), &keys(), 0), Err(LicenseError::Malformed));
    }

    #[test]
    fn wrong_key_is_refused() {
        let t = sign(&other_key(), claims()).unwrap();
        assert_eq!(verify_with(&t, &keys(), 2_000), Err(LicenseError::Signature));
        let ok = sign(&dev_key(), claims()).unwrap();
        assert_eq!(verify_with(&ok, &[], 2_000), Err(LicenseError::Signature));
        assert_eq!(verify(&ok, 2_000), Err(LicenseError::Signature), "the test key is not a shipped key");
    }

    /// A build that ships must be able to verify a real licence: live service, https, and a key that parses.
    #[test]
    fn the_shipped_build_uses_the_live_service_and_a_real_key() {
        let e = parse_endpoint(ENDPOINTS, None).unwrap();
        assert_eq!(e.base_url, "https://licensed.wemiller.com");
        assert!(!e.keys.is_empty() && e.keys.iter().all(|k| parse_public_key(k).is_some()));
        assert_ne!(parse_endpoint(ENDPOINTS, Some("test")).unwrap(), e);
        assert_eq!(parse_endpoint(ENDPOINTS, Some("no-such")).unwrap(), e);
        assert!(parse_endpoint("{}", None).is_none());
    }

    #[test]
    fn public_key_roundtrip() {
        let k = dev_key().verifying_key();
        assert_eq!(parse_public_key(&encode_public_key(&k)).unwrap().to_bytes(), k.to_bytes());
        assert!(parse_public_key("REPLACE_ME").is_none());
    }

    #[test]
    fn sign_requires_an_id_and_an_account() {
        assert!(sign(&dev_key(), Claims { id: String::new(), ..claims() }).is_err());
        assert!(sign(&dev_key(), Claims { account: String::new(), ..claims() }).is_err());
    }
}
