//! A phone that lost its engine state, then got its circles and members back from the account's other device
//! (self-sync), but not the keys that open what friends wrote: those are in key commits it had fetched before
//! the loss, so no ordinary poll offers them again.
//!
//!     cd core && cargo test -p haven_ffi --test lost_lists_back

mod common;
use common::*;

use haven_ffi::history_resync::{RelayHistoryItem, RelayHistoryPlanner};
use haven_ffi::HavenSocial;
use std::collections::BTreeMap;
use std::sync::Arc;

type Mailbox = BTreeMap<[u8; 32], Vec<u8>>;

/// One device of the account behind `seed`. All of an account's devices are in its roster.
struct Person {
    seed: [u8; 32],
    devices: Vec<Arc<HavenSocial>>,
}

fn person(b: u8, devices: usize) -> Person {
    let seed = [b; 32];
    let engines: Vec<Arc<HavenSocial>> = (0..devices)
        .map(|i| {
            let s = account(b);
            assert!(s.use_device_identity(vec![b.wrapping_mul(7).wrapping_add(100 + i as u8); 32]));
            s
        })
        .collect();
    let mut creds = vec![haven_ffi::multidevice::issue_device_credential(
        seed.to_vec(), engines[0].my_bundle(), "account".into(), 0).unwrap()];
    let mut ids = vec![hex_to_bytes(&engines[0].my_node_hex())];
    for (i, e) in engines.iter().enumerate() {
        creds.push(haven_ffi::multidevice::issue_device_credential(
            seed.to_vec(), e.my_device_bundle(), format!("d{i}"), 1).unwrap());
        ids.push(hex_to_bytes(&e.my_device_node_hex()));
    }
    let list = haven_ffi::multidevice::sign_device_list(seed.to_vec(), 1, 0, ids, vec![]).unwrap();
    for e in &engines {
        assert!(e.set_my_device_roster(list.clone(), creds.clone()));
    }
    Person { seed, devices: engines }
}

fn meet(a: &HavenSocial, b: &HavenSocial) {
    a.add_contact_bundle(DEFAULT_CIRCLE.into(), b.my_bundle()).unwrap();
    b.add_contact_bundle(DEFAULT_CIRCLE.into(), a.my_bundle()).unwrap();
}

fn upload(from: &HavenSocial, mb: &mut Mailbox) {
    for env in from.sync_envelopes(DEFAULT_CIRCLE.into()) {
        mb.insert(*blake3::hash(&env).as_bytes(), env);
    }
}

fn take(to: &HavenSocial, envs: impl IntoIterator<Item = Vec<u8>>) {
    for e in envs {
        let _ = to.receive(DEFAULT_CIRCLE.into(), e);
    }
}

fn bodies(s: &HavenSocial) -> Vec<String> {
    let mut v: Vec<String> = s.feed(DEFAULT_CIRCLE.into(), 10_000_000, None).into_iter().map(|f| f.body).collect();
    v.sort();
    v
}

/// What the account's other device sends in its `circle:` and `roster:` records.
fn lists_back(from: &HavenSocial, to: &HavenSocial) {
    for r in from.export_contact_rosters().into_iter().chain(from.export_own_roster()) {
        to.ingest_roster_wire_status(r.wire);
    }
    for b in from.circle_member_bundles(DEFAULT_CIRCLE.into()) {
        to.add_contact_bundle(DEFAULT_CIRCLE.into(), b).unwrap();
    }
    for r in from.export_contact_rosters().into_iter().chain(from.export_own_roster()) {
        to.ingest_roster_wire_status(r.wire);
    }
}

/// The phone's engine as it was before the loss, started empty: same account, same device key.
fn emptied(p: &Person, device: usize) -> Arc<HavenSocial> {
    let s = account(p.seed[0]);
    assert!(s.use_device_identity(vec![p.seed[0].wrapping_mul(7).wrapping_add(100 + device as u8); 32]));
    s
}

#[test]
fn members_without_their_key_commits_open_nothing_and_reading_everything_again_opens_it_all() {
    let (me, friend) = (person(31, 2), person(41, 1));
    let (phone, mac, f) = (&me.devices[0], &me.devices[1], &friend.devices[0]);
    meet(phone, f);
    meet(mac, f);
    let mut mb = Mailbox::new();
    for i in 0..3u64 {
        f.post(DEFAULT_CIRCLE.into(), format!("theirs-{i}"), vec![], None, None, false, false, 1_000 + i).unwrap();
    }
    upload(f, &mut mb);
    take(phone, mb.values().cloned());
    take(mac, mb.values().cloned());
    assert_eq!(bodies(phone).len(), 3);
    let fetched_before: Vec<[u8; 32]> = mb.keys().copied().collect();

    // The loss. The Mac says again who is in the circle.
    let phone = emptied(&me, 0);
    lists_back(mac, &phone);
    assert_eq!(phone.contact_node_ids(DEFAULT_CIRCLE.into()), vec![f.my_node_hex()], "the friend is known again");

    // The friend posts something new. The poll offers only what this phone never fetched.
    f.post(DEFAULT_CIRCLE.into(), "new".into(), vec![], None, None, false, false, 2_000).unwrap();
    upload(f, &mut mb);
    let fresh: Vec<Vec<u8>> = mb.iter().filter(|(k, _)| !fetched_before.contains(k)).map(|(_, e)| e.clone()).collect();
    take(&phone, fresh);
    assert!(bodies(&phone).is_empty(), "the key to it was fetched before the loss: {:?}", bodies(&phone));

    take(&phone, mb.values().cloned());
    assert_eq!(bodies(&phone), ["new", "theirs-0", "theirs-1", "theirs-2"]);
}

#[test]
fn history_from_the_other_device_brings_friends_posts_back_without_their_keys() {
    let (me, friend) = (person(32, 2), person(42, 1));
    let (phone, mac, f) = (&me.devices[0], &me.devices[1], &friend.devices[0]);
    meet(phone, f);
    meet(mac, f);
    let mut mb = Mailbox::new();
    for i in 0..3u64 {
        f.post(DEFAULT_CIRCLE.into(), format!("theirs-{i}"), vec![], None, None, false, false, 1_000 + i).unwrap();
    }
    mac.post(DEFAULT_CIRCLE.into(), "mine".into(), vec![], None, None, false, false, 1_500).unwrap();
    upload(f, &mut mb);
    take(mac, mb.values().cloned());
    assert_eq!(bodies(mac).len(), 4);

    let phone = emptied(&me, 0);
    let page = mac.export_history_page(DEFAULT_CIRCLE.into(), 0, 120);
    take(&phone, page.envelopes);
    assert_eq!(bodies(&phone), ["mine", "theirs-0", "theirs-1", "theirs-2"], "the friend isn't even known yet");
}

/// The app's unasked reload over one large circle (`LostHistory` / `LostHistoryPlan.take`).
struct Reload {
    planner: Arc<RelayHistoryPlanner>,
    store: BTreeMap<String, Vec<u8>>,
    cursor: String,
}

impl Reload {
    fn new(name: &str, mb: &Mailbox) -> Self {
        let journal = std::env::temp_dir().join(format!("haven-{name}-{}", std::process::id()));
        let _ = std::fs::remove_file(&journal);
        let name = |k: &[u8; 32]| k.iter().map(|b| format!("{b:02x}")).collect::<String>();
        Self {
            planner: RelayHistoryPlanner::new(journal.to_string_lossy().into_owned()),
            store: mb.iter().map(|(k, e)| (format!("haven/mailbox/default/{}", name(k)), e.clone())).collect(),
            cursor: String::new(),
        }
    }

    fn launch(&mut self, phone: &Arc<HavenSocial>, budget: usize) {
        let work = self.planner.plan(DEFAULT_CIRCLE.into(), self.store.keys().cloned().collect());
        let start = work.iter().position(|k| *k > self.cursor).unwrap_or(0);
        let mut now: Vec<String> = work[start..].iter().chain(&work[..start]).take(budget).cloned().collect();
        let Some(last) = now.last() else { return };
        self.cursor = last.clone();
        for _ in 0..2 {
            // The second time: what only waited, now that the rest of this part is in.
            let items = now.iter().map(|k| RelayHistoryItem { key: k.clone(), envelope: self.store[k].clone() }).collect();
            now = self.planner.ingest(phone.clone(), DEFAULT_CIRCLE.into(), items).retry;
        }
        assert!(self.planner.commit_staged());
    }
}

/// `LostHistory`: a launch reads a part of a large circle, in key order, from where the last one stopped and
/// around again. Posts come up before the key that opens them; none may be written off for that.
#[test]
fn read_in_parts_every_friends_post_opens_within_two_rounds() {
    let me = person(33, 2);
    let mac = &me.devices[1];
    let friends: Vec<Person> = (0..3).map(|i| person(51 + i, 1)).collect();
    let mut mb = Mailbox::new();
    for (n, p) in friends.iter().enumerate() {
        let f = &p.devices[0];
        meet(mac, f);
        // Every new key sends the whole history again under it; the old copies stay on the relay.
        for round in 0..7u64 {
            f.post(DEFAULT_CIRCLE.into(), format!("f{n}-{round}"), vec![], None, None, false, false, 1_000 + round).unwrap();
            upload(f, &mut mb);
            if round < 6 {
                f.rotate_circle(DEFAULT_CIRCLE.into());
            }
        }
    }
    let phone = emptied(&me, 0);
    lists_back(mac, &phone);

    let mut reload = Reload::new("parts", &mb);
    let part = 10;
    let launches = 2 * mb.len().div_ceil(part);
    for _ in 0..launches {
        reload.launch(&phone, part);
    }
    let mut want: Vec<String> = (0..3).flat_map(|n| (0..7).map(move |r| format!("f{n}-{r}"))).collect();
    want.sort();
    assert_eq!(bodies(&phone), want);
}

/// The account's other device was linked without the account key (`new_seedless`).
fn linked_without_the_account_key(p: &Person, device: usize) -> Arc<HavenSocial> {
    let seed = vec![p.seed[0].wrapping_mul(7).wrapping_add(100 + device as u8); 32];
    let s = HavenSocial::new_seedless(p.devices[0].my_bundle(), seed).unwrap();
    for r in p.devices[0].export_own_roster() {
        assert!(s.ingest_roster_wire_status(r.wire) >= 0);
    }
    assert!(s.is_seedless());
    s
}

/// Such a device can't send on what friends wrote: its signature speaks for its own account only (it must stay
/// unable to put words in a friend's mouth). Its history brings a phone that lost everything its own posts back
/// and nothing from friends (owner's iPhone, Dec 25 2026). Their posts come from the relay, with their own keys.
#[test]
fn a_linked_devices_history_holds_no_friends_posts_and_the_relay_gives_them_back() {
    let (me, friend) = (person(34, 2), person(44, 1));
    let f = &friend.devices[0];
    let mac = linked_without_the_account_key(&me, 1);
    mac.add_contact_bundle(DEFAULT_CIRCLE.into(), f.my_bundle()).unwrap();
    meet(&me.devices[0], f);
    for r in f.export_own_roster() {
        mac.ingest_roster_wire_status(r.wire);
    }
    for r in mac.export_own_roster() {
        f.ingest_roster_wire_status(r.wire);
    }
    let mut mb = Mailbox::new();
    for i in 0..3u64 {
        f.post(DEFAULT_CIRCLE.into(), format!("theirs-{i}"), vec![], None, None, false, false, 1_000 + i).unwrap();
        me.devices[0].post(DEFAULT_CIRCLE.into(), format!("mine-{i}"), vec![], None, None, false, false, 1_100 + i).unwrap();
    }
    upload(f, &mut mb);
    upload(&me.devices[0], &mut mb);
    take(&mac, mb.values().cloned());
    let all = ["mine-0", "mine-1", "mine-2", "theirs-0", "theirs-1", "theirs-2"];
    assert_eq!(bodies(&mac), all, "the linked device itself shows everything");

    let phone = emptied(&me, 0);
    lists_back(&mac, &phone);
    take(&phone, mac.export_history_page(DEFAULT_CIRCLE.into(), 0, 120).envelopes);
    take(&phone, mac.export_recent_envelopes(DEFAULT_CIRCLE.into(), 16));
    assert_eq!(bodies(&phone), ["mine-0", "mine-1", "mine-2"]);

    take(&phone, mb.values().cloned());
    assert_eq!(bodies(&phone), all);
}

/// The owner's phone on Dec 26, 2026. Of three friends the emptied phone knows one again; the second is in the
/// list a linked Mac left on the relay; the third is only known once their old handshake is read, after the
/// circle was already gone through. The Mac can't vouch for friends' posts, so all of them come from the relay,
/// in parts, out of entries this phone had fetched before the loss.
#[test]
fn a_phone_that_knows_some_friends_gets_everyones_posts_from_the_relay_alone() {
    let me = person(35, 2);
    let friends: Vec<Person> = (0..3).map(|i| person(61 + i, 1)).collect();
    let old_phone = &me.devices[0];
    let mac = linked_without_the_account_key(&me, 1);
    let mut mb = Mailbox::new();
    for p in &friends {
        let f = &p.devices[0];
        meet(old_phone, f);
        for r in old_phone.export_own_roster() {
            f.ingest_roster_wire_status(r.wire);
        }
    }
    // The Mac knows the first two friends (the third came after it was last open).
    for p in &friends[..2] {
        mac.add_contact_bundle(DEFAULT_CIRCLE.into(), p.devices[0].my_bundle()).unwrap();
        for r in p.devices[0].export_own_roster() {
            mac.ingest_roster_wire_status(r.wire);
        }
    }
    for (n, p) in friends.iter().enumerate() {
        let f = &p.devices[0];
        for round in 0..6u64 {
            f.post(DEFAULT_CIRCLE.into(), format!("f{n}-{round}"), vec![], None, None, false, false, 1_000 + round).unwrap();
            upload(f, &mut mb);
            if round < 5 {
                f.rotate_circle(DEFAULT_CIRCLE.into());
            }
        }
    }
    old_phone.post(DEFAULT_CIRCLE.into(), "mine".into(), vec![], None, None, false, false, 2_000).unwrap();
    upload(old_phone, &mut mb);
    take(old_phone, mb.values().cloned());
    assert_eq!(bodies(old_phone).len(), 19, "before the loss");
    let of = |n: usize, b: &[String]| b.iter().filter(|x| x.starts_with(&format!("f{n}-"))).count();

    let phone = emptied(&me, 0);
    phone.add_contact_bundle(DEFAULT_CIRCLE.into(), friends[0].devices[0].my_bundle()).unwrap();
    let part = 10;
    let round = mb.len().div_ceil(part);
    let mut reload = Reload::new("some-friends", &mb);

    // One round over the circle before the lists are back: nobody's posts are written off.
    for _ in 0..round {
        reload.launch(&phone, part);
    }
    let b = bodies(&phone);
    assert_eq!((of(1, &b), of(2, &b)), (0, 0), "not known yet: {b:?}");

    lists_back(&mac, &phone);
    for _ in 0..2 * round {
        reload.launch(&phone, part);
    }
    let b = bodies(&phone);
    assert_eq!((of(0, &b), of(1, &b), of(2, &b)), (6, 6, 0), "{b:?}");

    // The third friend's handshake carries who they are and their devices.
    phone.add_contact_bundle(DEFAULT_CIRCLE.into(), friends[2].devices[0].my_bundle()).unwrap();
    for _ in 0..2 * round {
        reload.launch(&phone, part);
    }
    let b = bodies(&phone);
    assert_eq!((of(0, &b), of(1, &b), of(2, &b)), (6, 6, 6), "{b:?}");
    assert!(b.contains(&"mine".to_string()));
    assert_eq!(b.len(), 19);
}
