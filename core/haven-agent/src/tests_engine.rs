//! The idempotency design leans on one property of the REAL engine: a post authored at a given `created_at`
//! has an id fixed by (author, time), so authoring it again at the same time is the same post. This runs
//! the real `haven-client` Engine (offline, throwaway data directory) to prove it, and that a flushed
//! post is found again after a restart.

use haven_client::covtest_util::{engine, tmp_paths};
use haven_client::engine::Engine;

use crate::enginebox::EnginePoster;
use crate::service::{Attach, Poster};

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64
}

fn feed_bodies(e: &std::sync::Arc<Engine>) -> Vec<String> {
    e.feed("default").into_iter().map(|i| i.body).collect()
}

#[test]
fn authoring_the_same_post_at_the_same_time_twice_is_one_post() {
    let (e, paths) = engine(7);
    let poster = EnginePoster::new(e.clone(), &paths.root);
    let ts = now_ms();
    let first = poster.author("default", "Fresh bread today!", None, ts).unwrap();
    let again = poster.author("default", "Fresh bread today!", None, ts).unwrap();
    assert_eq!(first, again, "same time, same id");
    let n = feed_bodies(&e).iter().filter(|b| *b == "Fresh bread today!").count();
    assert_eq!(n, 1, "the feed holds one item, not two");
    assert_eq!(poster.find("default", ts), Some(first.clone()));
    assert_eq!(poster.find("default", ts + 1), None);
    // A different time is a different post.
    let other = poster.author("default", "Fresh bread today!", None, ts + 1).unwrap();
    assert_ne!(other, first);
}

#[test]
fn a_flushed_post_is_found_again_after_a_restart() {
    let paths = tmp_paths();
    let ts = 1_800_000_000_555u64;
    let id = {
        let e = Engine::new(paths.clone(), [9u8; 32]).unwrap();
        let poster = EnginePoster::new(e.clone(), &paths.root);
        let id = poster.author("default", "Persisted", None, ts).unwrap();
        poster.flush();
        id
    };
    let e = Engine::new(paths.clone(), [9u8; 32]).unwrap();
    let poster = EnginePoster::new(e, &paths.root);
    assert_eq!(poster.find("default", ts), Some(id), "recovery after a crash can see it");
}

#[test]
fn circles_lists_posting_circles_and_never_a_direct_message() {
    let (e, paths) = engine(3);
    let id = e.create_circle("Shop regulars".into());
    let dm = e.dm_circle_id(&"ab".repeat(32));
    let poster = EnginePoster::new(e.clone(), &paths.root);
    let circles = poster.circles();
    assert!(circles.iter().any(|c| c.id == "default"));
    assert!(circles.iter().any(|c| c.id == id && c.name == "Shop regulars"));
    assert!(circles.iter().all(|c| !c.id.starts_with("dm:") && c.id != dm));
}

#[test]
fn a_picture_is_sealed_to_the_circle_it_is_posted_to() {
    let (e, paths) = engine(5);
    let poster = EnginePoster::new(e.clone(), &paths.root);
    let img = image::RgbImage::from_fn(30, 30, |x, y| image::Rgb([x as u8 * 8, y as u8 * 8, 77]));
    let mut png = Vec::new();
    image::DynamicImage::ImageRgb8(img).write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png).unwrap();
    let attach = Attach { kind: crate::media::Kind::Png, bytes: png, raw_sha: [0; 32] };
    let id = poster.author("default", "With a picture", Some(&attach), now_ms()+10).unwrap();
    let item = e.feed("default").into_iter().find(|i| i.id == id).expect("the post is in the feed");
    assert!(item.media.iter().any(|m| !m.starts_with("preview:")), "it carries its media reference");
    assert!(e.media_bytes("default", item.media.iter().find(|m| !m.starts_with("preview:")).unwrap()).is_some(), "and this device can open it");
}

#[test]
fn the_device_has_a_name_the_owner_can_set() {
    let name = haven_client::covtest_util::with_env(&[("HAVEN_DEVICE_NAME", "Shoutfetti on the NAS")], || haven_client::roster::DeviceRoster::device_name());
    assert_eq!(name, "Shoutfetti on the NAS");
    let marked = haven_ffi::web_device_name("Mallory".into());
    let name = haven_client::covtest_util::with_env(&[("HAVEN_DEVICE_NAME", &marked)], || haven_client::roster::DeviceRoster::device_name());
    assert!(haven_ffi::is_web_device_name(marked.clone()), "the test name really is marked");
    assert!(!haven_ffi::is_web_device_name(name.clone()), "a name cannot carry the web-device mark");
    assert!(name.ends_with("desktop"));
}
