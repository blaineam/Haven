//! An animated WebP without loss, for what a GIF can't show: soft, half see-through edges.

use crate::read::Plays;

pub struct WebpOut { w: usize, h: usize, shown: Vec<u8>, first: bool, out: Vec<u8> }

fn chunk(out: &mut Vec<u8>, name: &[u8; 4], body: &[u8]) {
    out.extend_from_slice(name);
    out.extend_from_slice(&(body.len() as u32).to_le_bytes());
    out.extend_from_slice(body);
    if body.len() & 1 == 1 { out.push(0); }
}
fn u24(out: &mut Vec<u8>, v: usize) { out.extend_from_slice(&(v as u32).to_le_bytes()[..3]); }

impl WebpOut {
    pub fn new(w: usize, h: usize, plays: Plays) -> WebpOut {
        let mut out = b"RIFF\0\0\0\0WEBP".to_vec();
        let mut x = vec![0x12, 0, 0, 0];              // moves, and has see-through parts
        u24(&mut x, w - 1);
        u24(&mut x, h - 1);
        chunk(&mut out, b"VP8X", &x);
        let n = match plays { Plays::Forever => 0, Plays::Times(n) => n.clamp(1, 65_535) as u16 };
        let mut a = vec![0; 4];
        a.extend_from_slice(&n.to_le_bytes());
        chunk(&mut out, b"ANIM", &a);
        WebpOut { w, h, shown: vec![0; w * h * 4], first: true, out }
    }

    pub fn frame(&mut self, px: &[u8], ms: u32) -> Option<()> {
        let (w, h) = (self.w, self.h);
        let (mut x0, mut y0, mut x1, mut y1) = (w, h, 0, 0);
        for y in 0..h {
            for x in 0..w {
                let o = (y * w + x) * 4;
                if px[o..o + 4] != self.shown[o..o + 4] && (px[o + 3] != 0 || self.shown[o + 3] != 0) {
                    x0 = x0.min(x); x1 = x1.max(x + 1); y0 = y0.min(y); y1 = y1.max(y + 1);
                }
            }
        }
        if self.first { (x0, y0, x1, y1) = (0, 0, w, h); } else if x1 == 0 { (x0, y0, x1, y1) = (0, 0, 1, 1); }
        self.first = false;
        (x0, y0) = (x0 & !1, y0 & !1);                  // only even places can be written
        let mut part = Vec::with_capacity((x1 - x0) * (y1 - y0) * 4);
        for y in y0..y1 {
            for p in px[(y * w + x0) * 4..(y * w + x1) * 4].chunks_exact(4) { part.extend_from_slice(if p[3] == 0 { &[0; 4] } else { p }); }
        }
        let mut file = vec![];
        image_webp::WebPEncoder::new(&mut file).encode(&part, (x1 - x0) as u32, (y1 - y0) as u32, image_webp::ColorType::Rgba8).ok()?;
        let mut body = vec![];
        for v in [x0 / 2, y0 / 2, x1 - x0 - 1, y1 - y0 - 1, ms as usize] { u24(&mut body, v); }
        body.push(2);                                   // takes the place of what was there
        body.extend_from_slice(file.get(12..)?);
        chunk(&mut self.out, b"ANMF", &body);
        self.shown.copy_from_slice(px);
        Some(())
    }
    pub fn len(&self) -> usize { self.out.len() }

    pub fn finish(mut self) -> Vec<u8> {
        let n = (self.out.len() - 8) as u32;
        self.out[4..8].copy_from_slice(&n.to_le_bytes());
        self.out
    }
}
