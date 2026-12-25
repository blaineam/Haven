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

fn deliver(mb: &Mailbox, to: &Arc<HavenSocial>) {
    let path = std::env::temp_dir().join(format!("haven-lost-{}", std::process::id()));
    let _ = std::fs::remove_file(&path);
    let p = RelayHistoryPlanner::new(path.to_string_lossy().into_owned());
    for cid in [DEFAULT_CIRCLE, DM] {
        let items: Vec<RelayHistoryItem> = mb
            .iter()
            .filter(|((c, _), _)| c == cid)
            .map(|((_, k), e)| RelayHistoryItem { key: k.clone(), envelope: e.clone() })
            .collect();
        let r = p.ingest(to.clone(), cid.into(), items.clone());
        let again: Vec<RelayHistoryItem> = items.into_iter().filter(|i| r.retry.contains(&i.key)).collect();
        if !again.is_empty() {
            p.ingest(to.clone(), cid.into(), again);
        }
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
    deliver(&mb, &fresh);
    for cid in [DEFAULT_CIRCLE, DM] {
        let b = bodies(&fresh, cid);
        for round in 0..7 {
            assert!(b.contains(&format!("theirs-{round}")), "{cid}: a friend's {round} is missing: {b:?}");
            assert!(b.contains(&format!("mine-{round}")), "{cid}: my own {round} is missing: {b:?}");
        }
    }
}
