//! Sealing the engine's exported state at rest.
//!
//! `export_state` hands each platform a JSON document that holds the account's keys and history.
//! The platforms store it in a file; this module is the one format they seal it with, so every
//! platform reads every other platform's sealed state the same way.
//!
//! Layout: `HSS1` (4-byte magic) ‖ nonce (12) ‖ AES-256-GCM ciphertext ‖ tag (16). The nonce is
//! random per seal. The associated data is a fixed label, so a blob sealed by some other part of
//! the app under the same key cannot be opened as state. The 32-byte key is the platform's: it
//! lives in the Keychain / Android Keystore / OS credential store, never next to the file.
//!
//! Legacy state is plaintext JSON (it starts with `{`), so [`is_sealed`] tells the two apart and a
//! platform can migrate: open sealed bytes, or read legacy JSON, then write the sealed form.

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Key, Nonce};
use rand_core::{OsRng, RngCore};

use crate::{CoreError, Result};

/// The format marker at the start of every sealed state blob.
pub const MAGIC: &[u8; 4] = b"HSS1";
const AAD: &[u8] = b"haven-engine-state-at-rest-v1";
const NONCE_LEN: usize = 12;
const TAG_LEN: usize = 16;

/// Seal `plaintext` (an `export_state` document) under a 32-byte key.
pub fn seal(key: &[u8; 32], plaintext: &[u8]) -> Vec<u8> {
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
    let mut nonce = [0u8; NONCE_LEN];
    OsRng.fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: plaintext, aad: AAD })
        .expect("AES-GCM encryption is infallible for valid keys");
    let mut out = Vec::with_capacity(MAGIC.len() + NONCE_LEN + ct.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    out
}

/// Open a blob made by [`seal`]. Fails for a wrong key, any tampering, a truncated blob, or bytes
/// that are not a sealed state at all (legacy plaintext included — check [`is_sealed`] first).
pub fn open(key: &[u8; 32], sealed: &[u8]) -> Result<Vec<u8>> {
    if !is_sealed(sealed) {
        return Err(CoreError::Crypto("not a sealed state"));
    }
    let body = &sealed[MAGIC.len()..];
    let (nonce, ct) = body.split_at(NONCE_LEN);
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
    cipher
        .decrypt(Nonce::from_slice(nonce), Payload { msg: ct, aad: AAD })
        .map_err(|_| CoreError::Crypto("sealed state did not open (wrong key or damaged)"))
}

/// Does `bytes` carry the sealed-state header (and room for a nonce and tag)? `false` for legacy
/// plaintext JSON state.
pub fn is_sealed(bytes: &[u8]) -> bool {
    bytes.len() >= MAGIC.len() + NONCE_LEN + TAG_LEN && bytes.starts_with(MAGIC)
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATE: &[u8] = br#"{"version":3,"circles":[]}"#;

    #[test]
    fn round_trip() {
        let k = [7u8; 32];
        let s = seal(&k, STATE);
        assert!(is_sealed(&s));
        assert_eq!(open(&k, &s).unwrap(), STATE);
        // Random nonce: sealing twice never repeats bytes.
        assert_ne!(seal(&k, STATE), s);
        // Empty state round-trips too.
        assert_eq!(open(&k, &seal(&k, b"")).unwrap(), b"");
    }

    #[test]
    fn tamper_and_wrong_key_fail() {
        let k = [7u8; 32];
        let s = seal(&k, STATE);
        assert!(open(&[8u8; 32], &s).is_err());
        for i in [4, 4 + NONCE_LEN, s.len() - 1] {
            let mut t = s.clone();
            t[i] ^= 1;
            assert!(open(&k, &t).is_err(), "flip at {i} must fail");
        }
        assert!(open(&k, &s[..s.len() - 1]).is_err());
        let mut wrong_magic = s.clone();
        wrong_magic[0] = b'X';
        assert!(open(&k, &wrong_magic).is_err());
    }

    #[test]
    fn legacy_plaintext_is_detected() {
        assert!(!is_sealed(STATE));
        assert!(!is_sealed(b""));
        assert!(!is_sealed(b"HSS1"));
        assert!(open(&[7u8; 32], STATE).is_err());
    }

    #[test]
    fn associated_data_binds_the_purpose() {
        // A plain AES-GCM seal under the same key (no label) is not accepted as state.
        let k = [7u8; 32];
        let mut fake = MAGIC.to_vec();
        fake.extend_from_slice(&crate::crypto::seal(&k, STATE));
        assert!(open(&k, &fake).is_err());
    }
}
