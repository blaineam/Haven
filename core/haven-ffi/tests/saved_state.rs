//! A saved state must never be answered with an empty engine that is then saved over it.
//!
//! One event kind an older build doesn't know, or one damaged field, used to fail the WHOLE document, and
//! `import_state` said nothing about it: the app went on empty and its next save replaced the history.
//!
//!     cd core && cargo test -p haven_ffi --test saved_state

mod common;
use common::*;

use haven_ffi::HavenSocial;
use serde_json::{json, Value};

const DM: &str = "dm:aa-bb";

fn bodies(s: &HavenSocial, cid: &str) -> Vec<String> {
    let mut v: Vec<String> = s.feed(cid.into(), 10_000_000, None).into_iter().map(|f| f.body).collect();
    v.sort();
    v
}

/// Two circles, a friend, three posts each.
fn saved(seed: u8) -> Value {
    let me = account(seed);
    let friend = account(seed + 1);
    me.create_circle(DM.into(), "DM".into());
    for cid in [DEFAULT_CIRCLE, DM] {
        me.add_contact_bundle(cid.into(), friend.my_bundle()).unwrap();
        for i in 0..3 {
            me.post(cid.into(), format!("{cid} {i}"), vec![], None, None, false, false, 1_000 + i).unwrap();
        }
    }
    serde_json::from_slice(&me.export_state()).unwrap()
}

fn circle<'a>(v: &'a mut Value, id: &str) -> &'a mut Value {
    v["circles"].as_array_mut().unwrap().iter_mut().find(|c| c["id"] == id).unwrap()
}

fn bytes(v: &Value) -> Vec<u8> {
    serde_json::to_vec(v).unwrap()
}

#[test]
fn an_event_kind_from_a_newer_build_costs_nothing_and_is_kept_for_it() {
    let mut v = saved(41);
    // What a newer build's state looks like to this one: one event of a kind nobody here knows.
    let mut foreign = circle(&mut v, DM)["events"][0].clone();
    foreign["id"] = json!("f0f0f0f0");
    foreign["kind"] = json!({ "Hologram": { "body": "from the future", "depth": 3 } });
    circle(&mut v, DM)["events"].as_array_mut().unwrap().push(foreign);

    let s = account(41);
    let r = s.import_state_checked(bytes(&v));
    assert!(r.usable);
    assert_eq!(r.unread, 1);
    assert_eq!(bodies(&s, DEFAULT_CIRCLE).len(), 3);
    assert_eq!(bodies(&s, DM).len(), 3, "the other posts of that DM are here");
    assert_eq!(s.contact_node_ids(DM.into()).len(), 1);

    // Saved and loaded again by this build, twice: still carried along, never piling up.
    let mut out = s.export_state();
    for _ in 0..2 {
        let again = account(41);
        assert_eq!(again.import_state_checked(out), haven_ffi::StateImport { usable: true, unread: 1 });
        assert_eq!(bodies(&again, DM).len(), 3);
        out = again.export_state();
    }
    // The newer build comes back and can read it (its kind stood in for by one this build knows).
    let text = String::from_utf8(out).unwrap();
    assert!(text.contains("Hologram"));
    let post = r#"{\"Message\":{\"body\":\"from the future\"}}"#;
    let old = r#"{\"Hologram\":{\"body\":\"from the future\",\"depth\":3}}"#;
    assert!(text.contains(old), "kept as it was");
    let newer = account(41);
    assert_eq!(newer.import_state_checked(text.replace(old, post).into_bytes()).unread, 0);
    assert!(bodies(&newer, DM).contains(&"from the future".to_string()));
}

#[test]
fn one_damaged_field_costs_that_field_only() {
    let mut v = saved(43);
    circle(&mut v, DM)["my_epoch_keys"] = json!("@@ not base64 @@");
    v["cached_profile"] = json!({ "not": "bytes" });
    v["circles"].as_array_mut().unwrap().push(json!({ "name": "no id" }));
    let s = account(43);
    let r = s.import_state_checked(bytes(&v));
    assert!(r.usable);
    assert_eq!(r.unread, 3);
    for cid in [DEFAULT_CIRCLE, DM] {
        assert_eq!(bodies(&s, cid).len(), 3, "{cid}");
        assert_eq!(s.contact_node_ids(cid.into()).len(), 1, "{cid}");
    }
    let out = String::from_utf8(s.export_state()).unwrap();
    assert!(out.contains("@@ not base64 @@"), "what could not be read is not thrown away");
}

#[test]
fn bytes_that_are_no_state_say_so_and_change_nothing() {
    let whole = bytes(&saved(45));
    for bad in [&b""[..], b"{}", b"[]", b"HSS1 sealed bytes", &whole[..whole.len() / 2]] {
        let s = account(45);
        s.import_state(whole.clone());
        let before = s.export_state().len();
        assert_eq!(s.import_state_checked(bad.to_vec()), haven_ffi::StateImport { usable: false, unread: 0 });
        assert_eq!(s.export_state().len(), before);
        assert_eq!(bodies(&s, DM).len(), 3);
    }
}

#[test]
fn an_untouched_state_is_saved_as_before_and_leaving_a_circle_takes_its_unread_parts_along() {
    let mut v = saved(47);
    let s = account(47);
    assert_eq!(s.import_state_checked(bytes(&v)), haven_ffi::StateImport { usable: true, unread: 0 });
    let out = String::from_utf8(s.export_state()).unwrap();
    assert!(!out.contains("\"unread\"") && !out.contains("followed_upgrade"), "nothing new is written for nothing");

    circle(&mut v, DM)["events"][0]["kind"] = json!({ "Hologram": {} });
    let s = account(47);
    assert_eq!(s.import_state_checked(bytes(&v)).unread, 1);
    s.leave_circle(DM.into());
    assert!(!String::from_utf8(s.export_state()).unwrap().contains("Hologram"));
}

/// `fixtures/real_228_state.json` was written by the App Store's 2.2.8 (`HavenSocial::export_state` of that
/// tag): what everybody who updates from there has on their device.
#[test]
fn a_history_saved_by_the_app_store_version_loads_whole() {
    let raw = std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/real_228_state.json")).unwrap();
    let was: Value = serde_json::from_slice(&raw).unwrap();
    let s = account(31);
    assert!(s.use_device_identity(vec![33u8; 32]));
    let r = s.import_state_checked(raw);
    assert_eq!(r, haven_ffi::StateImport { usable: true, unread: 0 });
    for cid in [DEFAULT_CIRCLE, "fam", DM] {
        let b = bodies(&s, cid);
        for i in 0..6 {
            assert!(b.contains(&format!("mine {cid} {i}")), "{cid} {i}: {b:?}");
            assert!(b.contains(&format!("theirs {cid} {i}")), "{cid} {i}: {b:?}");
        }
        assert_eq!(s.contact_node_ids(cid.into()).len(), 1);
    }
    let first = s.feed("fam".into(), 10_000_000, None).into_iter().find(|f| f.body == "theirs fam 0").unwrap();
    assert_eq!((first.comments.len(), first.reactions.len()), (1, 1));
    // Every event, key and member of the old file is in the new one.
    let now: Value = serde_json::from_slice(&s.export_state()).unwrap();
    for c in was["circles"].as_array().unwrap() {
        let n = now["circles"].as_array().unwrap().iter().find(|n| n["id"] == c["id"]).unwrap();
        for k in ["events", "members"] {
            assert_eq!(n[k].as_array().map(Vec::len), c[k].as_array().map(Vec::len), "{} {k}", c["id"]);
        }
        for k in ["my_epoch", "my_circle_secret"] {
            assert_eq!(n[k], c[k], "{} {k}", c["id"]);
        }
    }
}

/// Another device of mine followed the upgrade first, so self-sync already made the replacement here, empty.
/// Following it on this device then left the old circle behind with everything in it.
#[test]
fn following_an_upgrade_carries_the_history_onto_a_circle_that_is_already_here() {
    let owner = account(51);
    let me = account(52);
    for (a, b) in [(&owner, &me), (&me, &owner)] {
        a.create_circle("old".into(), "Old".into());
        a.add_contact_bundle("old".into(), b.my_bundle()).unwrap();
    }
    me.post("old".into(), "before the move".into(), vec![], None, None, false, false, 1_000).unwrap();
    let new = owner.upgrade_circle("old".into()).unwrap();
    for e in owner.sync_envelopes("old".into()) {
        let _ = me.receive("old".into(), e);
    }
    // The offer survives a restart too.
    let again = account(52);
    again.import_state(me.export_state());
    assert_eq!(again.pending_circle_upgrades("old".into()).len(), 1);
    again.create_circle(new.clone(), "Old".into());
    assert!(bodies(&again, &new).is_empty());
    assert!(again.accept_circle_upgrade("old".into(), new.clone()));
    assert_eq!(bodies(&again, &new), ["before the move"]);
    assert_eq!(again.superseded_circle_ids(), ["old"]);
}

/// What an interrupted save or a refused file still holds comes back, without this account's old keys, and
/// another account's copy is never merged.
#[test]
fn an_earlier_copy_of_this_account_merges_and_nobody_elses_does() {
    let me = account(61);
    let friend = account(62);
    for (a, b) in [(&me, &friend), (&friend, &me)] {
        a.create_circle(DM.into(), "DM".into());
        a.add_contact_bundle(DM.into(), b.my_bundle()).unwrap();
        a.post(DM.into(), format!("from {}", a.my_node_hex()), vec![], None, None, false, false, 1_000).unwrap();
    }
    for e in friend.sync_envelopes(DM.into()) {
        let _ = me.receive(DM.into(), e);
    }
    let copy = me.export_state();

    let fresh = account(61);
    fresh.create_circle(DM.into(), "DM".into());
    fresh.post(DM.into(), "written since".into(), vec![], None, None, false, false, 2_000).unwrap();
    let own = |s: &HavenSocial| -> Value {
        let mut v: Value = serde_json::from_slice(&s.export_state()).unwrap();
        json!([circle(&mut v, DM)["my_epoch_keys"].clone(), circle(&mut v, DM)["my_circle_secret"].clone()])
    };
    let before = own(&fresh);
    assert!(fresh.import_earlier_copy(copy.clone()).usable);
    assert_eq!(bodies(&fresh, DM).len(), 3);
    assert_eq!(fresh.contact_node_ids(DM.into()).len(), 1);
    assert_eq!(own(&fresh), before, "the running engine keeps its own keys");
    // The friend's next post still opens: the key to it came along.
    let sealed = friend.post(DM.into(), "later".into(), vec![], None, None, false, false, 3_000).unwrap();
    let _ = fresh.receive(DM.into(), sealed);
    assert!(bodies(&fresh, DM).contains(&"later".to_string()));

    for other in [&friend, &account(63)] {
        let had = bodies(other, DM);
        assert!(!other.import_earlier_copy(copy.clone()).usable);
        assert_eq!(bodies(other, DM), had);
    }
    assert!(!fresh.import_earlier_copy(b"{}".to_vec()).usable);
}

/// A circle that vanished here (left by mistake, or removed because another device said so) comes back from a
/// copy a few days old, with its posts, and both sides go on talking in it.
#[test]
fn a_circle_that_vanished_comes_back_from_a_copy_and_still_works() {
    let me = account(71);
    let friend = account(72);
    for (a, b) in [(&me, &friend), (&friend, &me)] {
        a.create_circle(DM.into(), "DM".into());
        a.add_contact_bundle(DM.into(), b.my_bundle()).unwrap();
    }
    let hand = |from: &HavenSocial, to: &HavenSocial| {
        for e in from.sync_envelopes(DM.into()) {
            let _ = to.receive(DM.into(), e);
        }
    };
    for (i, (s, b)) in [(&me, "mine"), (&friend, "theirs"), (&me, "taken back")].into_iter().enumerate() {
        s.post(DM.into(), b.into(), vec![], None, None, false, false, 1_000 + i as u64).unwrap();
        me.rotate_circle(DM.into());
    }
    hand(&me, &friend);
    hand(&friend, &me);
    let copy = me.export_state();
    assert_eq!(bodies(&me, DM).len(), 3);

    me.leave_circle(DM.into());
    assert!(!me.circles().iter().any(|c| c.id == DM));
    let small = me.export_state();
    assert!(small.len() * 4 < copy.len() * 3, "the save that follows is a sudden shrink: {} of {}", small.len(), copy.len());

    assert!(me.import_earlier_copy(copy.clone()).usable);
    assert_eq!(bodies(&me, DM), ["mine", "taken back", "theirs"]);
    assert_eq!(me.contact_node_ids(DM.into()).len(), 1);
    me.post(DM.into(), "back again".into(), vec![], None, None, false, false, 5_000).unwrap();
    hand(&me, &friend);
    friend.post(DM.into(), "welcome back".into(), vec![], None, None, false, false, 6_000).unwrap();
    hand(&friend, &me);
    assert!(bodies(&me, DM).contains(&"welcome back".to_string()));
    assert!(bodies(&friend, DM).contains(&"back again".to_string()), "{:?}", bodies(&friend, DM));
}

/// Taking a post back is remembered, so merging a copy from before does not show it again.
#[test]
fn a_post_taken_back_since_stays_taken_back() {
    let me = account(73);
    me.post(DEFAULT_CIRCLE.into(), "stays".into(), vec![], None, None, false, false, 1_000).unwrap();
    me.post(DEFAULT_CIRCLE.into(), "regretted".into(), vec![], None, None, false, false, 2_000).unwrap();
    let copy = me.export_state();
    let id = me.feed(DEFAULT_CIRCLE.into(), 10_000, None).into_iter().find(|f| f.body == "regretted").unwrap().id;
    me.unsend(DEFAULT_CIRCLE.into(), id.clone(), 3_000).unwrap();
    assert!(me.import_earlier_copy(copy).usable);
    let shown: Vec<_> = me.feed(DEFAULT_CIRCLE.into(), 10_000, None).into_iter().filter(|f| !f.unsent).map(|f| f.body).collect();
    assert_eq!(shown, ["stays"]);
}
