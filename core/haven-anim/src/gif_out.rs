//! Writing a GIF that is as small as it can be without looking worse: of every frame only what changed, and where two
//! colors look the same, the one that makes the longer repeat.

use crate::color::{apart, Match, Tally};
use crate::read::Plays;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Look {
    /// A pixel this close to what is shown already is left alone.
    pub still: i32,
    /// A color this close may stand in for another.
    pub near: i32,
}

pub struct GifOut {
    w: usize,
    h: usize,
    look: Look,
    global: Match,
    /// How far the shared colors are from the real ones on average.
    usual: f64,
    /// Something turns see-through again: every frame is drawn anew.
    anew: bool,
    shown: Vec<[u8; 4]>,
    lzw: Lzw,
    pub out: Vec<u8>,
}

impl GifOut {
    pub fn new(w: usize, h: usize, look: Look, colors: Vec<[u8; 3]>, exact: bool, usual: f64, anew: bool, plays: Plays) -> GifOut {
        let colors = if colors.is_empty() { vec![[0; 3]] } else { colors };
        let mut out = Vec::with_capacity(1 << 20);
        out.extend_from_slice(b"GIF89a");
        out.extend_from_slice(&(w as u16).to_le_bytes());
        out.extend_from_slice(&(h as u16).to_le_bytes());
        let bits = bits_for(colors.len() + 1);
        out.extend_from_slice(&[0x80 | 0x70 | (bits - 1), colors.len() as u8, 0]);
        table(&mut out, &colors, bits);
        let again = match plays { Plays::Forever => Some(0), Plays::Times(n) if n > 1 => Some((n - 1).min(65_535) as u16), _ => None };
        if let Some(n) = again {
            out.extend_from_slice(b"\x21\xFF\x0BNETSCAPE2.0\x03\x01");
            out.extend_from_slice(&n.to_le_bytes());
            out.push(0);
        }
        out.extend_from_slice(b"\x21\xFF\x0B");
        out.extend_from_slice(crate::clean::MARK);
        out.extend_from_slice(&[1, 1, 0]);
        GifOut { w, h, look, global: Match::new(colors, exact), usual, anew, shown: vec![[0; 4]; w * h], lzw: Lzw::new(), out }
    }

    pub fn frame(&mut self, px: &[u8], ticks: u16) {
        let (w, h) = (self.w, self.h);
        if self.anew { self.shown.fill([0; 4]); }
        // What has to be drawn.
        let keep = |p: &[u8], s: &[u8; 4], still: i32| p[3] < 128 || (s[3] != 0 && apart([p[0], p[1], p[2]], [s[0], s[1], s[2]]) <= still);
        let (mut x0, mut y0, mut x1, mut y1) = (w, h, 0, 0);
        let mut keeps = vec![true; w * h];
        for y in 0..h {
            for x in 0..w {
                let i = y * w + x;
                if !keep(&px[i * 4..i * 4 + 4], &self.shown[i], self.look.still) {
                    keeps[i] = false;
                    x0 = x0.min(x); x1 = x1.max(x + 1); y0 = y0.min(y); y1 = y1.max(y + 1);
                }
            }
        }
        if x1 == 0 { (x0, y0, x1, y1) = (0, 0, 1, 1); }          // nothing changed: the frame and its time stay
        let (bw, bh) = (x1 - x0, y1 - y0);
        let mut want = Vec::with_capacity(bw * bh);
        let mut kept = Vec::with_capacity(bw * bh);
        for y in y0..y1 {
            for i in y * w + x0..y * w + x1 {
                kept.push(keeps[i]);
                want.push([px[i * 4], px[i * 4 + 1], px[i * 4 + 2]]);
            }
        }
        let map = |m: &mut Match| {
            let (mut far, mut n) = (0f64, 0u32);
            let see = m.pal.len() as u8;
            let v: Vec<u8> = want.iter().zip(&kept).map(|(&c, &k)| {
                if k { return see; }
                let (i, d) = m.of(c);
                far += d as f64;
                n += 1;
                i
            }).collect();
            (v, if n > 0 { far / n as f64 } else { 0.0 })
        };
        let (mut index, far) = map(&mut self.global);
        // A scene the shared colors don't suit gets its own.
        let mut own = None;
        if far > 12.0 && far > self.usual * 1.6 {
            let mut t = Tally::default();
            for (&c, &k) in want.iter().zip(&kept) { if !k { t.add(c); } }
            let mut m = Match::new(t.palette(), false);
            let (i, d) = map(&mut m);
            if d < far * 0.75 { index = i; own = Some(m); }
        }
        let pal = &own.as_ref().unwrap_or(&self.global).pal;
        let (see, bits) = (pal.len() as u8, bits_for(pal.len() + 1));
        self.out.extend_from_slice(&[0x21, 0xF9, 4, (if self.anew { 2 } else { 1 }) << 2 | 1]);
        self.out.extend_from_slice(&ticks.to_le_bytes());
        self.out.extend_from_slice(&[see, 0, 0x2C]);
        for v in [x0, y0, bw, bh] { self.out.extend_from_slice(&(v as u16).to_le_bytes()); }
        if own.is_some() { self.out.push(0x80 | (bits - 1)); table(&mut self.out, pal, bits); } else { self.out.push(0); }
        // Where a frame is drawn anew, or lies on nothing, a kept pixel is see-through and must stay so.
        let shown = &mut self.shown;
        let solid: Vec<bool> = (y0..y1).flat_map(|y| (y * w + x0..y * w + x1).map(|i| px[i * 4 + 3] >= 128).collect::<Vec<_>>()).collect();
        let drawn = self.lzw.write(&mut self.out, bits.max(2), Pixels { index: &index, want: &want, kept: &kept, solid: &solid, pal, see, near: self.look.near });
        for (n, &c) in drawn.iter().enumerate() {
            if c == see { continue; }
            let p = pal[c as usize];
            shown[(y0 + n / bw) * w + x0 + n % bw] = [p[0], p[1], p[2], 255];
        }
    }

    pub fn finish(mut self) -> Vec<u8> { self.out.push(0x3B); self.out }
}

fn bits_for(n: usize) -> u8 { (1..=8).find(|b| n <= 1 << b).unwrap_or(8) }

fn table(out: &mut Vec<u8>, colors: &[[u8; 3]], bits: u8) {
    for i in 0..1usize << bits { out.extend_from_slice(colors.get(i).unwrap_or(&[0; 3])); }
}

struct Pixels<'a> { index: &'a [u8], want: &'a [[u8; 3]], kept: &'a [bool], solid: &'a [bool], pal: &'a [[u8; 3]], see: u8, near: i32 }

impl Pixels<'_> {
    /// What starts a new run here.
    #[inline]
    fn first(&self, at: usize) -> u8 { if self.kept[at] { self.see } else { self.index[at] } }
    #[inline]
    fn may(&self, at: usize, c: u8) -> bool {
        if c == self.see { return self.kept[at]; }
        self.solid[at] && (c == self.index[at] || (self.near > 0 && apart(self.pal[c as usize], self.want[at]) <= self.near))
    }
}

const NONE: u16 = u16::MAX;

/// Codes and the runs they stand for, as a tree.
struct Lzw { child: Vec<u16>, next: Vec<u16>, last: Vec<u8>, bits: u64, have: u32, block: Vec<u8> }

impl Lzw {
    fn new() -> Lzw { Lzw { child: vec![NONE; 4096], next: vec![NONE; 4096], last: vec![0; 4096], bits: 0, have: 0, block: vec![] } }

    fn put(&mut self, out: &mut Vec<u8>, code: u16, width: u32) {
        self.bits |= (code as u64) << self.have;
        self.have += width;
        while self.have >= 8 { self.byte(out, self.bits as u8); self.bits >>= 8; self.have -= 8; }
    }
    fn byte(&mut self, out: &mut Vec<u8>, b: u8) {
        self.block.push(b);
        if self.block.len() == 255 { out.push(255); out.append(&mut self.block); }
    }

    /// The longest run from `at` that is known already.
    fn longest(&self, p: &Pixels, at: usize) -> (u16, usize) {
        let end = p.index.len();
        let mut best = (p.first(at) as u16, at + 1);
        let mut open = [(0u16, 0usize); 24];
        let mut n = 0;
        let mut look = 160;          // how far to search: the first few find nearly all of it
        // Follows a run down; the other ways it could go wait in `open`.
        let mut here = Some(best);
        loop {
            let Some((node, pos)) = here.take().or_else(|| if n > 0 { n -= 1; Some(open[n]) } else { None }) else { break };
            if pos > best.1 { best = (node, pos); }
            if pos >= end || look == 0 { if pos >= end { break; } continue; }
            let mut c = self.child[node as usize];
            while c != NONE && look > 0 {
                look -= 1;
                if p.may(pos, self.last[c as usize]) {
                    if here.is_none() { here = Some((c, pos + 1)); } else if n < open.len() { open[n] = (c, pos + 1); n += 1; }
                }
                c = self.next[c as usize];
            }
        }
        best
    }

    /// Returns what was really drawn.
    fn write(&mut self, out: &mut Vec<u8>, min: u8, p: Pixels) -> Vec<u8> {
        let (clear, stop) = (1u16 << min, (1u16 << min) + 1);
        let mut drawn = Vec::with_capacity(p.index.len());
        let mut up = [NONE; 4096];
        out.push(min);
        for i in 0..4096 { self.child[i] = NONE; self.last[i] = i.min(255) as u8; }
        let (mut width, mut free) = (min as u32 + 1, stop + 1);
        self.put(out, clear, width);
        let mut at = 0;
        while at < p.index.len() {
            let (node, end) = self.longest(&p, at);
            self.put(out, node, width);
            let start = drawn.len();
            let mut n = node;
            while n != NONE { drawn.push(self.last[n as usize]); n = if n < clear { NONE } else { up[n as usize] }; }
            drawn[start..].reverse();
            at = end;
            if free < 4096 {
                let c = if at < p.index.len() { p.first(at) } else { 0 };
                self.last[free as usize] = c;
                up[free as usize] = node;
                self.child[free as usize] = NONE;
                self.next[free as usize] = self.child[node as usize];
                self.child[node as usize] = free;
                if free == 1 << width && width < 12 { width += 1; }
                free += 1;
            } else {
                self.put(out, clear, width);
                self.child[..clear as usize].fill(NONE);
                (width, free) = (min as u32 + 1, stop + 1);
            }
        }
        self.put(out, stop, width);
        if self.have > 0 { let b = self.bits as u8; self.byte(out, b); }
        (self.bits, self.have) = (0, 0);
        if !self.block.is_empty() { out.push(self.block.len() as u8); out.append(&mut self.block); }
        out.push(0);
        drawn
    }
}
