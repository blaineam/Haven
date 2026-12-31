//! Friend requests that wait: the whole add-a-friend handshake with nobody online at the same time,
//! over an in-memory relay (`invite_stub`) that applies the real relay's rules for the lane. A child
//! module of `engine` (private access). No network: both engines run with every transport off, and a
//! person who is "away" is simply an engine nobody ticks — or one that is rebuilt from disk.

use super::invite_stub as relay;
use super::*;
use crate::covtest_util::engine as new_engine;

const R: &str = "6161616161616161616161616161616161616161616161616161616161616161";

/// An engine whose circle uses relay `R`, with a profile name so its request can be told apart.
fn person(seed: u8, name: &str, has_relay: bool) -> (Arc<Engine>, Paths) {
    let (e, paths) = new_engine(seed);
    {
        let mut p = e.prefs.lock();
        p.profile.name = name.into();
        if has_relay {
            p.relays.insert(DEFAULT_CIRCLE.into(), vec![R.into()]);
            p.ensure_relay_entry(R, None, false, true);
        }
        let _ = p.save(&paths);
    }
    relay::open(R);
    (e, paths)
}

fn names(e: &Arc<Engine>) -> Vec<String> {
    let mut n: Vec<String> = e.pending().into_iter().map(|p| p.name).collect();
    n.sort();
    n
}

fn is_friend(e: &Arc<Engine>, other: &Arc<Engine>) -> bool {
    e.contacts().iter().any(|c| c.id_hex.eq_ignore_ascii_case(&other.node_id_hex()))
}

#[tokio::test]
async fn two_friends_who_use_one_link_while_i_am_away_are_both_waiting_when_i_open_the_app() {
    let (me, _) = person(11, "Me", true);
    let (mum, _) = person(12, "Mum", false);
    let (bo, _) = person(13, "Bo", false);
    let link = me.invite_uri();
    for friend in [&mum, &bo] {
        assert!(friend.connect_by_link(link.clone(), true));
        friend.friend_invite_tick().await;
    }
    assert!(me.pending().is_empty(), "I have been away the whole time");
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Bo", "Mum"]);
}

/// Same data dir, new process: what an app does when it is opened again days later.
fn reopen(paths: &Paths, seed: u8) -> Arc<Engine> {
    Engine::new(paths.clone(), [seed; 32]).expect("reopens")
}

fn days(n: u64) {
    relay::SKEW.with(|s| *s.borrow_mut() += n * 24 * 3600);
}

#[tokio::test]
async fn the_whole_handshake_works_with_never_two_people_online_at_once() {
    let (me, _) = person(21, "Me", true);
    let (mum, mum_paths) = person(22, "Mum", false);
    let (bo, _) = person(23, "Bo", false);
    let link = me.invite_uri();
    // Mum scans and closes the app. I open mine: her request is there.
    assert!(mum.connect_by_link(link.clone(), true));
    mum.friend_invite_tick().await;
    drop(mum);
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
    let mum_hex = me.pending()[0].id_hex.clone();
    me.approve(mum_hex.clone());
    me.friend_invite_note_approved(&mum_hex).await;
    // Mum opens a fresh process: no request comes up on HER side, we are simply friends.
    let mum = reopen(&mum_paths, 22);
    mum.friend_invite_tick().await;
    assert!(mum.pending().is_empty(), "my approval is not a request to her");
    assert!(is_friend(&mum, &me) && is_friend(&me, &mum));
    // The link did not end with the first friend: it is unchanged, and the next one gets through.
    assert_eq!(me.invite_uri(), link);
    assert!(bo.connect_by_link(link, true));
    bo.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Bo"], "and nobody already answered is asked about again");
}

#[tokio::test]
async fn a_request_is_still_there_after_a_restart_even_with_the_relay_gone() {
    let (me, paths) = person(31, "Me", true);
    let (mum, _) = person(32, "Mum", false);
    assert!(mum.connect_by_link(me.invite_uri(), true));
    mum.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
    drop(me);
    relay::unplug(R);
    let me = reopen(&paths, 31);
    assert_eq!(names(&me), ["Mum"]);
    // A request heard live (no relay involved) is kept the same way.
    let (cy, _) = person(33, "Cy", false);
    relay::unplug(R);
    me.handle_hello(&cy.hello_payload(DEFAULT_CIRCLE).unwrap());
    let me = reopen(&paths, 31);
    assert_eq!(names(&me), ["Cy", "Mum"]);
    // Answered or blocked ones do not come back.
    me.approve(cy.node_id_hex());
    me.block(mum.node_id_hex());
    assert!(reopen(&paths, 31).pending().is_empty());
}

#[tokio::test]
async fn a_friend_who_is_offline_when_they_scan_sends_it_once_they_are_back() {
    let (me, _) = person(41, "Me", true);
    let (mum, paths) = person(42, "Mum", false);
    let link = me.invite_uri();
    let held = relay::unplug(R);
    assert!(mum.connect_by_link(link, true));
    mum.friend_invite_tick().await;
    drop(mum);
    relay::plug(R, held);
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty());
    let mum = reopen(&paths, 42);
    mum.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
}

#[tokio::test]
async fn away_for_longer_than_a_relay_keeps_things_still_works() {
    let (me, me_paths) = person(51, "Me", true);
    let (mum, _) = person(52, "Mum", false);
    me.prefs.lock().save(&me_paths).unwrap();
    assert!(mum.connect_by_link(me.invite_uri(), true));
    mum.friend_invite_tick().await;
    let first = relay::keys(R);
    // Within the week nothing is re-sent; after it, the same slot is written again.
    days(3);
    relay::unplug(R);
    relay::open(R);
    mum.friend_invite_tick().await;
    assert!(relay::keys(R).is_empty(), "already sent this week");
    days(5);
    mum.friend_invite_tick().await;
    assert_eq!(relay::keys(R), first, "re-sent to the very same place");
    // I approve; the relay drops the answer before Mum returns. She asks again, I answer again.
    me.friend_invite_tick().await;
    let hex = mum.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    relay::unplug(R);
    relay::open(R);
    days(20);
    mum.friend_invite_tick().await;
    assert!(!is_friend(&mum, &me));
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty(), "she is a friend already: no second prompt");
    mum.friend_invite_tick().await;
    assert!(is_friend(&mum, &me));
}

#[tokio::test]
async fn sending_twice_asks_once_and_costs_nothing_while_it_waits() {
    let (me, _) = person(61, "Me", true);
    let (mum, _) = person(62, "Mum", false);
    let link = me.invite_uri();
    for _ in 0..2 {
        assert!(mum.connect_by_link(link.clone(), true));
        mum.friend_invite_tick().await;
    }
    assert_eq!(relay::keys(R).len(), 1, "her slot");
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"], "asked about once");
    me.friend_invite_tick().await;
    relay::take_gets();
    me.friend_invite_tick().await;
    assert!(relay::take_gets().is_empty(), "a request on screen is not downloaded over and over");
    // Approved: it is answered, and she clears her own slot once she has the answer.
    let hex = mum.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    mum.friend_invite_tick().await;
    assert!(is_friend(&mum, &me));
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty());
}

#[tokio::test]
async fn an_ignored_request_stays_away_for_a_month_or_until_a_newer_link() {
    let (me, paths) = person(71, "Me", true);
    let (pest, _) = person(72, "Pest", false);
    assert!(pest.connect_by_link(me.invite_uri(), true));
    pest.friend_invite_tick().await;
    me.friend_invite_tick().await;
    let before = relay::keys(R);
    me.dismiss(pest.node_id_hex());
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty(), "the parked request does not come back");
    me.handle_hello(&pest.hello_payload(DEFAULT_CIRCLE).unwrap());
    assert!(me.pending().is_empty(), "nor does their app saying hello again");
    assert_eq!(relay::keys(R), before, "nothing on the relay tells them");
    let me = reopen(&paths, 71);
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty(), "remembered across a restart");
    // The same link after a month may ask again (they still want to).
    days(31);
    pest.friend_invite_tick().await;
    me.handle_hello(&pest.hello_payload(DEFAULT_CIRCLE).unwrap());
    assert_eq!(names(&me), ["Pest"]);
    // Ignored again — but I then hand them a NEW link: that request is wanted.
    me.dismiss(pest.node_id_hex());
    days(1);
    for i in me.prefs.lock().friend_invites_issued.iter_mut() {
        i.consumed_at = 1;
    }
    assert!(pest.connect_by_link(me.invite_uri(), true));
    pest.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Pest"]);
}

#[tokio::test]
async fn blocked_people_junk_and_other_links_never_reach_the_screen() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(81, "Me", true);
    let (foe, _) = person(82, "Foe", false);
    let link = me.invite_uri();
    me.block(foe.node_id_hex());
    assert!(foe.connect_by_link(link.clone(), true));
    foe.friend_invite_tick().await;
    // A stranger without the link can only write well-formed noise under my prefix.
    let bundle = haven_p2p::identity::HavenId::from_bytes(&me.account_bundle()).unwrap();
    let forged = fi::FriendTicket::issue(&bundle, friend_invite_now(), vec![R.into()], vec![]);
    let slot = fi::new_slot();
    let key = forged.for_slot(&slot).drop_key();
    assert_eq!(relay::put(R, &key, &fi::slot_drop_wire(&forged, &slot, fi::blob_expires(friend_invite_now()), b"x")), Some(true));
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty());
    relay::take_gets();
    me.friend_invite_tick().await;
    assert!(!relay::take_gets().contains(&key), "noise is fetched once, not every few seconds");
    assert!(relay::keys(R).iter().all(|k| !k.ends_with(".grant")), "and nobody was answered");
}

#[tokio::test]
async fn a_link_holder_cannot_answer_for_me_or_take_someone_elses_answer() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(91, "Me", true);
    let (mum, _) = person(92, "Mum", false);
    let (eve, _) = person(93, "Eve", false);
    let link = me.invite_uri();
    assert!(mum.connect_by_link(link.clone(), true));
    mum.friend_invite_tick().await;
    // Eve has the link, so she can write the shared answer key. Her identity is not the one promised.
    let t = fi::FriendTicket::parse_text(&format!("haven-friend:{}", Engine::friend_invite_extract(&link).unwrap())).unwrap();
    let fake = fi::invite_grant_wire(&t, fi::blob_expires(friend_invite_now()), &eve.hello_payload(DEFAULT_CIRCLE).unwrap());
    assert_eq!(relay::put(R, &t.grant_key(), &fake), Some(true));
    mum.friend_invite_tick().await;
    assert!(!is_friend(&mum, &eve) && !is_friend(&mum, &me) && mum.pending().is_empty());
    assert!(!mum.prefs.lock().friend_invites_accepted[0].granted, "still waiting for me");
    // Mum's approval is not Eve's: Eve's own request stays unanswered until I answer it.
    me.friend_invite_tick().await;
    let hex = mum.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    assert!(eve.connect_by_link(link, true));
    eve.friend_invite_tick().await;
    eve.friend_invite_tick().await;
    assert!(!is_friend(&eve, &me));
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Eve"]);
}

#[tokio::test]
async fn both_directions_work_with_an_older_haven_on_the_other_side() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(101, "Me", true);
    let (old, _) = person(102, "Old", false);
    let (new, _) = person(103, "New", false);
    let link = me.invite_uri();
    let t = fi::FriendTicket::parse_text(&format!("haven-friend:{}", Engine::friend_invite_extract(&link).unwrap())).unwrap();
    // An older app writes the shared key, with an expiry counted from the link's date…
    let shared = |who: &Arc<Engine>| fi::invite_drop_wire(&t, t.issued_at + fi::DEFAULT_TTL_SECS, &who.hello_payload(DEFAULT_CIRCLE).unwrap());
    assert_eq!(relay::put(R, &t.drop_key(), &shared(&old)), Some(true));
    // …and a newer friend on the same link does not write over it.
    assert!(new.connect_by_link(link, true));
    new.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["New", "Old"]);
    let hex = old.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    let answer = relay::get(R, &t.grant_key()).unwrap().expect("answered where an older app looks");
    assert!(fi::open_invite_blob(&t, true, &answer, friend_invite_now()).is_ok());
    // Once read, it does not stay where every holder of the link can look…
    let left = relay::get(R, &t.drop_key()).unwrap().expect("overwritten, not deleted");
    assert_eq!(fi::open_invite_blob(&t, false, &left, friend_invite_now()).unwrap(), b"");
    // …and the next friend on an older app gets through the same way.
    let (old2, _) = person(104, "Older", false);
    assert_eq!(relay::put(R, &t.drop_key(), &shared(&old2)), Some(true));
    relay::SKEW.with(|s| *s.borrow_mut() += 700);
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["New", "Older"]);
    // An answer at the shared key still completes a request an older version of my app sent there.
    let (me2, _) = person(105, "Me2", true);
    let link2 = me2.invite_uri();
    let t2 = fi::FriendTicket::parse_text(&format!("haven-friend:{}", Engine::friend_invite_extract(&link2).unwrap())).unwrap();
    assert!(new.connect_by_link(link2, true));
    new.prefs.lock().friend_invites_accepted.last_mut().unwrap().shared = true;
    new.friend_invite_tick().await;
    let grant = fi::invite_grant_wire(&t2, fi::blob_expires(friend_invite_now()), &me2.hello_payload(DEFAULT_CIRCLE).unwrap());
    relay::put(R, &t2.grant_key(), &grant);
    new.friend_invite_tick().await;
    assert!(is_friend(&new, &me2));
}

#[tokio::test]
async fn state_saved_by_an_older_version_carries_over() {
    let (me, paths) = person(111, "Me", true);
    let (mum, mum_paths) = person(112, "Mum", false);
    assert!(mum.connect_by_link(me.invite_uri(), true));
    // As the older version left things: a request at the shared key only, seen but not answered.
    let t = haven_p2p::friend_invite::FriendTicket::parse_text(&me.prefs.lock().friend_invites_issued[0].ticket).unwrap();
    let hello = mum.hello_payload(DEFAULT_CIRCLE).unwrap();
    relay::put(R, &t.drop_key(), &haven_p2p::friend_invite::invite_drop_wire(&t, friend_invite_now() + 1000, &hello));
    for (e, p, side) in [(&me, &paths, 0), (&mum, &mum_paths, 1)] {
        e.prefs.lock().save(p).unwrap();
        let f = p.root.join("prefs.json");
        let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&f).unwrap()).unwrap();
        for k in ["friend_requests", "friend_requests_ignored"] {
            v.as_object_mut().unwrap().remove(k);
        }
        if side == 0 {
            let i = v["friend_invites_issued"][0].as_object_mut().unwrap();
            i.remove("guests");
            i.insert("acceptor_hex".into(), mum.node_id_hex().into());
        } else {
            let a = v["friend_invites_accepted"][0].as_object_mut().unwrap();
            for k in ["slot", "landed_at", "shared", "sealed"] {
                a.remove(k);
            }
            a.insert("drop_landed".into(), true.into());
        }
        std::fs::write(&f, serde_json::to_vec(&v).unwrap()).unwrap();
    }
    let (me, mum) = (reopen(&paths, 111), reopen(&mum_paths, 112));
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
    let hex = mum.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    mum.friend_invite_tick().await;
    assert!(is_friend(&mum, &me));
}

#[tokio::test]
async fn a_request_an_older_version_sent_is_sent_again_sealed_and_its_old_copy_goes() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(161, "Me", true);
    let (mum, _) = person(162, "Mum", false);
    let (bo, _) = person(163, "Bo", false);
    let link = me.invite_uri();
    let t = fi::FriendTicket::parse_text(&format!("haven-friend:{}", Engine::friend_invite_extract(&link).unwrap())).unwrap();
    for (n, who) in [&mum, &bo].into_iter().enumerate() {
        assert!(who.connect_by_link(link.clone(), true));
        // Sent an hour ago, by the version before this one: at the slot and at the shared key.
        {
            let mut p = who.prefs.lock();
            let a = p.friend_invites_accepted.last_mut().unwrap();
            (a.drop_landed, a.landed_at, a.shared) = (true, friend_invite_now() - 3600, true);
        }
        let hello = mum.hello_payload(DEFAULT_CIRCLE).unwrap();
        if n == 0 {
            relay::put(R, &t.drop_key(), &fi::invite_drop_wire(&t, fi::blob_expires(friend_invite_now()), &hello));
        }
    }
    let at_shared = || fi::open_invite_blob(&t, false, &relay::get(R, &t.drop_key()).unwrap().unwrap(), friend_invite_now()).unwrap();
    bo.friend_invite_tick().await;
    assert!(!at_shared().is_empty(), "somebody else's request is left alone");
    mum.friend_invite_tick().await;
    assert!(at_shared().is_empty(), "her own old copy is gone at once, not next week");
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Bo", "Mum"]);
}

#[tokio::test]
async fn a_request_opens_only_for_the_links_owner_and_the_link_stays_good() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(171, "Me", true);
    let (mum, _) = person(172, "Mum", false);
    let (eve, _) = person(173, "Eve", false);
    let link = me.invite_uri();
    assert!(mum.connect_by_link(link.clone(), true));
    mum.friend_invite_tick().await;
    // Every blob there is, against somebody else who has the link.
    let text = format!("haven-friend:{}", Engine::friend_invite_extract(&link).unwrap());
    let t = fi::FriendTicket::parse_text(&text).unwrap();
    let held = relay::keys(R);
    assert_eq!(held.len(), 1);
    for key in &held {
        let blob = relay::get(R, key).unwrap().unwrap();
        let now = friend_invite_now();
        assert!(eve.social.friend_invite_open_answer(vec![text.clone()], key.clone(), blob.clone(), now).is_none());
        assert!(fi::open_invite_blob(&t, false, &blob, now).is_err() && fi::open_slot_drop(&t, &blob, now).is_err());
        assert_eq!(hex::encode(me.social.friend_invite_open_answer(vec![text.clone()], key.clone(), blob, now).unwrap().payload),
                   hex::encode(mum.invite_hello().unwrap()));
    }
    // Both ask, both are asked about, both are answered: one approval does not use the link up.
    assert!(eve.connect_by_link(link.clone(), true));
    eve.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Eve", "Mum"]);
    for friend in [&mum, &eve] {
        let hex = friend.node_id_hex();
        me.approve(hex.clone());
        me.friend_invite_note_approved(&hex).await;
        friend.friend_invite_tick().await;
        assert!(is_friend(friend, &me));
    }
    assert_eq!(me.invite_uri(), link);
}

#[tokio::test]
async fn a_link_made_long_ago_still_takes_a_request() {
    use haven_p2p::friend_invite as fi;
    let (me, _) = person(181, "Me", true);
    let (mum, _) = person(182, "Mum", false);
    // Whether a link is still good is its owner's setting, which the link does not carry.
    let bundle = haven_p2p::identity::HavenId::from_bytes(&me.account_bundle()).unwrap();
    let t = fi::FriendTicket::issue(&bundle, friend_invite_now() - 111 * 24 * 3600, vec![R.into()], vec![]);
    let text = t.encode_text();
    let base = me.invite_uri();
    let link = format!("{}?t={}{}", &base[..base.find('?').unwrap()], text.strip_prefix("haven-friend:").unwrap(), &base[base.find('#').unwrap()..]);
    assert!(mum.connect_by_link(link, true));
    mum.friend_invite_tick().await;
    let key = relay::keys(R).pop().expect("the relay took it");
    let blob = relay::get(R, &key).unwrap().unwrap();
    let a = me.social.friend_invite_open_answer(vec![text], key, blob, friend_invite_now() + 29 * 24 * 3600).unwrap();
    assert_eq!(friend_invite_hello_sender(&a.payload), Some(mum.node_id_hex().to_lowercase()));
}

#[tokio::test]
async fn a_link_that_many_people_have_used_takes_the_next_one() {
    let (me, _) = person(191, "Me", true);
    let (mum, _) = person(192, "Mum", false);
    let link = me.invite_uri();
    let now = friend_invite_now();
    let full = |granted_at: u64, seen_at: u64| -> Vec<crate::store::InviteGuest> {
        (0..MAX_LINK_GUESTS)
            .map(|n| crate::store::InviteGuest { slot: format!("{n:064x}"), acceptor_hex: format!("{:064x}", n + 1000), seen_at, granted_at })
            .collect()
    };
    me.prefs.lock().friend_invites_issued[0].guests = full(0, now);
    assert!(mum.connect_by_link(link, true));
    mum.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert!(me.pending().is_empty(), "64 are waiting for an answer already");
    me.prefs.lock().friend_invites_issued[0].guests = full(now, now);
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
    assert_eq!(me.prefs.lock().friend_invites_issued[0].guests.len(), MAX_LINK_GUESTS);
}

#[tokio::test]
async fn taking_someone_out_again_takes_the_request_back() {
    let (me, _) = person(121, "Me", true);
    let (mum, _) = person(122, "Mum", false);
    assert!(mum.connect_by_link(me.invite_uri(), true));
    mum.friend_invite_tick().await;
    mum.remove_from_circle(DEFAULT_CIRCLE.into(), me.node_id_hex());
    days(8);
    mum.friend_invite_tick().await;
    assert!(mum.prefs.lock().friend_invites_accepted.is_empty());
    // Someone I removed who answers my link again is asked about, never re-added on their word.
    let (bo, _) = person(123, "Bo", false);
    crate::engine::cov_engine_tests::befriend(&me, &bo);
    me.remove_from_circle(DEFAULT_CIRCLE.into(), bo.node_id_hex());
    assert!(bo.connect_by_link(me.invite_uri(), true));
    bo.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert!(names(&me).contains(&"Bo".to_string()));
}

#[tokio::test]
async fn an_answer_sent_on_the_links_last_day_is_read_when_i_come_back() {
    let (me, _) = person(131, "Me", true);
    let (mum, _) = person(132, "Mum", false);
    let link = me.invite_uri();
    days(29);
    assert!(mum.connect_by_link(link.clone(), true));
    mum.friend_invite_tick().await;
    days(10); // the link has expired, and I open the app for the first time since making it
    assert_ne!(me.invite_uri(), link, "an expired link is not shared any more");
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
}

#[tokio::test]
async fn a_link_that_names_only_relays_i_left_is_replaced() {
    let (me, _) = person(141, "Me", true);
    let link = me.invite_uri();
    let other = "62".repeat(32);
    {
        let mut p = me.prefs.lock();
        p.relays.insert(DEFAULT_CIRCLE.into(), vec![other.clone()]);
        p.ensure_relay_entry(&other, None, false, true);
    }
    let fresh = me.invite_uri();
    assert_ne!(fresh, link);
    assert_eq!(me.invite_uri(), fresh, "and then stays put");
}

#[tokio::test]
async fn a_detailed_profile_photo_does_not_stop_a_request_or_its_answer() {
    let (me, _) = person(151, "Me", true);
    let (mum, _) = person(152, "Mum", false);
    // What a busy 192-pixel photo comes to on the wire.
    for e in [&me, &mum] {
        e.prefs.lock().profile.avatar = format!("data:image/jpeg;base64,{}", "A".repeat(16_000));
        assert!(e.hello_payload(DEFAULT_CIRCLE).unwrap().len() > haven_p2p::friend_invite::MAX_INVITE_BLOB);
        assert!(e.invite_hello().unwrap().len() < 9_000);
    }
    println!("hello without a photo: {} bytes", me.invite_hello().unwrap().len());
    assert!(mum.connect_by_link(me.invite_uri(), true));
    mum.friend_invite_tick().await;
    me.friend_invite_tick().await;
    assert_eq!(names(&me), ["Mum"]);
    let hex = mum.node_id_hex();
    me.approve(hex.clone());
    me.friend_invite_note_approved(&hex).await;
    mum.friend_invite_tick().await;
    assert!(is_friend(&mum, &me));
}
