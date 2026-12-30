//! Playing a video while the rest of it is still on its way.
//!
//! A sealed blob is one AES-256-GCM message: its tag is at the end, so nothing of it is proven until all
//! of it is here. To show the beginning sooner without ever trusting unproven bytes, the author lists the
//! SHA-256 of each piece of the video INSIDE the signed post. A reader decrypts the pieces as they come and
//! hands on only those whose hash is the one the author signed. What is sealed, to whom and how does not
//! change, the relay learns nothing new, and the finished file is still opened and checked as a whole
//! (tag, then content address) before it is kept.
//!
//! The list travels as one more entry of `media`:
//!
//! `poster:<video>,<total bytes>,<piece bytes>,<base64url of the 16-byte hashes>:<poster ref>`
//!
//! It is shaped like a poster marker on purpose: apps that predate it either drop it when the post arrives
//! (its first half is no media ref) or take it for one more marker, and show nothing for it. A `pieces:`
//! scheme of its own would have shown up in them as an empty slide.

use crate::mediaref;
use crate::social::{content_key_of_epoch_from_tail, content_key_from_tail};
use crate::identity::Identity;
use ctr::cipher::{KeyIvInit, StreamCipher, StreamCipherSeek};
use data_encoding::BASE64URL_NOPAD;
use sha2::{Digest, Sha256};
use std::io::Read;
use std::ops::Range;

const SCHEME: &str = "poster:";
/// Bytes of each piece's SHA-256 that are kept: 128 bits, so a relay cannot find other bytes that fit.
const HASH: usize = 16;
/// Pieces per video, at most. It bounds the entry's length.
const MAX_PIECES: u64 = 64;
/// Smaller pieces would start a little sooner and make every post longer.
const MIN_PIECE: u64 = 512 * 1024;
const GRAIN: u64 = 64 * 1024;
/// Longer than any entry [`Pieces::entry`] writes.
pub const MAX_ENTRY: usize = 1800;

const NONCE: usize = 12;
const TAG: u64 = 16;

/// What a post says about a video's pieces.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pieces {
    pub video: String,
    pub poster: String,
    pub total: u64,
    pub piece: u64,
    hashes: Vec<[u8; HASH]>,
}

fn short_hash(bytes: &[u8]) -> [u8; HASH] {
    let full: [u8; 32] = Sha256::digest(bytes).into();
    let mut out = [0u8; HASH];
    out.copy_from_slice(&full[..HASH]);
    out
}

fn piece_size(total: u64) -> u64 {
    total.div_ceil(MAX_PIECES).max(MIN_PIECE).div_ceil(GRAIN) * GRAIN
}

impl Pieces {
    /// Read a finished video (`total` bytes) once and list its pieces. `None` if it is empty or not that long.
    pub fn of(video: &str, poster: &str, mut plain: impl Read, total: u64) -> Option<Self> {
        if total == 0 || !mediaref::is_safe(video) || !mediaref::is_safe(poster) {
            return None;
        }
        let piece = piece_size(total);
        let (mut hashes, mut left) = (Vec::new(), total);
        let mut buf = vec![0u8; piece as usize];
        while left > 0 {
            let n = left.min(piece) as usize;
            plain.read_exact(&mut buf[..n]).ok()?;
            hashes.push(short_hash(&buf[..n]));
            left -= n as u64;
        }
        Some(Self { video: video.into(), poster: poster.into(), total, piece, hashes })
    }

    pub fn entry(&self) -> String {
        format!("{SCHEME}{},{},{},{}:{}", self.video, self.total, self.piece, BASE64URL_NOPAD.encode(&self.hashes.concat()), self.poster)
    }

    /// `None` for anything that is not exactly what [`Self::entry`] writes, an ordinary poster marker included.
    pub fn parse(entry: &str) -> Option<Self> {
        if entry.len() > MAX_ENTRY {
            return None;
        }
        let (first, poster) = entry.strip_prefix(SCHEME)?.rsplit_once(':')?;
        let mut f = first.split(',');
        let (video, total, piece, list) = (f.next()?, f.next()?, f.next()?, f.next()?);
        if f.next().is_some() || !mediaref::is_safe(video) || !mediaref::is_safe(poster) {
            return None;
        }
        let (total, piece): (u64, u64) = (total.parse().ok()?, piece.parse().ok()?);
        if total == 0 || piece != piece_size(total) {
            return None;
        }
        let raw = BASE64URL_NOPAD.decode(list.as_bytes()).ok()?;
        if raw.len() as u64 != total.div_ceil(piece) * HASH as u64 {
            return None;
        }
        let hashes = raw.chunks_exact(HASH).map(|c| c.try_into().expect("16 bytes")).collect();
        let p = Self { video: video.into(), poster: poster.into(), total, piece, hashes };
        (p.entry() == entry).then_some(p)
    }

    pub fn count(&self) -> usize {
        self.hashes.len()
    }

    fn range(&self, i: usize) -> Option<Range<u64>> {
        let start = (i < self.count()).then_some(i as u64 * self.piece)?;
        Some(start..(start + self.piece).min(self.total))
    }
}

/// Where the encrypted video lies in a sealed blob, read from the blob's first bytes.
struct Layout {
    nonce: [u8; NONCE],
    /// Offset in the blob of the first encrypted byte of the video.
    start: u64,
    plain: u64,
}

/// Bytes of a sealed blob's beginning that [`MediaStream::open`] needs.
pub const HEAD_BYTES: usize = 128;

impl Layout {
    /// The envelope is `HVE1`, then in postcard: the sender's id (its length, 32 bytes), then the ciphertext
    /// (its length as a varint, then nonce, video, tag).
    fn read(head: &[u8]) -> Option<Self> {
        let rest = head.strip_prefix(crate::social::ENVELOPE_MAGIC)?;
        let (sender, rest) = postcard::take_from_bytes::<&[u8]>(rest).ok()?;
        if sender.len() != 32 {
            return None;
        }
        let (len, rest) = postcard::take_from_bytes::<u64>(rest).ok()?;
        let nonce = rest.get(..NONCE)?.try_into().ok()?;
        Some(Self {
            nonce,
            start: (head.len() - rest.len() + NONCE) as u64,
            plain: len.checked_sub(NONCE as u64 + TAG)?,
        })
    }
}

/// The keys a reader may hold for a blob whose last bytes it has.
pub struct StreamKeys<'a> {
    pub item_key: Option<[u8; 32]>,
    pub epoch_keys: &'a [[u8; 32]],
    pub me: &'a [Identity],
}

/// One video being read from the front. It gives out no byte that the signed post does not vouch for.
pub struct MediaStream {
    pieces: Pieces,
    layout: Layout,
    key: [u8; 32],
}

impl MediaStream {
    /// `head`: at least the first [`HEAD_BYTES`] of the sealed blob. `tail`: its last bytes, where the content
    /// key is wrapped for each reader. `None` when no key of ours is in `tail`, or this blob does not hold a
    /// video of the size the post names.
    pub fn open(pieces: Pieces, head: &[u8], tail: &[u8], keys: &StreamKeys) -> Option<Self> {
        let layout = Layout::read(head)?;
        if layout.plain != pieces.total {
            return None;
        }
        let key = keys
            .item_key
            .or_else(|| keys.epoch_keys.iter().find_map(|k| content_key_of_epoch_from_tail(k, tail)))
            .or_else(|| keys.me.iter().find_map(|me| content_key_from_tail(me, tail)))?;
        Some(Self { pieces, layout, key })
    }

    pub fn pieces(&self) -> &Pieces {
        &self.pieces
    }

    /// Which bytes of the sealed blob hold piece `i`.
    pub fn sealed_range(&self, i: usize) -> Option<Range<u64>> {
        let r = self.pieces.range(i)?;
        Some(self.layout.start + r.start..self.layout.start + r.end)
    }

    /// Piece `i`, from exactly the bytes [`Self::sealed_range`] names. `None` unless it is what the author signed.
    pub fn open_piece(&self, i: usize, mut sealed: Vec<u8>) -> Option<Vec<u8>> {
        let r = self.pieces.range(i)?;
        if sealed.len() as u64 != r.end - r.start {
            return None;
        }
        // GCM encrypts in counter mode: block 1 masks the tag, the message starts at block 2.
        let mut iv = [0u8; 16];
        iv[..NONCE].copy_from_slice(&self.layout.nonce);
        iv[15] = 1;
        let mut c = ctr::Ctr32BE::<aes::Aes256>::new(&self.key.into(), &iv.into());
        c.try_seek(16 + r.start).ok()?;
        c.try_apply_keystream(&mut sealed).ok()?;
        (short_hash(&sealed) == self.pieces.hashes[i]).then_some(sealed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::social::Group;
    use crate::social::{seal_bytes_with_epochs, sealed_blob_id};

    fn id(n: u8) -> Identity {
        Identity::from_seed(&[n; 32])
    }

    fn video(len: usize) -> Vec<u8> {
        (0..len).map(|i| (i as u32).wrapping_mul(2_654_435_761).to_be_bytes()[0]).collect()
    }

    fn vref(plain: &[u8]) -> String {
        mediaref::mint(mediaref::MediaKind::Video, plain)
    }

    const POSTER: &str = "img_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const EPOCH: [u8; 32] = [42; 32];
    const OTHER_EPOCH: [u8; 32] = [43; 32];

    fn sealed(plain: &[u8]) -> Vec<u8> {
        let members = (2..12).map(|n| id(n).public()).collect();
        seal_bytes_with_epochs(&id(1), &Group::new("g", members), &EPOCH, &[OTHER_EPOCH], plain).unwrap().to_bytes()
    }

    fn listed(plain: &[u8]) -> Pieces {
        Pieces::of(&vref(plain), POSTER, plain, plain.len() as u64).unwrap()
    }

    fn open(p: &Pieces, blob: &[u8], keys: StreamKeys) -> Option<MediaStream> {
        MediaStream::open(p.clone(), &blob[..HEAD_BYTES], &blob[blob.len().saturating_sub(64 * 1024)..], &keys)
    }

    fn by_epoch(k: &[[u8; 32]]) -> StreamKeys<'_> {
        StreamKeys { item_key: None, epoch_keys: k, me: &[] }
    }

    fn all(s: &MediaStream, blob: &[u8]) -> Option<Vec<u8>> {
        let mut out = Vec::new();
        for i in 0..s.pieces().count() {
            let r = s.sealed_range(i)?;
            out.extend(s.open_piece(i, blob[r.start as usize..r.end as usize].to_vec())?);
        }
        Some(out)
    }

    #[test]
    fn the_pieces_put_together_are_the_video_for_every_kind_of_reader() {
        // Around the piece and cipher block edges, and one long enough for larger pieces.
        for len in [1, 15, 16, 17, 512 * 1024 - 1, 512 * 1024, 512 * 1024 + 1, 3_000_001, 40_000_003] {
            let plain = video(len);
            let blob = sealed(&plain);
            let p = listed(&plain);
            assert!(p.count() <= 64 && p.entry().len() <= MAX_ENTRY);
            let whole = Some(plain.as_slice());
            for k in [EPOCH, OTHER_EPOCH] {
                let s = open(&p, &blob, by_epoch(&[[9; 32], k])).expect("a circle's key opens it");
                assert_eq!(all(&s, &blob).as_deref(), whole, "{len}");
            }
            let s = open(&p, &blob, StreamKeys { item_key: None, epoch_keys: &[], me: &[id(50), id(5)] }).expect("a member's own key opens it");
            assert_eq!(all(&s, &blob).as_deref(), whole);
            let ck = content_key_from_tail(&id(5), &blob).unwrap();
            let s = open(&p, &blob, StreamKeys { item_key: Some(ck), epoch_keys: &[], me: &[] }).unwrap();
            assert_eq!(all(&s, &blob).as_deref(), whole);
            assert!(open(&p, &blob, StreamKeys { item_key: None, epoch_keys: &[[9; 32]], me: &[id(50)] }).is_none(), "a stranger");
            assert!(sealed_blob_id(&blob).is_some());
        }
    }

    #[test]
    fn nothing_the_author_did_not_sign_comes_out() {
        let plain = video(3_000_001);
        let (mut blob, p) = (sealed(&plain), listed(&plain));
        let s = open(&p, &blob, by_epoch(&[EPOCH])).unwrap();
        let r = s.sealed_range(2).unwrap();
        let part = |b: &[u8], r: &Range<u64>| b[r.start as usize..r.end as usize].to_vec();
        // One changed bit, a piece in another's place, a piece cut short.
        blob[r.start as usize + 70] ^= 1;
        assert!(s.open_piece(2, part(&blob, &r)).is_none());
        assert!(s.open_piece(1, part(&blob, &s.sealed_range(1).unwrap())).is_some());
        assert!(s.open_piece(1, part(&blob, &s.sealed_range(0).unwrap())).is_none());
        assert!(s.open_piece(0, part(&blob, &s.sealed_range(0).unwrap())[1..].to_vec()).is_none());
        assert!(s.open_piece(p.count(), vec![]).is_none() && s.sealed_range(p.count()).is_none());
        // Another video of the same length under the same circle's key.
        let other = video(3_000_001).iter().map(|b| b ^ 1).collect::<Vec<_>>();
        let swapped = sealed(&other);
        let s = open(&p, &swapped, by_epoch(&[EPOCH])).unwrap();
        assert!((0..p.count()).all(|i| s.open_piece(i, part(&swapped, &s.sealed_range(i).unwrap())).is_none()));
        // Another length, and bytes that are no envelope.
        assert!(open(&listed(&plain[1..]), &blob, by_epoch(&[EPOCH])).is_none());
        assert!(MediaStream::open(p.clone(), &[7; HEAD_BYTES], &blob, &by_epoch(&[EPOCH])).is_none());
        assert!(MediaStream::open(p.clone(), &blob[..20], &blob, &by_epoch(&[EPOCH])).is_none());
    }

    #[test]
    fn the_entry_survives_the_trip_and_a_damaged_one_does_not() {
        let plain = video(3_000_001);
        let p = listed(&plain);
        let entry = p.entry();
        assert_eq!(Pieces::parse(&entry), Some(p.clone()));
        assert!(mediaref::is_acceptable_entry(&entry), "a post keeps it");
        assert!(mediaref::is_synthetic(&entry), "nobody tries to fetch it");
        let v = &p.video;
        for bad in [
            format!("poster:{v}:{POSTER}"),
            entry.replace("poster:", "pieces:"),
            entry.replace(",3000001,", ",+3000001,"),
            entry.replace(",3000001,", ",30000010,"),
            entry.replace(",524288,", ",1,"),
            entry.replace(",524288,", ",0,"),
            entry.replace("vid_", "vid_../"),
            entry.replace("img_", "../"),
            format!("{entry}0{}", "a".repeat(2000)),
            entry.replacen(':', ":,", 1),
        ] {
            assert_eq!(Pieces::parse(&bad), None, "{bad}");
        }
        assert!(Pieces::of(v, POSTER, &plain[..], plain.len() as u64 + 1).is_none(), "a file shorter than it says");
        assert!(Pieces::of(v, POSTER, &plain[..], 0).is_none());
    }

    #[test]
    fn a_long_video_still_has_few_pieces() {
        for total in [1u64, MIN_PIECE * 64, MIN_PIECE * 64 + 1, 500_000_000, 5_000_000_000] {
            let piece = piece_size(total);
            assert!(total.div_ceil(piece) <= MAX_PIECES && piece.is_multiple_of(GRAIN), "{total}");
        }
    }
}
