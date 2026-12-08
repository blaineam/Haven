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
/// plaintext JSON state. Both the original (`HSS1`) and the generation-numbered (`HSS2`) forms.
pub fn is_sealed(bytes: &[u8]) -> bool {
    (bytes.len() >= MAGIC.len() + NONCE_LEN + TAG_LEN && bytes.starts_with(MAGIC))
        || (bytes.len() >= MAGIC2.len() + 8 + NONCE_LEN + TAG_LEN && bytes.starts_with(MAGIC2))
}

// ---- Generation-numbered form (anti-rollback / anti-downgrade) -------------------------------
//
// `HSS2` ‖ generation (u64 BE) ‖ nonce (12) ‖ AES-256-GCM ciphertext ‖ tag. The generation is in the
// associated data, so it cannot be edited without the key. The platform keeps the LAST generation it
// wrote (and whether it ever wrote a sealed state) in its Keychain / Keystore, next to the key — a
// place whoever can replace the state file cannot write. [`check_load`] is the one rule for what a
// load may do with that record. `HSS2` is deliberately not the self-sync magic (`HSS1`).

/// Marker of the generation-numbered sealed form.
pub const MAGIC2: &[u8; 4] = b"HSS2";
const AAD2: &[u8] = b"haven-engine-state-at-rest-v2";

fn aad2(generation: u64) -> Vec<u8> {
    let mut a = AAD2.to_vec();
    a.extend_from_slice(&generation.to_be_bytes());
    a
}

/// Seal at `generation` (the platform passes last-stored + 1, then stores it after the write lands).
pub fn seal_gen(key: &[u8; 32], plaintext: &[u8], generation: u64) -> Vec<u8> {
    let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
    let mut nonce = [0u8; NONCE_LEN];
    OsRng.fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: plaintext, aad: &aad2(generation) })
        .expect("AES-GCM encryption is infallible for valid keys");
    let mut out = Vec::with_capacity(MAGIC2.len() + 8 + NONCE_LEN + ct.len());
    out.extend_from_slice(MAGIC2);
    out.extend_from_slice(&generation.to_be_bytes());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    out
}

/// Open a sealed state of either form. Returns (generation, plaintext); an `HSS1` blob is generation 0.
pub fn open_gen(key: &[u8; 32], sealed: &[u8]) -> Result<(u64, Vec<u8>)> {
    if sealed.starts_with(MAGIC2) && is_sealed(sealed) {
        let g: [u8; 8] = sealed[4..12].try_into().map_err(|_| CoreError::Crypto("not a sealed state"))?;
        let generation = u64::from_be_bytes(g);
        let (nonce, ct) = sealed[12..].split_at(NONCE_LEN);
        let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(key));
        let plain = cipher
            .decrypt(Nonce::from_slice(nonce), Payload { msg: ct, aad: &aad2(generation) })
            .map_err(|_| CoreError::Crypto("sealed state did not open (wrong key or damaged)"))?;
        return Ok((generation, plain));
    }
    open(key, sealed).map(|p| (0, p))
}

/// What a load of the stored state file may do, given the platform's own record (`stored_generation`
/// and `sealed_once`, kept in the key store).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoadVerdict {
    /// Open the sealed state and continue.
    UseSealed,
    /// Legacy plaintext and this device never sealed: import it, then seal it (migration).
    MigratePlaintext,
    /// The device sealed before but the file is plaintext or unreadable: refuse (downgrade or damage).
    RefuseDowngrade,
    /// The file is older than what this device last wrote: refuse (rollback).
    RefuseRollback,
}

/// The single load rule. `opened_generation` is `Some(g)` when the file opened under the key.
pub fn check_load(file_is_sealed: bool, opened_generation: Option<u64>, stored_generation: u64, sealed_once: bool) -> LoadVerdict {
    if !file_is_sealed {
        return if sealed_once || stored_generation > 0 { LoadVerdict::RefuseDowngrade } else { LoadVerdict::MigratePlaintext };
    }
    match opened_generation {
        None => LoadVerdict::RefuseDowngrade, // sealed but not openable: never fall back to anything
        Some(g) if g < stored_generation => LoadVerdict::RefuseRollback,
        Some(_) => LoadVerdict::UseSealed,
    }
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
    fn generation_form_round_trips_and_binds_the_generation() {
        let k = [7u8; 32];
        let s = seal_gen(&k, STATE, 5);
        assert!(is_sealed(&s));
        assert_eq!(open_gen(&k, &s).unwrap(), (5, STATE.to_vec()));
        // Editing the generation in the header breaks the seal.
        let mut t = s.clone();
        t[11] ^= 1;
        assert!(open_gen(&k, &t).is_err());
        // The old form reads as generation 0, and each form refuses the other's open().
        assert_eq!(open_gen(&k, &seal(&k, STATE)).unwrap().0, 0);
        assert!(open(&k, &s).is_err());
        assert_ne!(MAGIC, MAGIC2);
    }

    #[test]
    fn the_load_rule_refuses_downgrade_and_rollback_and_keeps_migration() {
        use LoadVerdict::*;
        assert_eq!(check_load(false, None, 0, false), MigratePlaintext, "first sealing of a legacy file");
        assert_eq!(check_load(false, None, 3, true), RefuseDowngrade, "plaintext dropped in after sealing");
        assert_eq!(check_load(true, None, 0, false), RefuseDowngrade, "garbage under the sealed header");
        assert_eq!(check_load(true, Some(2), 3, true), RefuseRollback);
        assert_eq!(check_load(true, Some(3), 3, true), UseSealed);
        assert_eq!(check_load(true, Some(0), 0, false), UseSealed, "a state sealed before generations existed");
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
