//! Known-answer tests pinning the hash / KDF / seed-derivation bytes across dependency majors
//! (sha2 0.10 → 0.11, hkdf 0.12 → 0.13, rand 0.8 → 0.10). Vectors for SHA-256 / HKDF are the
//! published FIPS 180-4 and RFC 5869 ones; the `golden_*` values were captured from the
//! PRE-migration tree (sha2 0.10.9 / hkdf 0.12.4 / rand 0.8) and must never change: they are
//! what makes a seed-restored identity and a persisted TreeKEM node key come back identical.

use haven_p2p::identity::Identity;
use haven_p2p::treekem::node_keypair;
use hkdf::Hkdf;
use sha2::{Digest, Sha256};

fn hx(b: &[u8]) -> String {
    hex::encode(b)
}

#[test]
fn sha256_fips_vectors() {
    assert_eq!(hx(&Sha256::digest(b"")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(hx(&Sha256::digest(b"abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    assert_eq!(
        hx(&Sha256::digest(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    // Incremental update == one-shot (the pattern most call sites use).
    let mut h = Sha256::new();
    h.update(b"a");
    h.update(b"bc");
    assert_eq!(hx(&h.finalize()), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    // `.into()` to a plain array (relay sig.rs idiom).
    let arr: [u8; 32] = Sha256::digest(b"abc").into();
    assert_eq!(arr[0], 0xba);
}

#[test]
fn hkdf_sha256_rfc5869_case1() {
    let ikm = [0x0bu8; 22];
    let salt: Vec<u8> = (0x00..=0x0c).collect();
    let info: Vec<u8> = (0xf0..=0xf9).collect();
    let hk = Hkdf::<Sha256>::new(Some(&salt), &ikm);
    let mut okm = [0u8; 42];
    hk.expand(&info, &mut okm).unwrap();
    assert_eq!(
        hx(&okm),
        "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
    );
    // from_prk path (treekem.rs uses it).
    let mut prk = [0u8; 32];
    prk.copy_from_slice(&hex::decode("077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5").unwrap());
    let hk2 = Hkdf::<Sha256>::from_prk(&prk).unwrap();
    let mut okm2 = [0u8; 42];
    hk2.expand(&info, &mut okm2).unwrap();
    assert_eq!(okm, okm2);
}

const GOLDEN_IDENTITY: &str = "fd7385c8a37b6973a589a2598085585b06bd9e28b2a8218418a74e731afd8e56";
const GOLDEN_NODE: &str = "2e1897fe22fca1e11788075ce1fd2ad2db81f4e9b0732dee5a756823b43c2478";

fn identity_fingerprint() -> String {
    let id = Identity::from_seed(&[0x11u8; 32]);
    let mut h = Sha256::new();
    h.update(id.public().to_bytes());
    h.update(id.node_secret_bytes());
    h.update(id.self_sync_key());
    h.update(id.sign_ed25519_only(b"haven-kat"));
    hx(&h.finalize())
}

fn node_fingerprint() -> String {
    let kp = node_keypair(&[0x07u8; 32]);
    let mut h = Sha256::new();
    h.update(kp.kem_x);
    h.update(kp.kem_pq);
    hx(&h.finalize())
}

#[test]
fn golden_seed_derivations_are_byte_stable() {
    let (a, b) = (identity_fingerprint(), node_fingerprint());
    println!("IDENTITY={a}\nNODE={b}");
    assert_eq!(a, GOLDEN_IDENTITY);
    assert_eq!(b, GOLDEN_NODE);
}

#[test]
fn os_rng_is_not_constant_and_fills_everything() {
    // Two fresh identities must differ (OS CSPRNG, not a fixed/zero source) and a 32-byte draw
    // must not be all zero.
    let a = Identity::generate().secret_seed();
    let b = Identity::generate().secret_seed();
    assert_ne!(a, b);
    assert_ne!(a, [0u8; 32]);
}
