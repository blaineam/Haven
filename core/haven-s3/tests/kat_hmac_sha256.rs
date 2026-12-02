//! Known-answer pins across hmac 0.12 → 0.13 / sha2 0.10 → 0.11 (RFC 4231 case 1/2, FIPS 180-4).
use hmac::{Hmac, KeyInit, Mac};
use sha2::{Digest, Sha256};

#[test]
fn hmac_sha256_rfc4231() {
    let mut m = Hmac::<Sha256>::new_from_slice(&[0x0b; 20]).unwrap();
    m.update(b"Hi There");
    assert_eq!(
        hex::encode(m.finalize().into_bytes()),
        "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
    );
    let mut m = Hmac::<Sha256>::new_from_slice(b"Jefe").unwrap();
    m.update(b"what do ya want for nothing?");
    assert_eq!(
        hex::encode(m.finalize().into_bytes()),
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
    );
}

#[test]
fn sha256_hex_matches_fips() {
    assert_eq!(
        hex::encode(Sha256::digest(b"abc")),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
}
