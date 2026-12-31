//! With files written by other programs (ffmpeg, libwebp, Pillow), see `tests/fixtures/README.md`.

use super::*;
use crate::read::Plays;

const PHOTO: &[u8] = include_bytes!("../tests/fixtures/photo.gif");
const WEBP: &[u8] = include_bytes!("../tests/fixtures/photo.webp");
const SOFT: &[u8] = include_bytes!("../tests/fixtures/soft.png");
const STICKER: &[u8] = include_bytes!("../tests/fixtures/sticker.gif");
const MOST: usize = 16 << 20;

struct Seen { w: usize, h: usize, plays: Plays, us: Vec<u64>, frames: Vec<Vec<u8>> }

fn play(b: &[u8]) -> Seen {
    let mut r = Reader::open(&b.into()).expect("an animation");
    let mut s = Seen { w: r.w, h: r.h, plays: r.plays, us: vec![], frames: vec![] };
    while let Next::Frame(us) = r.next().expect("a whole file") { s.us.push(us); s.frames.push(r.canvas.clone()); }
    s
}
fn smaller(b: &[u8], o: Options) -> Vec<u8> {
    match prepare(b.to_vec(), o) { Done::Smaller(v) => v, d => panic!("not made smaller: {}", match d { Done::Kept(_) => "kept", Done::Still => "still", _ => "too large" }) }
}
/// Mean difference of what is seen on white, 0 to 255, at the size of `b`.
fn differ(a: &Seen, b: &Seen, i: usize) -> f64 {
    let mut small = vec![];
    scale::Scaler::new((a.w, a.h), (b.w, b.h)).run(&a.frames[i], &mut small);
    let on = |p: &[u8], c: usize| (p[c] as f64 * p[3] as f64 + 255.0 * (255 - p[3]) as f64) / 255.0;
    small.chunks_exact(4).zip(b.frames[i].chunks_exact(4)).map(|(p, q)| (0..3).map(|c| (on(p, c) - on(q, c)).abs()).sum::<f64>() / 3.0).sum::<f64>() / (b.w * b.h) as f64
}

#[test]
fn a_photo_gif_gets_smaller_and_keeps_moving() {
    let made = smaller(PHOTO, Options::usual(MOST));
    assert!(made.len() * 10 < PHOTO.len() * 8, "{} of {}", made.len(), PHOTO.len());
    let (a, b) = (play(PHOTO), play(&made));
    assert_eq!(a.us.len(), 14);
    assert_eq!(a.us, b.us, "every frame, for as long as before");
    assert_eq!(a.plays, Plays::Times(5));
    assert_eq!(a.plays, b.plays);
    for i in 0..14 { let d = differ(&a, &b, i); assert!(d < 4.0, "frame {i} is off by {d}"); }
    assert!(b.frames.windows(2).all(|f| f[0] != f[1]), "it moves");
}

#[test]
fn a_smaller_one_is_not_tried_again_and_says_nothing_about_its_maker() {
    assert!(PHOTO.windows(5).any(|w| w == b"taken"));
    let made = smaller(PHOTO, Options::usual(MOST));
    assert!(!made.windows(5).any(|w| w == b"taken"));
    assert!(is_marked(&made) && !is_marked(PHOTO));
    assert_eq!(prepare(made.clone(), Options::usual(MOST)), Done::Kept(made));
}

#[test]
fn what_is_see_through_stays_see_through_when_it_turns_so_again() {
    let made = smaller(STICKER, Options { edge: 420, ..Options::usual(MOST) });
    let (a, b) = (play(STICKER), play(&made));
    assert_eq!((a.us.clone(), a.plays), (b.us.clone(), b.plays));
    assert_eq!(b.w.max(b.h), 420);
    for i in 0..a.frames.len() {
        let clear = |s: &Seen| s.frames[i].chunks_exact(4).filter(|p| p[3] == 0).count() as f64 / (s.w * s.h) as f64;
        assert!((clear(&a) - clear(&b)).abs() < 0.01, "frame {i}");
        let d = differ(&a, &b, i);
        assert!(d < 4.0, "frame {i} is off by {d}");
    }
}

#[test]
fn soft_edges_need_a_webp() {
    let made = match prepare(SOFT.to_vec(), Options::usual(MOST)) { Done::Smaller(v) => v, _ => panic!("Android can't play a PNG") };
    assert!(made.starts_with(b"RIFF"));
    let (a, b) = (play(SOFT), play(&made));
    assert_eq!((a.us, a.plays), (b.us.clone(), b.plays));
    for (x, y) in a.frames.iter().zip(&b.frames) {
        assert!(x.chunks_exact(4).zip(y.chunks_exact(4)).all(|(p, q)| p == q || (p[3] == 0 && q[3] == 0)), "without loss");
    }
}

#[test]
fn a_webp_is_already_small_and_only_loses_its_camera_data() {
    let Done::Kept(kept) = prepare(WEBP.to_vec(), Options::usual(MOST)) else { panic!() };
    assert!(WEBP.windows(4).any(|w| w == b"EXIF") && !kept.windows(4).any(|w| w == b"EXIF"));
    let (a, b) = (play(WEBP), play(&kept));
    assert!(a.us == b.us && a.frames == b.frames && a.plays == b.plays);
}

/// 60 pictures a second don't exist in a GIF. The pace stays, some frames go.
#[test]
fn a_faster_one_keeps_its_pace() {
    let made = smaller(WEBP, Options { least: 150_000, goal: 150_000, ..Options::usual(200_000) });
    assert!(made.starts_with(b"GIF89a") && made.len() <= 200_000);
    let (a, b) = (play(WEBP), play(&made));
    let (x, y) = (a.us.iter().sum::<u64>() as i64, b.us.iter().sum::<u64>() as i64);
    assert!((x - y).abs() <= 20_000, "{x} and {y}");
    assert!(b.us.iter().all(|&u| u >= 20_000) && b.us.len() >= 12, "{:?}", b.us);
}

#[test]
fn over_the_limit_it_is_made_to_fit_and_never_becomes_a_still() {
    for most in [500_000, 200_000, 60_000] {
        // Even with "smaller" switched off.
        let made = smaller(PHOTO, Options::as_it_is(most));
        assert!(made.len() <= most);
        assert_eq!(play(&made).us, play(PHOTO).us);
    }
    assert_eq!(prepare(PHOTO.to_vec(), Options::as_it_is(2_000)), Done::TooLarge);
}

#[test]
fn switched_off_it_changes_no_pixel() {
    let Done::Kept(kept) = prepare(PHOTO.to_vec(), Options::as_it_is(MOST)) else { panic!() };
    assert!(play(&kept).frames == play(PHOTO).frames && !is_marked(&kept));
    assert!(!kept.windows(5).any(|w| w == b"taken"));
}

#[test]
fn stills_and_other_things_are_not_its_business() {
    let mut one = vec![];
    let mut count = 0;
    let (head, _) = clean::walk_gif(PHOTO, |k, b| if k == clean::Block::Picture && count < 2 { count += 1; one.extend_from_slice(b); }).unwrap();
    let still = [&PHOTO[..head], &one, &[0x3B]].concat();
    for b in [&still[..], b"", b"GIF89a", b"RIFF", b"\x89PNG\r\n\x1a\n", b"\xFF\xD8\xFF hello", b"nothing"] {
        assert_eq!(prepare(b.to_vec(), Options::usual(MOST)), Done::Still);
    }
}

/// Broken files come out as they went in, or not at all.
#[test]
fn damaged_files_do_no_harm() {
    let mut seed = 7u32;
    let mut next = |n: usize| { seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223); (seed >> 8) as usize % n };
    for (file, rounds) in [(SOFT, 150), (STICKER, 12), (PHOTO, 12), (WEBP, 12)] {
        for _ in 0..rounds {
            let mut b = file.to_vec();
            if next(2) == 0 { b.truncate(next(file.len())); }
            for _ in 0..next(6) { if !b.is_empty() { let (i, v) = (next(b.len().min(3000)), next(256)); b[i] = v as u8; } }
            let was = b.clone();
            match prepare(b, Options::usual(MOST)) {
                Done::Smaller(v) => assert!(play(&v).us.len() > 1),
                Done::Kept(v) => assert!(v.len() <= was.len() + 1),
                _ => {}
            }
        }
    }
}
