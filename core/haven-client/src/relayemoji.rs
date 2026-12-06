//! Relay emoji packs, client side (docs/GIFS-AND-CUSTOM-EMOJI.md "Relay packs"): the pure half —
//! parsing a relay's pack index, verifying a signed manifest against the pack id the relay named,
//! and the pin-on-first-sight trust rule. The network half (`Engine::relay_emoji_refresh`) only
//! moves bytes to and from these functions, so everything that decides what is shown is tested here.

use std::collections::{BTreeMap, BTreeSet};

use haven_p2p::emoji::{custom_reaction, image_matches_ref, verify_pack, SignedPack};

/// One emoji of a verified relay pack.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EntryRec {
    pub name: String,
    pub content_ref: String,
    pub animated: bool,
    pub w: u32,
    pub h: u32,
    pub bytes: u64,
    /// `:name#ref8:` — what a message or reaction carries.
    pub token: String,
    /// The fetched image hashed to `content_ref`. False until checked; an image that FAILS its
    /// check stays false and is never drawn.
    pub image_ok: bool,
}

/// A verified pack as one relay serves it (the LAST GOOD one — see [`PackCache`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PackRec {
    pub relay: String,
    pub id: String,
    pub name: String,
    pub rev: u64,
    pub entries: Vec<EntryRec>,
    /// Pinned: the first pack id this relay ever showed us, or one the person trusted. An unpinned
    /// pack is listed (so the person can see it and decide) but its tokens are not resolved or
    /// offered for autocomplete.
    pub trusted: bool,
    /// The most recently fetched manifest passed signature + caps.
    pub verified: bool,
    /// Manifests refused (bad signature, wrong id, malformed) since launch.
    pub rejected: u32,
}

/// `{"packs":["<id>", …]}` → ids (well-formed 16-hex ids only, at most 16 packs per relay).
pub fn parse_index(bytes: &[u8]) -> Vec<String> {
    #[derive(serde::Deserialize)]
    struct Index {
        packs: Vec<String>,
    }
    let Ok(ix) = serde_json::from_slice::<Index>(bytes) else { return Vec::new() };
    ix.packs
        .into_iter()
        .filter(|p| p.len() == 16 && p.bytes().all(|b| b.is_ascii_hexdigit()))
        .take(16)
        .collect()
}

/// Verify the manifest bytes served at `haven/emoji/<id>` (signature against the id the relay
/// named, caps enforced by the core). Pure: no pin, no state — [`PackCache::offer`] applies both.
pub fn verify_manifest(id: &str, bytes: &[u8]) -> Result<(String, u64, Vec<EntryRec>), String> {
    let signed: SignedPack = serde_json::from_slice(bytes).map_err(|e| format!("malformed pack: {e}"))?;
    let m = verify_pack(id, &signed).map_err(|e| e.to_string())?;
    let entries = m
        .entries
        .iter()
        .filter_map(|e| {
            Some(EntryRec {
                token: custom_reaction(&e.name, &e.content_ref)?,
                name: e.name.clone(),
                content_ref: e.content_ref.clone(),
                animated: e.animated,
                w: e.w,
                h: e.h,
                bytes: e.bytes,
                image_ok: false,
            })
        })
        .collect();
    Ok((m.name, m.rev, entries))
}

/// The person chose to trust another pack id from `relay`.
pub fn trust(pins: &mut BTreeMap<String, String>, relay: &str, id: &str) {
    pins.insert(relay.to_string(), id.to_string());
}

/// What one (relay, pack id) has shown us.
#[derive(Clone, Debug, Default)]
pub struct PackState {
    pub relay: String,
    pub id: String,
    /// The newest manifest that verified. Never replaced by a refused one.
    pub last_good: Option<(String, u64, Vec<EntryRec>)>,
    /// The raw bytes of `last_good`, kept so the cache survives a restart.
    pub last_good_raw: Vec<u8>,
    /// The latest manifest fetched passed verification.
    pub verified: bool,
    pub rejected: u32,
    ok_images: BTreeSet<String>,
    bad_images: BTreeSet<String>,
}

/// Every pack every relay has shown us, with the rules that decide what the UI may show:
/// a refused manifest bumps `rejected` and changes nothing else (last good stays); an older
/// revision never replaces a newer one; a pack the relay stops listing is dropped (operator
/// removal reaches every client); an image only counts once its bytes hashed to its ref.
#[derive(Clone, Debug, Default)]
pub struct PackCache {
    pub states: Vec<PackState>,
}

impl PackCache {
    fn slot(&mut self, relay: &str, id: &str) -> &mut PackState {
        if let Some(i) = self.states.iter().position(|s| s.relay == relay && s.id == id) {
            return &mut self.states[i];
        }
        self.states.push(PackState { relay: relay.into(), id: id.into(), ..Default::default() });
        self.states.last_mut().expect("just pushed")
    }

    /// The relay's index was fetched and lists exactly `ids`: forget any pack it no longer lists.
    /// (A failed fetch must NOT call this — an unreachable relay is not a removal.)
    pub fn index_seen(&mut self, relay: &str, ids: &[String]) {
        self.states.retain(|s| s.relay != relay || ids.contains(&s.id));
    }

    /// A manifest was fetched for (relay, id). `Ok` = it verified (and is now the last good one,
    /// unless an even newer one is already held); `Err` = refused, counted, nothing else changed.
    /// The first id a relay shows is pinned.
    pub fn offer(&mut self, relay: &str, id: &str, bytes: &[u8], pins: &mut BTreeMap<String, String>) -> Result<(), String> {
        match verify_manifest(id, bytes) {
            Ok((name, rev, entries)) => {
                pins.entry(relay.to_string()).or_insert_with(|| id.to_string());
                let st = self.slot(relay, id);
                st.verified = true;
                if st.last_good.as_ref().map_or(true, |(_, r, _)| *r <= rev) {
                    st.last_good = Some((name, rev, entries));
                    st.last_good_raw = bytes.to_vec();
                    st.bad_images.clear();
                }
                Ok(())
            }
            Err(e) => {
                let st = self.slot(relay, id);
                st.verified = false;
                st.rejected += 1;
                Err(e)
            }
        }
    }

    /// An image's bytes were fetched and checked against `content_ref`.
    pub fn image_checked(&mut self, content_ref: &str, ok: bool) {
        for st in &mut self.states {
            if st.last_good.as_ref().map_or(false, |(_, _, es)| es.iter().any(|e| e.content_ref == content_ref)) {
                if ok {
                    st.ok_images.insert(content_ref.into());
                    st.bad_images.remove(content_ref);
                } else {
                    st.bad_images.insert(content_ref.into());
                    st.ok_images.remove(content_ref);
                }
            }
        }
    }

    /// Did this image already FAIL its hash check (so it must never be drawn or re-served)?
    pub fn image_known_bad(&self, content_ref: &str) -> bool {
        self.states.iter().any(|s| s.bad_images.contains(content_ref))
    }

    /// Every pack with a last-good manifest, as the UI and the token rules see it.
    pub fn view(&self, pins: &BTreeMap<String, String>) -> Vec<PackRec> {
        self.states
            .iter()
            .filter_map(|s| {
                let (name, rev, entries) = s.last_good.as_ref()?;
                Some(PackRec {
                    relay: s.relay.clone(),
                    id: s.id.clone(),
                    name: name.clone(),
                    rev: *rev,
                    entries: entries.iter().map(|e| EntryRec { image_ok: s.ok_images.contains(&e.content_ref), ..e.clone() }).collect(),
                    trusted: pins.get(&s.relay).map_or(false, |p| *p == s.id),
                    verified: s.verified,
                    rejected: s.rejected,
                })
            })
            .collect()
    }

    /// Rebuild from persisted `(relay, id, manifest bytes)` rows (each re-verified).
    pub fn restore(rows: Vec<(String, String, Vec<u8>)>, pins: &mut BTreeMap<String, String>) -> Self {
        let mut c = Self::default();
        for (relay, id, bytes) in rows {
            let _ = c.offer(&relay, &id, &bytes, pins);
        }
        // A restored cache has refused nothing since launch.
        for s in &mut c.states {
            s.rejected = 0;
        }
        c
    }

    pub fn raw_rows(&self) -> Vec<(String, String, Vec<u8>)> {
        self.states.iter().filter(|s| s.last_good.is_some()).map(|s| (s.relay.clone(), s.id.clone(), s.last_good_raw.clone())).collect()
    }
}

/// `haven/emoji/<id>.img/<ref>` — where a pack's image bytes live on the relay.
pub fn image_key(pack_id: &str, content_ref: &str) -> String {
    format!("haven/emoji/{pack_id}.img/{content_ref}")
}

/// Image bytes are public (unsealed), so what the relay served is checked against the ref before
/// it is ever cached or drawn.
pub fn image_ok(bytes: &[u8], content_ref: &str) -> bool {
    haven_p2p::emoji::sniff_image(bytes).is_some() && image_matches_ref(bytes, content_ref)
}

/// Is `content_ref` safe to use as a file name (the on-disk image cache is keyed by it)?
pub fn ref_is_file_safe(content_ref: &str) -> bool {
    !content_ref.is_empty() && content_ref.len() <= 80 && content_ref.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::SigningKey;
    use haven_p2p::emoji::{pack_id, sign_pack, PackEntry, PackManifest};

    fn img(n: u8) -> Vec<u8> {
        // A 1x1 PNG header is enough for the sniffer; the bytes differ per `n` so refs differ.
        let mut v = vec![0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d, 0x49, 0x48, 0x44, 0x52, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0];
        v.push(n);
        v
    }

    fn pack(seed: u8, rev: u64, names: &[&str]) -> (String, Vec<u8>) {
        let key = SigningKey::from_bytes(&[seed; 32]);
        let entries = names
            .iter()
            .enumerate()
            .map(|(i, n)| PackEntry { name: (*n).into(), content_ref: haven_p2p::emoji::image_ref(&img(i as u8)), animated: false, w: 32, h: 32, bytes: 400 })
            .collect();
        let sp = sign_pack(&key, PackManifest { v: 1, name: "team".into(), rev, entries });
        (pack_id(key.verifying_key().as_bytes()), serde_json::to_vec(&sp).unwrap())
    }

    #[test]
    fn index_keeps_only_wellformed_ids() {
        let ix = br#"{"packs":["0123456789abcdef","short","zzzzzzzzzzzzzzzz"]}"#;
        assert_eq!(parse_index(ix), ["0123456789abcdef"]);
        assert!(parse_index(b"not json").is_empty());
    }

    #[test]
    fn accept_pins_the_first_pack_and_lists_a_second_untrusted() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id1, b1) = pack(1, 1, &["party", "ship"]);
        let (id2, b2) = pack(2, 1, &["other"]);
        c.offer("relayA", &id1, &b1, &mut pins).unwrap();
        c.offer("relayA", &id2, &b2, &mut pins).unwrap();
        c.offer("relayB", &id2, &b2, &mut pins).unwrap();
        let v = c.view(&pins);
        let find = |r: &str, id: &str| v.iter().find(|p| p.relay == r && p.id == id).unwrap().clone();
        assert!(find("relayA", &id1).trusted && find("relayA", &id1).verified);
        assert!(!find("relayA", &id2).trusted, "a different pack id from the same relay is shown, not silently trusted");
        assert!(find("relayB", &id2).trusted, "another relay has its own pin");
        assert!(find("relayA", &id1).entries[0].token.starts_with(":party#"));
        trust(&mut pins, "relayA", &id2);
        let v = c.view(&pins);
        assert!(v.iter().find(|p| p.relay == "relayA" && p.id == id2).unwrap().trusted);
        assert!(!v.iter().find(|p| p.relay == "relayA" && p.id == id1).unwrap().trusted);
    }

    #[test]
    fn a_rejected_manifest_keeps_the_last_good_pack_and_counts() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id, good) = pack(1, 3, &["party", "ship"]);
        c.offer("r", &id, &good, &mut pins).unwrap();
        // Tampered bytes, a wrong id, and junk are all refused.
        let tampered = String::from_utf8(good.clone()).unwrap().replace("party", "pwned");
        assert!(c.offer("r", &id, tampered.as_bytes(), &mut pins).is_err());
        assert!(c.offer("r", "0000000000000000", &good, &mut pins).is_err());
        assert!(c.offer("r", &id, b"{}", &mut pins).is_err());
        let v = c.view(&pins);
        let p = v.iter().find(|p| p.id == id).unwrap();
        assert_eq!((p.rev, p.entries.len(), p.verified, p.rejected), (3, 2, false, 2), "last good stays; refusals of THIS pack are counted");
        assert_eq!(c.states.iter().find(|s| s.id == "0000000000000000").map(|s| s.rejected), Some(1), "a wrong-id manifest is counted against the id it claimed");
        assert_eq!(p.entries[0].name, "party");
        // The relay serves the good manifest again → verified again, counter keeps its history.
        c.offer("r", &id, &good, &mut pins).unwrap();
        let p = c.view(&pins).into_iter().find(|p| p.id == id).unwrap();
        assert!(p.verified);
        assert_eq!(p.rejected, 2);
    }

    #[test]
    fn nothing_is_pinned_or_listed_from_a_pack_that_never_verified() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id, bytes) = pack(1, 1, &["party"]);
        let tampered = String::from_utf8(bytes).unwrap().replace("party", "pwned");
        assert!(c.offer("r", &id, tampered.as_bytes(), &mut pins).is_err());
        assert!(pins.is_empty());
        assert!(c.view(&pins).is_empty(), "no last-good manifest, nothing to show");
        assert_eq!(c.states[0].rejected, 1, "but the refusal is still counted");
    }

    #[test]
    fn an_older_revision_never_replaces_a_newer_one() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id, b2) = pack(1, 2, &["a"]);
        let (_, b1) = pack(1, 1, &["a", "b"]);
        c.offer("r", &id, &b2, &mut pins).unwrap();
        c.offer("r", &id, &b1, &mut pins).unwrap();
        let p = c.view(&pins).remove(0);
        assert_eq!((p.rev, p.entries.len()), (2, 1), "a replayed older manifest is ignored");
        // A newer revision that drops an emoji (operator removal of one entry) replaces it.
        let (_, b3) = pack(1, 3, &[]);
        c.offer("r", &id, &b3, &mut pins).unwrap();
        assert!(c.view(&pins).remove(0).entries.is_empty());
    }

    #[test]
    fn a_pack_the_relay_stops_listing_is_removed_but_an_unreachable_relay_is_not() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id1, b1) = pack(1, 1, &["a"]);
        let (id2, b2) = pack(2, 1, &["b"]);
        c.offer("r", &id1, &b1, &mut pins).unwrap();
        c.offer("r", &id2, &b2, &mut pins).unwrap();
        c.offer("other", &id1, &b1, &mut pins).unwrap();
        // (A failed index fetch simply never calls index_seen — nothing changes.)
        assert_eq!(c.view(&pins).len(), 3);
        c.index_seen("r", &[id2.clone()]);
        let ids: Vec<(String, String)> = c.view(&pins).into_iter().map(|p| (p.relay, p.id)).collect();
        assert!(!ids.contains(&("r".into(), id1.clone())), "operator removal reaches the client");
        assert!(ids.contains(&("r".into(), id2)) && ids.contains(&("other".into(), id1)), "other packs/relays untouched");
        c.index_seen("r", &[]);
        assert!(c.view(&pins).iter().all(|p| p.relay != "r"), "an empty index removes everything from that relay");
    }

    #[test]
    fn an_image_counts_only_after_its_hash_check_and_a_failure_is_remembered() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id, b) = pack(1, 1, &["a", "b"]);
        c.offer("r", &id, &b, &mut pins).unwrap();
        let refs: Vec<String> = c.view(&pins)[0].entries.iter().map(|e| e.content_ref.clone()).collect();
        assert!(c.view(&pins)[0].entries.iter().all(|e| !e.image_ok), "nothing is ok before it is checked");
        c.image_checked(&refs[0], true);
        c.image_checked(&refs[1], false);
        let es = c.view(&pins)[0].entries.clone();
        assert!(es[0].image_ok && !es[1].image_ok);
        assert!(c.image_known_bad(&refs[1]) && !c.image_known_bad(&refs[0]));
        // A new revision clears the verdicts (the bytes may have changed).
        let (_, b2) = pack(1, 2, &["a", "b"]);
        c.offer("r", &id, &b2, &mut pins).unwrap();
        assert!(!c.image_known_bad(&refs[1]));
    }

    #[test]
    fn the_cache_survives_a_restart_without_remembering_refusals() {
        let mut pins = BTreeMap::new();
        let mut c = PackCache::default();
        let (id, b) = pack(1, 1, &["a"]);
        c.offer("r", &id, &b, &mut pins).unwrap();
        let _ = c.offer("r", &id, b"junk", &mut pins);
        let back = PackCache::restore(c.raw_rows(), &mut pins);
        let p = back.view(&pins).remove(0);
        assert_eq!((p.entries.len(), p.rejected, p.verified), (1, 0, true));
    }

    #[test]
    fn images_are_checked_against_their_ref() {
        let bytes = img(7);
        let r = haven_p2p::emoji::image_ref(&bytes);
        assert!(image_ok(&bytes, &r));
        assert!(!image_ok(&img(8), &r), "different bytes, same claimed ref");
        assert!(!image_ok(b"<html>", &haven_p2p::emoji::image_ref(b"<html>")), "not an image at all");
        assert_eq!(image_key("abc", "def"), "haven/emoji/abc.img/def");
        assert!(ref_is_file_safe(&r) && !ref_is_file_safe("../x") && !ref_is_file_safe(""));
    }
}
