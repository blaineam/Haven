//! Custom emoji, GIF reactions and emoji packs.
//!
//! Reactions are free-form strings on the wire (`EventKind::Reaction { emoji }`), so custom emoji
//! and GIF reactions need no new event kind — only a shared grammar every client agrees on:
//!
//! * Unicode emoji — anything else short (unchanged behaviour).
//! * Custom emoji — `:name#ref8:` (`name` = `[a-z0-9_-]{1,32}`, `ref8` = first 8 hex chars of the
//!   image's content ref, which pins *which* image is meant so two packs' `:party:` can't collide).
//! * GIF reaction — `gif:<contentref>` (a media content-ref, hex/base32 characters only).
//!
//! A relay (or circle) emoji **pack** is a [`PackManifest`] signed by a per-pack Ed25519 key; the
//! pack id is the key's fingerprint, so a client that learned the id from the sealed relay announce
//! can verify a manifest fetched over any (even untrusted) transport.

use ed25519_dalek::{Signer, SigningKey, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};

/// Largest reaction string accepted (Unicode ZWJ sequences stay far below this).
pub const MAX_REACTION_LEN: usize = 96;
/// Size caps, bytes. A reaction-sized GIF vs one attached to a comment / reply.
pub const MAX_GIF_REACTION_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_GIF_COMMENT_BYTES: u64 = 16 * 1024 * 1024;
/// Emoji image caps (static / animated), pixel edge, and entries per pack.
pub const MAX_EMOJI_STATIC_BYTES: u64 = 256 * 1024;
pub const MAX_EMOJI_ANIMATED_BYTES: u64 = MAX_GIF_REACTION_BYTES;
pub const MAX_EMOJI_EDGE_PX: u32 = 256;
pub const MAX_PACK_ENTRIES: usize = 500;

/// A parsed reaction string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reaction<'a> {
    Unicode(&'a str),
    Custom { name: &'a str, ref8: &'a str },
    Gif { content_ref: &'a str },
}

pub fn valid_name(n: &str) -> bool {
    (1..=32).contains(&n.len())
        && n.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-')
}

fn ref_chars(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// Parse and validate a reaction string; `None` = malformed (clients drop it).
pub fn parse_reaction(s: &str) -> Option<Reaction<'_>> {
    if s.is_empty() || s.len() > MAX_REACTION_LEN || s.chars().any(|c| c.is_control()) {
        return None;
    }
    if let Some(rest) = s.strip_prefix("gif:") {
        return (ref_chars(rest) && rest.len() <= 80).then_some(Reaction::Gif { content_ref: rest });
    }
    if s.starts_with(':') {
        let inner = s.strip_prefix(':')?.strip_suffix(':')?;
        let (name, ref8) = inner.split_once('#')?;
        let ok8 = ref8.len() == 8 && ref8.bytes().all(|b| b.is_ascii_hexdigit());
        return (valid_name(name) && ok8).then_some(Reaction::Custom { name, ref8 });
    }
    Some(Reaction::Unicode(s))
}

pub fn valid_reaction(s: &str) -> bool {
    parse_reaction(s).is_some()
}

/// Build the wire string for a custom emoji from its name and content ref.
pub fn custom_reaction(name: &str, content_ref: &str) -> Option<String> {
    let hex: String = content_ref.chars().filter(|c| c.is_ascii_hexdigit()).take(8).collect();
    (valid_name(name) && hex.len() == 8).then(|| format!(":{name}#{}:", hex.to_ascii_lowercase()))
}

/// One image in a pack.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PackEntry {
    pub name: String,
    #[serde(rename = "ref")]
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
}

impl PackEntry {
    /// Does this entry respect the size/shape caps?
    pub fn within_caps(&self) -> bool {
        let cap = if self.animated { MAX_EMOJI_ANIMATED_BYTES } else { MAX_EMOJI_STATIC_BYTES };
        valid_name(&self.name)
            && ref_chars(&self.content_ref)
            && self.bytes > 0
            && self.bytes <= cap
            && (1..=MAX_EMOJI_EDGE_PX).contains(&self.w)
            && (1..=MAX_EMOJI_EDGE_PX).contains(&self.h)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PackManifest {
    pub v: u32,
    pub name: String,
    /// Monotonic; a client keeps the highest verified revision.
    pub rev: u64,
    pub entries: Vec<PackEntry>,
}

/// A manifest plus its detached signature, as stored at `haven/emoji/<pack-id>`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SignedPack {
    pub manifest: PackManifest,
    pub pubkey: String, // hex(32)
    pub sig: String,    // hex(64)
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum PackError {
    #[error("pack id does not match the signing key")]
    WrongId,
    #[error("bad signature")]
    BadSignature,
    #[error("malformed pack")]
    Malformed,
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn unhex<const N: usize>(s: &str) -> Option<[u8; N]> {
    if s.len() != N * 2 {
        return None;
    }
    let mut out = [0u8; N];
    for i in 0..N {
        out[i] = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(out)
}

/// Pack id = first 16 hex of blake3(pubkey) — what the relay announce carries.
pub fn pack_id(pubkey: &[u8; 32]) -> String {
    hex(&blake3::hash(pubkey).as_bytes()[..8])
}

const DOMAIN: &[u8] = b"haven/emoji-pack/v1\0";

fn signing_bytes(m: &PackManifest) -> Vec<u8> {
    let mut v = DOMAIN.to_vec();
    v.extend(serde_json::to_vec(m).unwrap_or_default());
    v
}

/// Sign a manifest with the pack's key.
pub fn sign_pack(key: &SigningKey, manifest: PackManifest) -> SignedPack {
    let sig = key.sign(&signing_bytes(&manifest));
    SignedPack {
        manifest,
        pubkey: hex(key.verifying_key().as_bytes()),
        sig: hex(&sig.to_bytes()),
    }
}

/// Verify a fetched pack against the id learned from the announce. Entries over cap are dropped
/// (a valid signature does not license an oversized or malformed image).
pub fn verify_pack(expected_id: &str, p: &SignedPack) -> Result<PackManifest, PackError> {
    let pk: [u8; 32] = unhex(&p.pubkey).ok_or(PackError::Malformed)?;
    if pack_id(&pk) != expected_id {
        return Err(PackError::WrongId);
    }
    let vk = VerifyingKey::from_bytes(&pk).map_err(|_| PackError::Malformed)?;
    let sig_bytes: [u8; 64] = unhex(&p.sig).ok_or(PackError::Malformed)?;
    let sig = ed25519_dalek::Signature::from_bytes(&sig_bytes);
    vk.verify(&signing_bytes(&p.manifest), &sig).map_err(|_| PackError::BadSignature)?;
    let mut m = p.manifest.clone();
    m.entries.retain(PackEntry::within_caps);
    m.entries.truncate(MAX_PACK_ENTRIES);
    let mut seen = std::collections::HashSet::new();
    m.entries.retain(|e| seen.insert(e.name.clone()));
    Ok(m)
}

/// One custom emoji in a circle's shared set.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CircleEmoji {
    pub name: String,
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
    /// Author (node hex) — only they may remove or replace it.
    pub author: String,
    /// The `:name#ref8:` reaction / inline-token string for this emoji.
    pub token: String,
}

/// Fold a circle's `EmojiAdd` / `EmojiRemove` events into its current set, oldest first.
/// Rules: first claim of a name wins; its author may replace or remove it; over-cap or malformed
/// entries are ignored; the set is bounded by [`MAX_PACK_ENTRIES`]. Pure and deterministic, so
/// every device derives the same set from the same log.
pub fn circle_emoji(events: &[crate::social::Event]) -> Vec<CircleEmoji> {
    use crate::social::EventKind;
    let mut order: Vec<&crate::social::Event> = events
        .iter()
        .filter(|e| matches!(e.kind, EventKind::EmojiAdd { .. } | EventKind::EmojiRemove { .. }))
        .collect();
    order.sort_by(|a, b| a.created_at.cmp(&b.created_at).then(a.id.cmp(&b.id)));
    let mut set: Vec<CircleEmoji> = Vec::new();
    for e in order {
        match &e.kind {
            EventKind::EmojiAdd { name, content_ref, animated, w, h, bytes } => {
                let entry = PackEntry { name: name.clone(), content_ref: content_ref.clone(), animated: *animated, w: *w, h: *h, bytes: *bytes };
                let Some(token) = custom_reaction(name, content_ref) else { continue };
                if !entry.within_caps() {
                    continue;
                }
                let new = CircleEmoji { name: name.clone(), content_ref: content_ref.clone(), animated: *animated, w: *w, h: *h, bytes: *bytes, author: e.author.clone(), token };
                match set.iter().position(|x| &x.name == name) {
                    Some(i) if set[i].author == e.author => set[i] = new,
                    Some(_) => {}
                    None if set.len() < MAX_PACK_ENTRIES => set.push(new),
                    None => {}
                }
            }
            EventKind::EmojiRemove { name } => set.retain(|x| !(&x.name == name && x.author == e.author)),
            _ => {}
        }
    }
    set.sort_by(|a, b| a.name.cmp(&b.name));
    set
}


// ── image sniffing ────────────────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageFormat {
    Png,
    Gif,
    Webp,
    Jpeg,
}

/// What the header of an image says — enough to enforce the size caps and to know whether it moves.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImageInfo {
    pub format: ImageFormat,
    pub w: u32,
    pub h: u32,
    /// More than one frame (animated GIF / APNG / animated WebP).
    pub animated: bool,
}

fn u16le(b: &[u8], i: usize) -> Option<u32> {
    Some(u16::from_le_bytes([*b.get(i)?, *b.get(i + 1)?]) as u32)
}
fn u24le(b: &[u8], i: usize) -> Option<u32> {
    Some(*b.get(i)? as u32 | (*b.get(i + 1)? as u32) << 8 | (*b.get(i + 2)? as u32) << 16)
}
fn u32be(b: &[u8], i: usize) -> Option<u32> {
    Some(u32::from_be_bytes([*b.get(i)?, *b.get(i + 1)?, *b.get(i + 2)?, *b.get(i + 3)?]))
}

/// Read dimensions and animation from the first bytes of a PNG, GIF, WebP or JPEG. `None` for
/// anything else (or a truncated header) — callers must reject, never guess.
pub fn sniff_image(b: &[u8]) -> Option<ImageInfo> {
    if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        let (w, h) = (u32be(b, 16)?, u32be(b, 20)?);
        // An APNG has an `acTL` chunk before the first `IDAT`.
        let mut i = 8;
        let mut animated = false;
        while i + 8 <= b.len() {
            let len = u32be(b, i)? as usize;
            match b.get(i + 4..i + 8)? {
                b"acTL" => { animated = true; break; }
                b"IDAT" => break,
                _ => {}
            }
            i = i.checked_add(12)?.checked_add(len)?;
        }
        return Some(ImageInfo { format: ImageFormat::Png, w, h, animated });
    }
    if b.starts_with(b"GIF87a") || b.starts_with(b"GIF89a") {
        let (w, h) = (u16le(b, 6)?, u16le(b, 8)?);
        // Count image descriptors by walking the blocks; two frames = animated.
        let flags = *b.get(10)?;
        let mut i = 13usize;
        if flags & 0x80 != 0 { i += 3 * (1usize << ((flags & 7) + 1)); }
        let mut frames = 0;
        while i < b.len() && frames < 2 {
            match b[i] {
                0x21 => { // extension: label, then sub-blocks
                    i += 2;
                    while i < b.len() && b[i] != 0 { i += b[i] as usize + 1; }
                    i += 1;
                }
                0x2C => {
                    frames += 1;
                    let lf = *b.get(i + 9)?;
                    i += 10;
                    if lf & 0x80 != 0 { i += 3 * (1usize << ((lf & 7) + 1)); }
                    i += 1; // LZW min code size
                    while i < b.len() && b[i] != 0 { i += b[i] as usize + 1; }
                    i += 1;
                }
                _ => break, // trailer or garbage
            }
        }
        return Some(ImageInfo { format: ImageFormat::Gif, w, h, animated: frames >= 2 });
    }
    if b.len() >= 16 && &b[0..4] == b"RIFF" && &b[8..12] == b"WEBP" {
        match &b[12..16] {
            b"VP8X" => {
                let animated = b.get(20)? & 0x02 != 0;
                return Some(ImageInfo { format: ImageFormat::Webp, w: u24le(b, 24)? + 1, h: u24le(b, 27)? + 1, animated });
            }
            b"VP8L" => {
                let v = u32::from_le_bytes([*b.get(21)?, *b.get(22)?, *b.get(23)?, *b.get(24)?]);
                return Some(ImageInfo { format: ImageFormat::Webp, w: (v & 0x3FFF) + 1, h: ((v >> 14) & 0x3FFF) + 1, animated: false });
            }
            b"VP8 " => {
                return Some(ImageInfo { format: ImageFormat::Webp, w: u16le(b, 26)? & 0x3FFF, h: u16le(b, 28)? & 0x3FFF, animated: false });
            }
            _ => return None,
        }
    }
    if b.starts_with(&[0xFF, 0xD8]) {
        let mut i = 2;
        while i + 9 < b.len() {
            if b[i] != 0xFF { i += 1; continue; }
            let m = b[i + 1];
            if (0xC0..=0xCF).contains(&m) && !matches!(m, 0xC4 | 0xC8 | 0xCC) {
                let h = u32::from_be_bytes([0, 0, b[i + 5], b[i + 6]]);
                let w = u32::from_be_bytes([0, 0, b[i + 7], b[i + 8]]);
                return Some(ImageInfo { format: ImageFormat::Jpeg, w, h, animated: false });
            }
            if m == 0xD8 || (0xD0..=0xD7).contains(&m) || m == 0x01 { i += 2; continue; }
            i += 2 + u16::from_be_bytes([b[i + 2], b[i + 3]]) as usize;
        }
    }
    None
}

/// The content ref of a pack image: the full BLAKE3 hex of its bytes, so a client can verify what a
/// relay served before showing it (images in a relay pack are public, not circle-sealed).
pub fn image_ref(bytes: &[u8]) -> String {
    hex(blake3::hash(bytes).as_bytes())
}

/// Build a verified pack entry from an image file's bytes (the operator CLI and tests use this).
pub fn entry_for_image(name: &str, bytes: &[u8]) -> Result<PackEntry, &'static str> {
    if !valid_name(name) {
        return Err("name must be 1-32 characters of a-z, 0-9, _ or -");
    }
    let info = sniff_image(bytes).ok_or("not a PNG, GIF, WebP or JPEG image")?;
    let e = PackEntry { name: name.into(), content_ref: image_ref(bytes), animated: info.animated, w: info.w, h: info.h, bytes: bytes.len() as u64 };
    if !e.within_caps() {
        return Err(if info.animated { "animated emoji must be at most 256x256 px and 2 MB" } else { "emoji must be at most 256x256 px and 256 KB" });
    }
    Ok(e)
}

/// Does `bytes` hash to the ref a pack entry names?
pub fn image_matches_ref(bytes: &[u8], content_ref: &str) -> bool {
    image_ref(bytes) == content_ref
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> SigningKey {
        SigningKey::from_bytes(&[7u8; 32])
    }
    fn entry(name: &str) -> PackEntry {
        PackEntry { name: name.into(), content_ref: "abcdef0123456789".into(), animated: false, w: 64, h: 64, bytes: 1000 }
    }
    fn manifest() -> PackManifest {
        PackManifest { v: 1, name: "team".into(), rev: 1, entries: vec![entry("party-parrot"), entry("shipit")] }
    }

    #[test]
    fn parses_the_three_shapes() {
        assert_eq!(parse_reaction("❤️"), Some(Reaction::Unicode("❤️")));
        assert_eq!(parse_reaction(":shipit#abcdef01:"), Some(Reaction::Custom { name: "shipit", ref8: "abcdef01" }));
        assert_eq!(parse_reaction("gif:abcDEF_-12"), Some(Reaction::Gif { content_ref: "abcDEF_-12" }));
    }

    #[test]
    fn rejects_malformed() {
        for bad in ["", ":x:", ":Bad#abcdef01:", ":ok#zzzzzzzz:", ":ok#abcdef0:", "gif:", "gif:a b", "a\nb", &"x".repeat(97)] {
            assert!(!valid_reaction(bad), "{bad:?} should be rejected");
        }
    }

    #[test]
    fn builds_custom_from_ref() {
        assert_eq!(custom_reaction("ship", "ABCDEF0123").as_deref(), Some(":ship#abcdef01:"));
        assert_eq!(custom_reaction("Ship", "ABCDEF0123"), None);
        assert!(valid_reaction(&custom_reaction("a_b-c", "00ff00ff").unwrap()));
    }

    #[test]
    fn signed_pack_round_trips() {
        let k = key();
        let id = pack_id(k.verifying_key().as_bytes());
        let p = sign_pack(&k, manifest());
        assert_eq!(verify_pack(&id, &p).unwrap().entries.len(), 2);
    }

    #[test]
    fn tamper_and_wrong_id_fail() {
        let k = key();
        let id = pack_id(k.verifying_key().as_bytes());
        let mut p = sign_pack(&k, manifest());
        p.manifest.entries[0].content_ref = "deadbeefdeadbeef".into();
        assert_eq!(verify_pack(&id, &p), Err(PackError::BadSignature));
        let good = sign_pack(&k, manifest());
        assert_eq!(verify_pack("0000000000000000", &good), Err(PackError::WrongId));
        // A different key signing a pack that claims our id.
        let other = SigningKey::from_bytes(&[9u8; 32]);
        assert_eq!(verify_pack(&id, &sign_pack(&other, manifest())), Err(PackError::WrongId));
    }

    #[test]
    fn oversize_and_duplicate_entries_dropped() {
        let k = key();
        let id = pack_id(k.verifying_key().as_bytes());
        let mut m = manifest();
        let mut big = entry("big");
        big.bytes = MAX_EMOJI_STATIC_BYTES + 1;
        let mut huge = entry("huge");
        huge.w = 1024;
        let mut anim = entry("anim");
        anim.animated = true;
        anim.bytes = MAX_EMOJI_ANIMATED_BYTES;
        m.entries.extend([big, huge, anim, entry("shipit")]);
        let out = verify_pack(&id, &sign_pack(&k, m)).unwrap();
        let names: Vec<_> = out.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, ["party-parrot", "shipit", "anim"]);
    }

    fn add(author: u8, t: u64, name: &str, r: &str) -> crate::social::Event {
        use crate::social::{Event, EventKind};
        Event::new(&[author; 32], t, EventKind::EmojiAdd { name: name.into(), content_ref: r.into(), animated: false, w: 64, h: 64, bytes: 900 })
    }

    #[test]
    fn circle_set_first_claim_wins_author_replaces_and_removes() {
        use crate::social::{Event, EventKind};
        let evs = vec![
            add(1, 10, "party", "aaaaaaaa11"),
            add(2, 20, "party", "bbbbbbbb22"), // someone else claiming the name: ignored
            add(2, 30, "shipit", "cccccccc33"),
            add(1, 40, "party", "dddddddd44"),  // author replaces
        ];
        let set = circle_emoji(&evs);
        assert_eq!(set.iter().map(|e| (e.name.as_str(), e.content_ref.as_str())).collect::<Vec<_>>(),
                   [("party", "dddddddd44"), ("shipit", "cccccccc33")]);
        assert_eq!(set[0].token, ":party#dddddddd:");
        // Only the adder can remove.
        let mut evs2 = evs.clone();
        evs2.push(Event::new(&[1; 32], 50, EventKind::EmojiRemove { name: "shipit".into() }));
        assert_eq!(circle_emoji(&evs2).len(), 2);
        evs2.push(Event::new(&[2; 32], 60, EventKind::EmojiRemove { name: "shipit".into() }));
        assert_eq!(circle_emoji(&evs2).len(), 1);
    }

    #[test]
    fn circle_set_ignores_bad_names_and_oversize() {
        use crate::social::{Event, EventKind};
        let bad_name = add(1, 10, "Bad Name", "aaaaaaaa11");
        let big = Event::new(&[1; 32], 11, EventKind::EmojiAdd { name: "big".into(), content_ref: "aaaaaaaa11".into(), animated: false, w: 64, h: 64, bytes: MAX_EMOJI_STATIC_BYTES + 1 });
        let anim = Event::new(&[1; 32], 12, EventKind::EmojiAdd { name: "wave".into(), content_ref: "eeeeeeee55".into(), animated: true, w: 128, h: 128, bytes: MAX_EMOJI_ANIMATED_BYTES });
        let set = circle_emoji(&[bad_name, big, anim]);
        assert_eq!(set.len(), 1);
        assert!(set[0].animated && set[0].name == "wave");
    }

    fn png(w: u32, h: u32, apng: bool) -> Vec<u8> {
        let mut v = b"\x89PNG\r\n\x1a\n".to_vec();
        v.extend([0, 0, 0, 13]); v.extend(b"IHDR"); v.extend(w.to_be_bytes()); v.extend(h.to_be_bytes()); v.extend([8, 6, 0, 0, 0, 0, 0, 0, 0]);
        if apng { v.extend([0, 0, 0, 8]); v.extend(b"acTL"); v.extend([0; 8]); v.extend([0; 4]); }
        v.extend([0, 0, 0, 0]); v.extend(b"IDAT"); v.extend([0; 4]);
        v
    }

    #[test]
    fn sniffs_png_and_apng() {
        let i = sniff_image(&png(64, 32, false)).unwrap();
        assert_eq!((i.format, i.w, i.h, i.animated), (ImageFormat::Png, 64, 32, false));
        assert!(sniff_image(&png(64, 32, true)).unwrap().animated);
    }

    #[test]
    fn sniffs_gif_frames() {
        // 4x3, no global palette, one or two 1x1 image descriptors.
        let mut g = b"GIF89a".to_vec();
        g.extend([4, 0, 3, 0, 0, 0, 0]);
        let frame = [0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 1, 0, 0];
        g.extend(frame);
        assert!(!sniff_image(&g).unwrap().animated);
        g.extend(frame);
        g.push(0x3B);
        let i = sniff_image(&g).unwrap();
        assert_eq!((i.w, i.h, i.animated), (4, 3, true));
    }

    #[test]
    fn sniffs_webp_vp8x_animation_flag() {
        let mut w = b"RIFF".to_vec();
        w.extend([0; 4]); w.extend(b"WEBPVP8X"); w.extend([10, 0, 0, 0]);
        w.extend([0x02, 0, 0, 0]);            // flags: animation
        w.extend([127, 0, 0, 63, 0, 0]);      // canvas 128 x 64
        let i = sniff_image(&w).unwrap();
        assert_eq!((i.format, i.w, i.h, i.animated), (ImageFormat::Webp, 128, 64, true));
        assert!(sniff_image(b"not an image at all").is_none());
        assert!(sniff_image(&png(1, 1, false)[..10]).is_none(), "truncated header");
    }

    #[test]
    fn entry_for_image_enforces_caps_and_hashes() {
        let ok = entry_for_image("blob", &png(64, 64, false)).unwrap();
        assert_eq!(ok.content_ref.len(), 64);
        assert!(image_matches_ref(&png(64, 64, false), &ok.content_ref));
        assert!(!image_matches_ref(&png(65, 64, false), &ok.content_ref));
        assert!(entry_for_image("blob", &png(512, 64, false)).is_err());
        assert!(entry_for_image("Bad", &png(64, 64, false)).is_err());
        assert!(entry_for_image("x", b"junk").is_err());
    }

    #[test]
    fn sniffs_real_encoder_output() {
        // Written by the QA harness's encoders and decoded by Pillow (3 frames, loops forever / 64x48 PNG).
        let g = sniff_image(include_bytes!("../tests/fixtures/anim3.gif")).unwrap();
        assert_eq!((g.format, g.w, g.h, g.animated), (ImageFormat::Gif, 32, 16, true));
        let p = sniff_image(include_bytes!("../tests/fixtures/static64x48.png")).unwrap();
        assert_eq!((p.format, p.w, p.h, p.animated), (ImageFormat::Png, 64, 48, false));
    }
}
