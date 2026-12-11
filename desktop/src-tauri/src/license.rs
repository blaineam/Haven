//! Haven Plus offline license (direct / Linux / Flatpak builds, which have no store).
//!
//! A license is `HVN1.<base64url JSON claims>.<base64url Ed25519 signature>`. The signature covers the
//! ASCII text `HVN1.<claims>` exactly as written. The app embeds only PUBLIC keys, so it verifies with no
//! network and no account. Modelled on Enter Space Light's `ESL1` licenses (internal/license/license.go).
//!
//! HARD RULE (docs/PAID-TIER.md): the result of this module is read by the composer / picker /
//! theme-chooser UI only. It never reaches a wire frame, relay request, push call, signed profile,
//! backup or sync. Nothing in this module (or `plus.rs`) is imported from core/ or any wire code.
//!
//! OWNER ACTION REQUIRED BEFORE SHIPPING: `PUBLIC_KEYS_B64` below holds a PLACEHOLDER. Until the real
//! base64url Ed25519 public key(s) replace it, `trusted_keys()` is empty and EVERY license is refused
//! (fails closed: nobody gets Plus from a forged key). `public_key_is_placeholder()` reports this.

use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use base64::{alphabet, Engine};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use serde::{Deserialize, Serialize};

/// The product a token must name; a token for another app is refused.
pub const PRODUCT: &str = "haven-plus";
const PREFIX: &str = "HVN1";

/// Trusted verification keys, base64url (no padding), 32 bytes each. More than one allows rotation.
/// PLACEHOLDER: replace with the real public key(s) from the issuer (see docs; `plus_mint` example).
pub const PUBLIC_KEYS_B64: &[&str] = &["REPLACE_ME_WITH_THE_REAL_HAVEN_PLUS_ED25519_PUBLIC_KEY"];


/// Strict base64url: no padding, no trailing bits, no whitespace; the canonical form only.
const STRICT_B64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::URL_SAFE,
    GeneralPurposeConfig::new()
        .with_encode_padding(false)
        .with_decode_padding_mode(DecodePaddingMode::RequireNone)
        .with_decode_allow_trailing_bits(false),
);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Lifetime,
    Yearly,
    Monthly,
    Gift,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Lifetime => "lifetime",
            Kind::Yearly => "yearly",
            Kind::Monthly => "monthly",
            Kind::Gift => "gift",
        }
    }
}

/// The signed payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Claims {
    pub v: u32,
    /// Order or gift id (for revocation / support).
    pub id: String,
    #[serde(rename = "p")]
    pub product: String,
    pub kind: Kind,
    /// Issued, unix seconds.
    pub iat: i64,
    /// Expiry, unix seconds; absent = never (lifetime, gift). Subscription-style keys carry one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exp: Option<i64>,
    /// Masked holder shown in the app, e.g. `j***@example.com`.
    #[serde(default, rename = "h", skip_serializing_if = "Option::is_none")]
    pub holder: Option<String>,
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
}

impl LicenseError {
    /// Stable code for the UI to map to a translated message.
    pub fn code(self) -> &'static str {
        match self {
            LicenseError::Malformed => "malformed",
            LicenseError::Signature => "signature",
            LicenseError::Product => "product",
            LicenseError::Expired => "expired",
        }
    }
}

/// The compiled-in keys that parse (the placeholder does not, so this is empty until replaced).
pub fn trusted_keys() -> Vec<VerifyingKey> {
    PUBLIC_KEYS_B64.iter().filter_map(|s| parse_public_key(s)).collect()
}

/// True while no compiled-in key parses (the placeholder is still in place): licenses cannot verify.
pub fn public_key_is_placeholder() -> bool {
    trusted_keys().is_empty()
}

pub fn parse_public_key(s: &str) -> Option<VerifyingKey> {
    let b = STRICT_B64.decode(s.trim()).ok()?;
    let arr: [u8; 32] = b.try_into().ok()?;
    VerifyingKey::from_bytes(&arr).ok()
}

pub fn encode_public_key(k: &VerifyingKey) -> String {
    STRICT_B64.encode(k.to_bytes())
}

/// Mint a token. Used by the issuer tooling (`examples/plus_mint.rs`) and tests, never by the app.
pub fn sign(sk: &SigningKey, mut c: Claims) -> Result<String, &'static str> {
    if c.id.is_empty() {
        return Err("id is required");
    }
    c.v = 1;
    let body = serde_json::to_vec(&c).map_err(|_| "claims do not serialize")?;
    let payload = format!("{PREFIX}.{}", STRICT_B64.encode(body));
    let sig = sk.sign(payload.as_bytes());
    Ok(format!("{payload}.{}", STRICT_B64.encode(sig.to_bytes())))
}

/// Verify against the compiled-in keys.
pub fn verify(token: &str, now_unix: i64) -> Result<Claims, LicenseError> {
    verify_with(token, &trusted_keys(), now_unix)
}

/// Verify against an explicit key set: signature, then product, then expiry. Offline.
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
    if c.v != 1 || c.id.is_empty() {
        return Err(LicenseError::Malformed);
    }
    if c.product != PRODUCT {
        return Err(LicenseError::Product);
    }
    if let Some(exp) = c.exp {
        if now_unix >= exp {
            return Err(LicenseError::Expired);
        }
    }
    Ok(c)
}

/// Mask a holder string for display: `jane@example.com` -> `j***@example.com`, `Jane` -> `J***`.
pub fn mask_holder(h: &str) -> String {
    let h = h.trim();
    let mut it = h.chars();
    let Some(first) = it.next() else { return String::new() };
    match h.find('@') {
        Some(at) if at > 0 => format!("{first}***{}", &h[at..]),
        _ => format!("{first}***"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // DEV KEYS, TESTS ONLY. Fixed seeds so the vectors are reproducible; these are not the real keys.
    fn dev_key() -> SigningKey {
        SigningKey::from_bytes(&[7u8; 32])
    }
    fn other_key() -> SigningKey {
        SigningKey::from_bytes(&[9u8; 32])
    }
    fn claims() -> Claims {
        Claims { v: 1, id: "ord-1".into(), product: PRODUCT.into(), kind: Kind::Lifetime, iat: 1_000, exp: None, holder: Some("j***@example.com".into()) }
    }
    fn keys() -> Vec<VerifyingKey> {
        vec![dev_key().verifying_key()]
    }

    #[test]
    fn valid_lifetime_verifies() {
        let t = sign(&dev_key(), claims()).unwrap();
        assert!(t.starts_with("HVN1."));
        let c = verify_with(&t, &keys(), 2_000).unwrap();
        assert_eq!(c.kind, Kind::Lifetime);
        assert_eq!(c.id, "ord-1");
        assert_eq!(c.exp, None);
        // Surrounding whitespace from a paste is fine.
        assert!(verify_with(&format!("  {t}\n"), &keys(), 2_000).is_ok());
    }

    #[test]
    fn every_kind_roundtrips() {
        for k in [Kind::Lifetime, Kind::Yearly, Kind::Monthly, Kind::Gift] {
            let t = sign(&dev_key(), Claims { kind: k, ..claims() }).unwrap();
            assert_eq!(verify_with(&t, &keys(), 2_000).unwrap().kind, k);
        }
    }

    #[test]
    fn tampered_claims_or_signature_are_refused() {
        let t = sign(&dev_key(), claims()).unwrap();
        let p: Vec<&str> = t.split('.').collect();
        let forged = Claims { kind: Kind::Gift, id: "ord-2".into(), ..claims() };
        let body = STRICT_B64.encode(serde_json::to_vec(&forged).unwrap());
        assert_eq!(verify_with(&format!("HVN1.{body}.{}", p[2]), &keys(), 2_000), Err(LicenseError::Signature));
        let mut sig = STRICT_B64.decode(p[2]).unwrap();
        sig[0] ^= 1;
        assert_eq!(verify_with(&format!("HVN1.{}.{}", p[1], STRICT_B64.encode(sig)), &keys(), 2_000), Err(LicenseError::Signature));
    }

    #[test]
    fn wrong_product_is_refused() {
        let t = sign(&dev_key(), Claims { product: "enter-space-windows".into(), ..claims() }).unwrap();
        assert_eq!(verify_with(&t, &keys(), 2_000), Err(LicenseError::Product));
    }

    #[test]
    fn expiry_is_enforced_and_optional() {
        let t = sign(&dev_key(), Claims { kind: Kind::Monthly, exp: Some(5_000), ..claims() }).unwrap();
        assert!(verify_with(&t, &keys(), 4_999).is_ok());
        assert_eq!(verify_with(&t, &keys(), 5_000), Err(LicenseError::Expired));
        assert_eq!(verify_with(&t, &keys(), 9_999), Err(LicenseError::Expired));
    }

    #[test]
    fn non_canonical_encodings_are_refused() {
        let t = sign(&dev_key(), claims()).unwrap();
        let p: Vec<&str> = t.split('.').collect();
        // Wrong prefix, wrong part count, padded signature, standard-alphabet characters, garbage.
        assert_eq!(verify_with(&format!("HVN2.{}.{}", p[1], p[2]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("{t}.x"), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVN1.{}", p[1]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVN1.{}.{}=", p[1], p[2]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with(&format!("HVN1.{}.{}+", p[1], &p[2][..p[2].len() - 1]), &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with("", &keys(), 0), Err(LicenseError::Malformed));
        assert_eq!(verify_with("not a key", &keys(), 0), Err(LicenseError::Malformed));
        // Signature of 63 bytes.
        let short = STRICT_B64.encode(&STRICT_B64.decode(p[2]).unwrap()[..63]);
        assert_eq!(verify_with(&format!("HVN1.{}.{short}", p[1]), &keys(), 0), Err(LicenseError::Malformed));
    }

    #[test]
    fn wrong_key_is_refused() {
        let t = sign(&other_key(), claims()).unwrap();
        assert_eq!(verify_with(&t, &keys(), 2_000), Err(LicenseError::Signature));
        // No keys at all (the placeholder state) refuses everything.
        let ok = sign(&dev_key(), claims()).unwrap();
        assert_eq!(verify_with(&ok, &[], 2_000), Err(LicenseError::Signature));
    }

    #[test]
    fn placeholder_key_trusts_nothing() {
        // Flags the open owner action: while this is true, no license verifies in a shipped build.
        assert_eq!(public_key_is_placeholder(), trusted_keys().is_empty());
        if public_key_is_placeholder() {
            let t = sign(&dev_key(), claims()).unwrap();
            assert_eq!(verify(&t, 2_000), Err(LicenseError::Signature));
        }
    }

    #[test]
    fn public_key_roundtrip_and_mask() {
        let k = dev_key().verifying_key();
        assert_eq!(parse_public_key(&encode_public_key(&k)).unwrap().to_bytes(), k.to_bytes());
        assert!(parse_public_key("REPLACE_ME").is_none());
        assert_eq!(mask_holder("jane@example.com"), "j***@example.com");
        assert_eq!(mask_holder("Jane"), "J***");
        assert_eq!(mask_holder(""), "");
    }

    #[test]
    fn sign_requires_an_id() {
        assert!(sign(&dev_key(), Claims { id: String::new(), ..claims() }).is_err());
    }
}
