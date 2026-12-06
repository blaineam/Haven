//! `haven-relay emoji` — curate the relay's shared custom-emoji pack.
//!
//!   haven-relay emoji init   [--name NAME] [--data DIR]   create the pack key; prints the pack id
//!   haven-relay emoji add    NAME FILE [--data DIR]        add (or replace) an emoji from an image
//!   haven-relay emoji rm     NAME [--data DIR]             remove an emoji
//!   haven-relay emoji list   [--data DIR]                  show the pack
//!
//! The pack lives in the relay's own store, inside the `haven/` namespace its HTTP interface already
//! serves read-only to the members it serves (a request signed by a member's device key; PUT and
//! LIST are refused — only this CLI, on the relay's own disk, ever writes the pack):
//!
//!   haven/emoji/index              {"packs":["<id>"]}
//!   haven/emoji/<id>               the signed manifest (`haven_p2p::emoji::SignedPack`)
//!   haven/emoji/<id>.img/<ref>     the image bytes, `<ref>` = the BLAKE3 hex of those bytes
//!
//! Images are visible to every member of the relay (custom emoji are not secrets), so they are
//! not circle-sealed; clients verify the manifest signature against the pack id and each image
//! against its ref before drawing anything. The signing key stays in `<data>/emoji_pack.key`
//! (0600) and never leaves the machine.

use anyhow::{anyhow, bail, Context, Result};
use ed25519_dalek::SigningKey;
use haven_p2p::emoji::{entry_for_image, pack_id, sign_pack, PackManifest, SignedPack};
use std::path::{Path, PathBuf};

pub fn cli(args: &[String]) -> Result<()> {
    let data = flag(args, "--data").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(crate::config::default_data_dir()));
    let pos = positional(args);
    match pos.first().map(String::as_str) {
        Some("init") => {
            let id = init(&data, flag(args, "--name").as_deref().unwrap_or("Relay emoji"))?;
            println!("pack id {id}");
            Ok(())
        }
        Some("add") => {
            let (name, file) = match (pos.get(1), pos.get(2)) {
                (Some(n), Some(f)) => (n, f),
                _ => bail!("usage: haven-relay emoji add NAME FILE"),
            };
            let e = add(&data, name, Path::new(file))?;
            println!(":{}: added ({}×{}{}, {} bytes)", e.name, e.w, e.h, if e.animated { ", animated" } else { "" }, e.bytes);
            Ok(())
        }
        Some("rm") | Some("remove") => {
            let name = pos.get(1).ok_or_else(|| anyhow!("usage: haven-relay emoji rm NAME"))?;
            remove(&data, name)?;
            println!(":{name}: removed");
            Ok(())
        }
        Some("list") => {
            for e in list(&data)? {
                println!(":{}:\t{}×{}{}\t{} bytes", e.name, e.w, e.h, if e.animated { "\tanimated" } else { "" }, e.bytes);
            }
            Ok(())
        }
        _ => bail!("usage: haven-relay emoji init [--name N] | add NAME FILE | rm NAME | list  [--data DIR]"),
    }
}

fn flag(args: &[String], f: &str) -> Option<String> {
    args.iter().position(|a| a == f).and_then(|i| args.get(i + 1).cloned())
}

fn positional(args: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i].starts_with("--") { i += 2 } else { out.push(args[i].clone()); i += 1 }
    }
    out
}

fn key_path(data: &Path) -> PathBuf { data.join("emoji_pack.key") }
fn store(data: &Path) -> PathBuf { data.join("store").join("haven").join("emoji") }

fn load_key(data: &Path) -> Result<SigningKey> {
    let hex = std::fs::read_to_string(key_path(data)).context("no emoji pack yet — run `haven-relay emoji init`")?;
    let bytes = hex_decode(hex.trim()).ok_or_else(|| anyhow!("emoji_pack.key is not a 32-byte hex seed"))?;
    Ok(SigningKey::from_bytes(&bytes))
}

fn hex_decode(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 { return None; }
    let mut out = [0u8; 32];
    for i in 0..32 { out[i] = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?; }
    Some(out)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(p) = path.parent() { std::fs::create_dir_all(p)?; }
    let tmp = path.with_extension("part");
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

pub fn init(data: &Path, name: &str) -> Result<String> {
    std::fs::create_dir_all(data)?;
    let kp = key_path(data);
    let key = if kp.exists() {
        load_key(data)?
    } else {
        let mut seed = [0u8; 32];
        rand::fill(&mut seed);
        let hex: String = seed.iter().map(|b| format!("{b:02x}")).collect();
        std::fs::write(&kp, format!("{hex}\n"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&kp, std::fs::Permissions::from_mode(0o600))?;
        }
        SigningKey::from_bytes(&seed)
    };
    let id = pack_id(key.verifying_key().as_bytes());
    if !store(data).join(&id).exists() {
        publish(data, &key, PackManifest { v: 1, name: name.into(), rev: 1, entries: vec![] })?;
    }
    Ok(id)
}

fn current(data: &Path, key: &SigningKey) -> Result<PackManifest> {
    let id = pack_id(key.verifying_key().as_bytes());
    let raw = std::fs::read(store(data).join(&id)).context("pack missing — run `haven-relay emoji init`")?;
    let sp: SignedPack = serde_json::from_slice(&raw)?;
    haven_p2p::emoji::verify_pack(&id, &sp).map_err(|e| anyhow!("stored pack failed verification: {e}"))
}

fn publish(data: &Path, key: &SigningKey, m: PackManifest) -> Result<()> {
    let id = pack_id(key.verifying_key().as_bytes());
    let signed = sign_pack(key, m);
    write_atomic(&store(data).join(&id), &serde_json::to_vec(&signed)?)?;
    write_atomic(&store(data).join("index"), serde_json::json!({ "packs": [id] }).to_string().as_bytes())?;
    Ok(())
}

pub fn add(data: &Path, name: &str, file: &Path) -> Result<haven_p2p::emoji::PackEntry> {
    let key = load_key(data)?;
    let bytes = std::fs::read(file).with_context(|| format!("reading {}", file.display()))?;
    let entry = entry_for_image(name, &bytes).map_err(|e| anyhow!(e))?;
    let id = pack_id(key.verifying_key().as_bytes());
    let mut m = current(data, &key)?;
    if m.entries.len() >= haven_p2p::emoji::MAX_PACK_ENTRIES && !m.entries.iter().any(|e| e.name == name) {
        bail!("the pack is full ({} emoji)", haven_p2p::emoji::MAX_PACK_ENTRIES);
    }
    write_atomic(&store(data).join(format!("{id}.img")).join(&entry.content_ref), &bytes)?;
    m.entries.retain(|e| e.name != name);
    m.entries.push(entry.clone());
    m.entries.sort_by(|a, b| a.name.cmp(&b.name));
    m.rev += 1;
    publish(data, &key, m)?;
    Ok(entry)
}

pub fn remove(data: &Path, name: &str) -> Result<()> {
    let key = load_key(data)?;
    let id = pack_id(key.verifying_key().as_bytes());
    let mut m = current(data, &key)?;
    let before = m.entries.len();
    let gone: Vec<_> = m.entries.iter().filter(|e| e.name == name).map(|e| e.content_ref.clone()).collect();
    m.entries.retain(|e| e.name != name);
    if m.entries.len() == before { bail!("no emoji named :{name}:"); }
    m.rev += 1;
    publish(data, &key, m.clone())?;
    // Drop the image only when no other entry still uses the same bytes.
    for r in gone {
        if !m.entries.iter().any(|e| e.content_ref == r) {
            let _ = std::fs::remove_file(store(data).join(format!("{id}.img")).join(r));
        }
    }
    Ok(())
}

pub fn list(data: &Path) -> Result<Vec<haven_p2p::emoji::PackEntry>> {
    Ok(current(data, &load_key(data)?)?.entries)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("haven-emoji-test-{}-{}", std::process::id(), rand::random::<u32>()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }
    fn png(w: u32, h: u32) -> Vec<u8> {
        let mut v = b"\x89PNG\r\n\x1a\n".to_vec();
        v.extend([0, 0, 0, 13]); v.extend(b"IHDR"); v.extend(w.to_be_bytes()); v.extend(h.to_be_bytes()); v.extend([8, 6, 0, 0, 0, 0, 0, 0, 0]);
        v.extend([0, 0, 0, 0]); v.extend(b"IDAT"); v.extend([0; 4]);
        v
    }

    #[test]
    fn pack_lifecycle_signs_serves_and_cleans_up() {
        let d = tmp();
        let id = init(&d, "Team").unwrap();
        assert_eq!(init(&d, "Team").unwrap(), id, "init is idempotent");
        let f = d.join("party.png");
        std::fs::write(&f, png(64, 64)).unwrap();
        let e = add(&d, "party", &f).unwrap();
        // The manifest is signed, verifies against the id, and the image sits at its ref.
        let raw = std::fs::read(store(&d).join(&id)).unwrap();
        let m = haven_p2p::emoji::verify_pack(&id, &serde_json::from_slice(&raw).unwrap()).unwrap();
        assert_eq!(m.entries.len(), 1);
        assert_eq!(m.rev, 2);
        let img = std::fs::read(store(&d).join(format!("{id}.img")).join(&e.content_ref)).unwrap();
        assert!(haven_p2p::emoji::image_matches_ref(&img, &e.content_ref));
        assert!(String::from_utf8(std::fs::read(store(&d).join("index")).unwrap()).unwrap().contains(&id));
        // Oversize and bad names are refused; removal drops the image.
        std::fs::write(&f, png(512, 64)).unwrap();
        assert!(add(&d, "wide", &f).is_err());
        remove(&d, "party").unwrap();
        assert!(list(&d).unwrap().is_empty());
        assert!(!store(&d).join(format!("{id}.img")).join(&e.content_ref).exists());
        assert!(remove(&d, "party").is_err());
        std::fs::remove_dir_all(d).ok();
    }
}
