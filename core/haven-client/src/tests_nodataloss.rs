//! What this app does when its saved history is damaged, older than it should be, from a newer
//! version, or unreadable for a moment: nothing of it may be deleted, written over, reported to the
//! account's other devices as removed, or taken as a reason to delete media.

use super::*;
use crate::covtest_util::tmp_paths;
use crate::engine::cov_engine_tests::befriend;
use crate::scheduled::SchedKind;
use crate::store::at_rest::{self, MemRecordStore, Mode};

const KEY: [u8; 32] = [5u8; 32];

/// A data dir whose files are sealed and generation-numbered, as on a real desktop.
fn sealed() -> Paths {
    let paths = tmp_paths();
    at_rest::set_mode_for(&paths.base, Mode::Sealed(KEY));
    at_rest::set_records_for(&paths.base, Arc::new(MemRecordStore::default()));
    paths
}

fn open(paths: &Paths, seed: u8) -> Arc<Engine> {
    Engine::new(paths.clone(), [seed; 32]).expect("engine builds")
}

fn say(e: &Arc<Engine>, body: &str) {
    // Not `e.post`: its upload goes on in the background and may save this engine once more, over what the
    // test has done to the file since. The app never has two engines on one data dir; these tests do.
    e.social.post(DEFAULT_CIRCLE.into(), body.into(), vec![], None, None, false, false, now_ms()).expect("posted");
    assert!(e.persist());
}

/// Quit, as far as a test can: nothing this engine still has under way reaches the disk any more.
fn quit(e: Arc<Engine>) {
    e.close_for_test();
}

/// Start, say one thing, quit.
fn say_once(paths: &Paths, seed: u8, body: &str) {
    let e = open(paths, seed);
    say(&e, body);
    quit(e);
}

/// What a fresh start finds.
fn found(paths: &Paths, seed: u8) -> Vec<String> {
    let e = open(paths, seed);
    let b = bodies(&e);
    quit(e);
    b
}

fn bodies(e: &Arc<Engine>) -> Vec<String> {
    let mut b: Vec<String> = e.feed(DEFAULT_CIRCLE).into_iter().map(|i| i.body).collect();
    b.sort();
    b
}

/// Put `bytes` in the file's place the way another program does: a new file under the old name.
fn replace(path: &std::path::Path, bytes: &[u8]) {
    let _ = std::fs::remove_file(path);
    std::fs::write(path, bytes).unwrap();
}

fn kept_aside(paths: &Paths) -> Vec<Vec<u8>> {
    std::fs::read_dir(&paths.root)
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().contains(".unreadable-"))
        .map(|e| std::fs::read(e.path()).unwrap())
        .collect()
}

#[tokio::test]
async fn a_damaged_history_file_is_kept_and_the_spare_steps_in() {
    let paths = sealed();
    say_once(&paths, 171, "before");
    replace(&paths.state_file(), b"HSS2 not a state at all, long enough to look like one maybe");
    let e = open(&paths, 171);
    assert_eq!(bodies(&e), ["before"]);
    assert_eq!(kept_aside(&paths).len(), 1, "the damaged file is still there");
    say(&e, "after");
    quit(e);
    assert_eq!(found(&paths, 171), ["after", "before"], "and saving goes on");
}

#[tokio::test]
async fn an_older_version_saving_an_empty_history_over_it_loses_nothing() {
    let paths = sealed();
    say_once(&paths, 172, "before");
    // What a version from before the state was sealed does: can't read it, starts empty, saves that.
    let (empty, _) = crate::covtest_util::engine(172);
    replace(&paths.state_file(), &empty.social.export_state());
    assert_eq!(found(&paths, 172), ["before"]);
}

#[tokio::test]
async fn with_no_copy_left_it_starts_over_reads_everything_again_and_can_save() {
    let paths = sealed();
    say_once(&paths, 173, "before");
    std::fs::write(paths.root.join("mailbox-seen.txt"), "haven/mailbox/default/abc\n").unwrap();
    std::fs::write(paths.root.join("relay-history.journal"), "x").unwrap();
    replace(&paths.state_file(), b"damaged");
    replace(&paths.state_spare_file(), b"damaged too");
    let e = open(&paths, 173);
    assert!(bodies(&e).is_empty());
    assert!(e.started_empty);
    assert_eq!(kept_aside(&paths).len(), 2);
    assert!(e.dyn_state.lock().seen_mailbox.is_empty(), "what was fetched into the lost history is fetched again");
    assert!(!paths.root.join("relay-history.journal").exists());
    // It used to refuse every save here, at every launch, without a word.
    say(&e, "after");
    quit(e);
    assert_eq!(found(&paths, 173), ["after"]);
}

#[tokio::test]
async fn an_older_copy_put_back_is_merged_and_never_replaces_the_newer_one() {
    let paths = sealed();
    let e = open(&paths, 174);
    say(&e, "one");
    let old = std::fs::read(paths.state_file()).unwrap();
    say(&e, "two");
    quit(e);
    replace(&paths.state_file(), &old);
    assert_eq!(found(&paths, 174), ["one", "two"], "the spare has both");
    // The same with no spare: what the older copy holds is still kept.
    let paths = sealed();
    let e = open(&paths, 175);
    say(&e, "one");
    let old = std::fs::read(paths.state_file()).unwrap();
    say(&e, "two");
    quit(e);
    replace(&paths.state_file(), &old);
    std::fs::remove_file(paths.state_spare_file()).unwrap();
    let e = open(&paths, 175);
    assert_eq!(bodies(&e), ["one"]);
    say(&e, "three");
    assert_eq!(found(&paths, 175), ["one", "three"]);
}

#[tokio::test]
async fn a_history_that_cannot_be_read_right_now_stops_the_start_and_is_not_touched() {
    let paths = sealed();
    say_once(&paths, 176, "before");
    let on_disk = std::fs::read(paths.state_file()).unwrap();
    at_rest::set_mode_for(&paths.base, Mode::Locked);
    assert!(Engine::new(paths.clone(), [176u8; 32]).is_err(), "an engine started on nothing would save nothing over it");
    assert_eq!(std::fs::read(paths.state_file()).unwrap(), on_disk);
    assert!(kept_aside(&paths).is_empty());
    at_rest::set_mode_for(&paths.base, Mode::Sealed(KEY));
    assert_eq!(found(&paths, 176), ["before"]);
    // Something else is in the file's way (a folder reads as an error, not as "no file").
    let paths = sealed();
    std::fs::create_dir(paths.state_file()).unwrap();
    assert!(Engine::new(paths, [176u8; 32]).is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn saves_at_the_same_moment_leave_one_whole_and_newest_file() {
    let paths = sealed();
    let e = open(&paths, 177);
    let hands: Vec<_> = (0..6u64)
        .map(|n| {
            let e = e.clone();
            std::thread::spawn(move || {
                for i in 0..5 {
                    e.post_with_ts(DEFAULT_CIRCLE, format!("{n}-{i}"), vec![], now_ms() + n * 100 + i).unwrap();
                    assert!(e.persist());
                }
            })
        })
        .collect();
    for h in hands {
        h.join().unwrap();
    }
    let all = bodies(&e);
    assert_eq!(all.len(), 30);
    quit(e);
    assert_eq!(found(&paths, 177), all);
    assert!(kept_aside(&paths).is_empty());
    assert!(!std::fs::read_dir(&paths.root).unwrap().flatten().any(|f| f.file_name().to_string_lossy().contains("tmp-write")));
}

#[test]
fn nothing_at_all_is_never_saved_as_a_history() {
    let paths = sealed();
    store::write_state(&paths, b"history").unwrap();
    assert!(store::write_state(&paths, b"").is_err());
    assert_eq!(store::read_state(&paths).unwrap(), b"history");
}

#[tokio::test]
async fn a_device_that_started_empty_removes_nothing_from_the_account() {
    use crate::selfsync::removal_intended;
    let mut p = Prefs::default();
    assert!(!removal_intended("circle:fam", &p), "not having a circle is no removal");
    assert!(!removal_intended("contact:aa", &p));
    assert!(removal_intended("blocked:aa", &p), "unblocking is recorded by its absence");
    p.lost = true;
    assert!(!removal_intended("blocked:aa", &p), "unless the settings themselves were lost");

    // A deliberate leave still is one.
    let (e, _) = crate::covtest_util::engine(178);
    let id = e.create_circle("Gone".into());
    e.leave_circle(id.clone());
    assert!(removal_intended(&format!("circle:{id}"), &e.prefs.lock()));
}

#[tokio::test]
async fn damaged_settings_are_kept_and_unblock_nobody() {
    let paths = sealed();
    let mut p = Prefs::load(&paths);
    p.profile.name = "Ada".into();
    p.save(&paths).unwrap();
    replace(&paths.prefs_file(), b"damaged");
    let p = Prefs::load(&paths);
    assert!(p.lost && p.profile.name.is_empty());
    assert_eq!(kept_aside(&paths), vec![b"damaged".to_vec()]);
    assert!(!Prefs::load(&paths).lost, "the next start has the new settings");
}

#[tokio::test]
async fn the_weekly_cleanup_deletes_nothing_while_the_history_is_missing() {
    let paths = sealed();
    let e = open(&paths, 179);
    let photo = e.add_local_media(DEFAULT_CIRCLE, &[7u8; 5000], false);
    let long_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(90 * 86_400);
    let mut aged = 0;
    let mut dirs = vec![paths.root.clone()];
    while let Some(d) = dirs.pop() {
        for f in std::fs::read_dir(&d).unwrap().flatten() {
            if f.file_type().unwrap().is_dir() {
                dirs.push(f.path());
            } else if f.metadata().unwrap().len() >= 5000 {
                std::fs::File::options().write(true).open(f.path()).unwrap().set_modified(long_ago).unwrap();
                aged += 1;
            }
        }
    }
    assert!(aged > 0);
    std::fs::write(paths.root.join(HISTORY_MISSING), b"1").unwrap();
    assert_eq!(e.sweep_unused_media(true).1, 0);
    assert!(e.media_present(&photo));
    // Asked for, it does what was asked.
    assert!(e.cleanup_unused_media().1 > 0);
    assert!(!e.media_present(&photo));
}

#[tokio::test]
async fn a_scheduled_post_waits_for_a_circle_that_is_not_back_yet() {
    let (e, _) = crate::covtest_util::engine(180);
    e.schedule(SchedKind::Post, "still-coming-back".into(), "for later".into(), vec![], None, false, 1);
    e.fire_due_scheduled();
    assert_eq!(e.list_scheduled().len(), 1, "it was dropped before, unsent");
    let id = e.create_circle("Gone".into());
    e.leave_circle(id.clone());
    e.schedule(SchedKind::Post, id, "to a circle I left".into(), vec![], None, false, 1);
    e.fire_due_scheduled();
    assert_eq!(e.list_scheduled().len(), 1, "a circle the person left takes its posts with it");
}

#[tokio::test]
async fn a_friends_posts_survive_the_whole_story_of_december_25() {
    // The history with a friend in it is saved; an older version then saves an empty one over it.
    let paths = sealed();
    let a = open(&paths, 181);
    let (b, _) = crate::covtest_util::engine(182);
    befriend(&a, &b);
    say(&b, "from my friend");
    crate::engine::cov_engine_tests::deliver(&b, &a, DEFAULT_CIRCLE);
    say(&a, "from me");
    let before = bodies(&a);
    assert_eq!(before.len(), 2);
    let people = |e: &Arc<Engine>| e.social.circles().into_iter().map(|c| (c.id, c.member_count)).collect::<Vec<_>>();
    let known = people(&a);
    quit(a);
    let (empty, _) = crate::covtest_util::engine(181);
    replace(&paths.state_file(), &empty.social.export_state());
    let a = open(&paths, 181);
    assert_eq!(bodies(&a), before);
    assert_eq!(people(&a), known);
    assert!(paths.root.join(HISTORY_MISSING).exists(), "what the older version fetched meanwhile is read again");
}

// ── the 7-day copy ──────────────────────────────────────────────────────────────────────────────

use crate::store::week_copy;

/// Enough posts that losing them is a sudden shrink.
fn many(e: &Arc<Engine>, cid: &str) {
    for i in 0..40u64 {
        e.post_with_ts(cid, format!("post {i:02} {}", "x".repeat(120)), vec![], 1_000_000 + i).unwrap();
    }
    assert!(e.persist());
}

#[test]
fn what_counts_as_a_sudden_shrink_and_which_copies_go() {
    // The same cases as Apple's and Android's tests.
    for (old, new, sudden) in [
        (100_000, 74_999, true), (100_000, 75_000, false), (100_000, 0, true), (100_000, 200_000, false),
        (5_000, 1_000, false), (5_096, 1_000, true), (0, 0, false),
    ] {
        assert_eq!(week_copy::is_sudden_shrink(old, new), sudden, "{old} to {new}");
    }
    let (week, now) = (week_copy::KEEP_SECS, 10_000_000);
    assert_eq!(week_copy::to_drop(&[(now, 5), (now - week + 1, 5), (now - week, 5)], now), [2]);
    assert_eq!(week_copy::to_drop(&[(now, 9), (now, 2), (now, 7), (now, 8)], now), [1], "beyond three, the smallest goes");
    assert!(week_copy::to_drop(&[(now + 500, 5)], now).is_empty(), "a clock that was ahead costs nothing");
}

#[tokio::test]
async fn a_history_that_suddenly_shrinks_can_be_brought_back() {
    let paths = sealed();
    let e = open(&paths, 191);
    let (friend, _) = crate::covtest_util::engine(192);
    let cid = e.create_circle("Family".into());
    many(&e, &cid);
    say(&e, "in my own circle");
    assert_eq!(e.history_copy_kept_at(), None, "growing keeps nothing");
    let before = e.feed(&cid).len();

    // Whatever took it: here, another device's word that the circle was left.
    e.prefs.lock().mark_circle_deleted(&cid);
    e.social.leave_circle(cid.clone());
    assert!(e.persist());
    assert!(e.history_copy_kept_at().is_some());
    say(&e, "written since");
    assert_eq!(week_copy::list(&paths).len(), 1, "a normal save adds none");

    // It outlives a restart, and nothing comes back by itself.
    quit(e);
    let e = open(&paths, 191);
    assert!(!e.social.circles().iter().any(|c| c.id == cid));
    std::thread::sleep(std::time::Duration::from_millis(5)); // later than the removal
    assert!(e.restore_history_copy().unwrap());
    assert_eq!(e.feed(&cid).len(), before);
    assert_eq!(bodies(&e), ["in my own circle", "written since"]);
    assert!(!e.prefs.lock().is_circle_deleted(&cid), "or the next sync would take it away again");
    assert_eq!(e.history_copy_kept_at(), None);
    quit(e);
    assert_eq!(open(&paths, 191).feed(&cid).len(), before, "and it is saved");
    drop(friend);
}

#[tokio::test]
async fn blocked_people_do_not_come_back_with_the_copy() {
    let paths = sealed();
    let a = open(&paths, 193);
    let (b, _) = crate::covtest_util::engine(194);
    befriend(&a, &b);
    many(&a, DEFAULT_CIRCLE);
    let them = b.node_id_hex();
    assert_eq!(a.social.contact_node_ids(DEFAULT_CIRCLE.into()).len(), 1);
    std::fs::copy(paths.state_file(), paths.root.join(format!("haven_social_state.week-{}-t", now_ms() / 1000))).unwrap();
    a.block(them);
    assert!(a.restore_history_copy().unwrap());
    assert!(a.social.contact_node_ids(DEFAULT_CIRCLE.into()).is_empty());
}

#[tokio::test]
async fn a_copy_lasts_a_week_and_can_be_erased_sooner() {
    let paths = sealed();
    let e = open(&paths, 195);
    let cid = e.create_circle("Gone".into());
    many(&e, &cid);
    e.leave_circle(cid);
    let at = week_copy::list(&paths)[0].kept_at;
    week_copy::expire_at(&paths, at + week_copy::KEEP_SECS - 1);
    assert_eq!(week_copy::list(&paths).len(), 1);
    // Its photos are wanted as long as it is.
    let photo = e.add_local_media(DEFAULT_CIRCLE, &[9u8; 5000], false);
    let file = std::fs::read_dir(paths.media_dir()).unwrap().flatten().find(|f| f.metadata().unwrap().len() >= 5000).unwrap().path();
    let long_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(90 * 86_400);
    std::fs::File::options().write(true).open(file).unwrap().set_modified(long_ago).unwrap();
    assert_eq!(e.sweep_unused_media(true).1, 0);
    assert!(e.media_present(&photo));
    week_copy::expire_at(&paths, at + week_copy::KEEP_SECS);
    assert!(week_copy::list(&paths).is_empty());
    assert_eq!(e.sweep_unused_media(true).1, 1);

    let cid = e.create_circle("Gone too".into());
    many(&e, &cid);
    e.leave_circle(cid);
    assert!(e.history_copy_kept_at().is_some());
    e.erase_history_copy();
    assert_eq!(e.history_copy_kept_at(), None);
}

#[tokio::test]
async fn a_copy_is_sealed_and_only_its_own_account_can_use_it() {
    // Kept from before this device sealed anything: the copy is sealed all the same.
    let paths = sealed();
    let (plain, _) = crate::covtest_util::engine(196);
    many(&plain, DEFAULT_CIRCLE);
    replace(&paths.state_file(), &plain.social.export_state());
    store::write_state(&paths, b"small").unwrap();
    let copy = &week_copy::list(&paths)[0];
    assert!(haven_ffi::state_is_sealed(std::fs::read(&copy.path).unwrap()));

    let other = open(&{ replace(&paths.state_file(), b""); std::fs::remove_file(paths.state_file()).unwrap(); let _ = std::fs::remove_file(paths.state_spare_file()); paths.clone() }, 197);
    assert!(!other.restore_history_copy().unwrap(), "another account's history never turns up here");
    assert!(bodies(&other).is_empty());
    assert_eq!(week_copy::list(&paths).len(), 1, "and it is not thrown away");
}

#[tokio::test]
async fn a_missing_history_takes_the_copy_by_itself() {
    let paths = sealed();
    let e = open(&paths, 198);
    many(&e, DEFAULT_CIRCLE);
    quit(e);
    let (empty, _) = crate::covtest_util::engine(198);
    store::write_state(&paths, &empty.social.export_state()).unwrap();
    assert_eq!(week_copy::list(&paths).len(), 1);
    replace(&paths.state_file(), b"damaged");
    replace(&paths.state_spare_file(), b"damaged too");
    assert_eq!(found(&paths, 198).len(), 40);
}
