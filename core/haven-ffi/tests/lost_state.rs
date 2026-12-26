//! A phone whose engine state was lost (an older version saved over it) still has its account seed.
//! Everything both sides ever put in the relay mailbox is offered to a fresh engine once more, as
//! "Load history from your relays" does, and every post and DM opens again: friends' and my own.
//!
//!     cd core && cargo test -p haven_ffi --test lost_state

mod common;
use common::*;

use haven_ffi::history_resync::{RelayHistoryItem, RelayHistoryPlanner};
use haven_ffi::HavenSocial;
use std::collections::BTreeMap;
use std::sync::Arc;

const DM: &str = "dm:test-pair";

type Mailbox = BTreeMap<(String, String), Vec<u8>>;

fn upload(from: &HavenSocial, mb: &mut Mailbox) {
    for cid in [DEFAULT_CIRCLE, DM] {
        for env in from.sync_envelopes(cid.to_string()) {
            let key = format!("haven/mailbox/{cid}/{}", blake3::hash(&env).to_hex());
            mb.insert((cid.to_string(), key), env);
        }
    }
}

fn planner(name: &str) -> Arc<RelayHistoryPlanner> {
    let path = std::env::temp_dir().join(format!("haven-lost-{}-{name}", std::process::id()));
    let _ = std::fs::remove_file(&path);
    RelayHistoryPlanner::new(path.to_string_lossy().into_owned())
}

/// One press of "Load history from your relays": the circles on the device, minus what the journal holds.
fn deliver(p: &Arc<RelayHistoryPlanner>, mb: &Mailbox, to: &Arc<HavenSocial>) {
    let on_device: Vec<String> = to.circles().into_iter().map(|c| c.id).collect();
    for cid in [DEFAULT_CIRCLE, DM].into_iter().filter(|c| on_device.iter().any(|d| d == c)) {
        let wanted = p.plan(cid.into(), mb.keys().filter(|(c, _)| c == cid).map(|(_, k)| k.clone()).collect());
        let items: Vec<RelayHistoryItem> = mb
            .iter()
            .filter(|((c, k), _)| c == cid && wanted.contains(k))
            .map(|((_, k), e)| RelayHistoryItem { key: k.clone(), envelope: e.clone() })
            .collect();
        let r = p.ingest(to.clone(), cid.into(), items.clone());
        let again: Vec<RelayHistoryItem> = items.into_iter().filter(|i| r.retry.contains(&i.key)).collect();
        if !again.is_empty() {
            p.ingest(to.clone(), cid.into(), again);
        }
        assert!(p.commit_staged());
    }
}

fn bodies(s: &HavenSocial, cid: &str) -> Vec<String> {
    let mut v: Vec<String> = s.feed(cid.into(), 10_000_000, None).into_iter().map(|f| f.body).collect();
    v.sort();
    v
}

fn befriend(a: &HavenSocial, b: &HavenSocial) {
    for cid in [DEFAULT_CIRCLE, DM] {
        a.create_circle(cid.into(), cid.into());
        b.create_circle(cid.into(), cid.into());
        a.add_contact_bundle(cid.into(), b.my_bundle()).unwrap();
        b.add_contact_bundle(cid.into(), a.my_bundle()).unwrap();
    }
}

#[test]
fn a_lost_history_reopens_from_the_mailbox() {
    let me = account(91);
    let friend = account(92);
    befriend(&me, &friend);
    let mut mb = Mailbox::new();
    for round in 0..7u64 {
        for cid in [DEFAULT_CIRCLE, DM] {
            me.post(cid.into(), format!("mine-{round}"), vec![], None, None, false, false, 1_000 + round * 10).unwrap();
            friend.post(cid.into(), format!("theirs-{round}"), vec![], None, None, false, false, 1_001 + round * 10).unwrap();
        }
        upload(&me, &mut mb);
        upload(&friend, &mut mb);
        for cid in [DEFAULT_CIRCLE, DM] {
            me.rotate_circle(cid.into());
            friend.rotate_circle(cid.into());
        }
    }
    upload(&me, &mut mb);
    upload(&friend, &mut mb);

    let fresh = account(91);
    befriend(&fresh, &friend);
    deliver(&planner("all"), &mb, &fresh);
    for cid in [DEFAULT_CIRCLE, DM] {
        let b = bodies(&fresh, cid);
        for round in 0..7 {
            assert!(b.contains(&format!("theirs-{round}")), "{cid}: a friend's {round} is missing: {b:?}");
            assert!(b.contains(&format!("mine-{round}")), "{cid}: my own {round} is missing: {b:?}");
        }
    }
}

/// What the owner's phone showed (Dec 25, 2026): my own posts back, friends' posts and DMs not. The engine that
/// started empty knows nobody: the members of the default circle and the DMs themselves went with the state.
#[test]
fn without_its_members_a_circle_gives_back_only_my_own_posts_until_they_are_known_again() {
    let me = account(93);
    let friend = account(94);
    befriend(&me, &friend);
    let mut mb = Mailbox::new();
    for i in 0..3u64 {
        for cid in [DEFAULT_CIRCLE, DM] {
            me.post(cid.into(), format!("mine-{i}"), vec![], None, None, false, false, 1_000 + i * 10).unwrap();
            friend.post(cid.into(), format!("theirs-{i}"), vec![], None, None, false, false, 1_001 + i * 10).unwrap();
        }
    }
    upload(&me, &mut mb);
    upload(&friend, &mut mb);

    let fresh = account(93);
    let p = planner("members");
    deliver(&p, &mb, &fresh);
    assert_eq!(bodies(&fresh, DEFAULT_CIRCLE), ["mine-0", "mine-1", "mine-2"]);
    assert!(bodies(&fresh, DM).is_empty(), "the DM is not on this device");

    // The account's circle records come back (self-sync), and a second press reads what the first could not use.
    befriend(&fresh, &friend);
    deliver(&p, &mb, &fresh);
    for cid in [DEFAULT_CIRCLE, DM] {
        assert_eq!(bodies(&fresh, cid), ["mine-0", "mine-1", "mine-2", "theirs-0", "theirs-1", "theirs-2"], "{cid}");
    }
}
