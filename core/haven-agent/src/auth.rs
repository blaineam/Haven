//! The bearer token: made here, shown once, kept only as a SHA-256 hash, compared in constant time.
//!
//! The token is 256 random bits, so a plain (unsalted, fast) hash is as strong as it needs to be: there is
//! nothing to guess and nothing to precompute. The plaintext exists only in the output of `token new`
//! and in the request that carries it; it never goes in a file, argument, environment variable or log.

use std::path::{Path, PathBuf};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

pub const PREFIX: &str = "hva_";

#[derive(Serialize, Deserialize)]
struct Stored {
    /// Lowercase hex SHA-256 of the token.
    hash: String,
    created_at: u64,
}

#[derive(Clone)]
pub struct TokenStore {
    file: PathBuf,
}

fn hash(token: &str) -> [u8; 32] {
    Sha256::digest(token.as_bytes()).into()
}

impl TokenStore {
    pub fn new(dir: &Path) -> Self {
        Self { file: dir.join("agent-token.json") }
    }

    /// Make a new token, replacing any earlier one (which stops working at once). Returns the plaintext;
    /// this is the only time it exists outside the caller's hands.
    pub fn create(&self, now: u64) -> std::io::Result<String> {
        let mut raw = [0u8; 32];
        rand::Rng::fill_bytes(&mut rand::rng(), &mut raw);
        let token = format!("{PREFIX}{}", base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(raw));
        let stored = Stored { hash: hex::encode(hash(&token)), created_at: now };
        if let Some(dir) = self.file.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = self.file.with_extension("tmp");
        {
            use std::io::Write;
            let mut f = std::fs::File::create(&tmp)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                f.set_permissions(std::fs::Permissions::from_mode(0o600))?;
            }
            f.write_all(&serde_json::to_vec(&stored).unwrap())?;
            f.sync_all()?;
        }
        std::fs::rename(&tmp, &self.file)?;
        Ok(token)
    }

    pub fn exists(&self) -> bool {
        self.stored().is_some()
    }

    fn stored(&self) -> Option<[u8; 32]> {
        let s: Stored = serde_json::from_slice(&std::fs::read(&self.file).ok()?).ok()?;
        hex::decode(s.hash).ok()?.try_into().ok()
    }

    /// Is `presented` the current token? Constant time in the token's content; with no token made, nothing passes.
    pub fn verify(&self, presented: &str) -> bool {
        let Some(want) = self.stored() else { return false };
        let got = hash(presented);
        bool::from(want.ct_eq(&got))
    }

    /// Read the `Authorization` header value (`Bearer <token>`).
    pub fn bearer(header: Option<&str>) -> Option<&str> {
        let h = header?.trim();
        let (scheme, rest) = h.split_once(' ')?;
        if !scheme.eq_ignore_ascii_case("bearer") {
            return None;
        }
        let t = rest.trim();
        (!t.is_empty() && t.len() <= 256).then_some(t)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("haven-agent-a-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn a_token_works_until_a_new_one_is_made_and_is_stored_only_as_a_hash() {
        let d = dir("hash");
        let s = TokenStore::new(&d);
        assert!(!s.verify("anything"), "no token made: nothing passes");
        let t = s.create(1).unwrap();
        assert!(t.starts_with(PREFIX) && t.len() > 40);
        assert!(s.verify(&t));
        assert!(!s.verify(&format!("{t}x")) && !s.verify("") && !s.verify("hva_wrong"));
        let on_disk = std::fs::read_to_string(d.join("agent-token.json")).unwrap();
        assert!(!on_disk.contains(&t), "the plaintext is never written");
        assert!(on_disk.contains(&hex::encode(hash(&t))));
        let t2 = s.create(2).unwrap();
        assert!(!s.verify(&t) && s.verify(&t2), "making a token revokes the old one");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(d.join("agent-token.json")).unwrap().permissions().mode() & 0o077, 0);
        }
    }

    #[test]
    fn the_bearer_header_is_read_strictly() {
        assert_eq!(TokenStore::bearer(Some("Bearer abc")), Some("abc"));
        assert_eq!(TokenStore::bearer(Some("bearer   abc ")), Some("abc"));
        assert_eq!(TokenStore::bearer(Some("Basic abc")), None);
        assert_eq!(TokenStore::bearer(Some("Bearer ")), None);
        assert_eq!(TokenStore::bearer(None), None);
        assert_eq!(TokenStore::bearer(Some(&format!("Bearer {}", "a".repeat(300)))), None);
    }
}
