//! A DM opened with somebody whose keys this device doesn't hold (after a lost history, until their Haven
//! answers) is a circle with no members. What is written there must reach nobody else, and must open for that
//! person once they are known and in it.
//!
//!     cd core && cargo test -p haven_ffi --test dm_without_keys

mod common;
use common::*;

use haven_ffi::HavenSocial;

fn dm(a: &HavenSocial, b: &HavenSocial) -> String {
    let mut p = [a.my_node_hex(), b.my_node_hex()];
    p.sort();
    format!("dm:{}-{}", p[0], p[1])
}

fn bodies(s: &HavenSocial, cid: &str) -> Vec<String> {
    s.feed(cid.into(), 10_000_000, None).into_iter().map(|f| f.body).collect()
}

fn deliver(from: &HavenSocial, to: &HavenSocial, cid: &str) {
    for _ in 0..2 {
        for env in from.sync_envelopes(cid.into()) {
            let _ = to.receive(cid.into(), env);
        }
    }
}

#[test]
fn what_is_written_before_the_keys_arrive_reaches_only_that_person_later() {
    let (me, first, bea) = (account(71), account(72), account(73));
    // The first contact is known; Bea is not.
    me.add_contact_bundle(DEFAULT_CIRCLE.into(), first.my_bundle()).unwrap();
    first.add_contact_bundle(DEFAULT_CIRCLE.into(), me.my_bundle()).unwrap();
    let id = dm(&me, &bea);
    me.create_circle(id.clone(), "Bea".into());
    assert!(me.add_existing_to_circle(id.clone(), bea.my_node_hex()).is_err(), "her keys aren't here");
    assert!(me.contact_node_ids(id.clone()).is_empty());
    me.post(id.clone(), "for Bea".into(), vec![], None, None, false, false, 1_000).unwrap();

    // Even handed the bytes and the circle, the first contact and Bea can't open it yet.
    for other in [&first, &bea] {
        other.create_circle(id.clone(), "x".into());
        other.add_contact_bundle(id.clone(), me.my_bundle()).unwrap();
        deliver(&me, other, &id);
        assert!(bodies(other, &id).is_empty());
    }

    // Bea's Haven answers in the shared circle, and she joins the DM that names her.
    me.add_contact_bundle(DEFAULT_CIRCLE.into(), bea.my_bundle()).unwrap();
    me.add_existing_to_circle(id.clone(), bea.my_node_hex()).unwrap();
    deliver(&me, &bea, &id);
    assert_eq!(bodies(&bea, &id), ["for Bea"]);
    deliver(&me, &first, &id);
    assert!(bodies(&first, &id).is_empty(), "never the first contact");
}
