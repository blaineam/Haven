//! One frame after another, drawn as a viewer would show it: a full RGBA canvas and how long it stays.

use std::io::Cursor;
use std::sync::Arc;

pub type Bytes = Cursor<Arc<[u8]>>;

/// How often the whole animation is shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Plays {
    Forever,
    Times(u32),
}

/// Larger than this is not worth the memory: 64 MB for one canvas.
pub const MAX_PIXELS: u64 = 16_000_000;

pub struct Reader {
    pub w: usize,
    pub h: usize,
    pub plays: Plays,
    /// What is on screen now, not premultiplied.
    pub canvas: Vec<u8>,
    kind: Kind,
}

enum Kind {
    Gif { d: gif::Decoder<Bytes>, last: Option<Placed>, saved: Vec<u8> },
    Webp { d: Box<image_webp::WebPDecoder<Bytes>>, left: u32, buf: Vec<u8> },
    Png { d: Box<png::Reader<Bytes>>, left: u32, last: Option<Placed>, saved: Vec<u8>, buf: Vec<u8> },
}

#[derive(Clone, Copy, PartialEq)]
enum After { Stay, Clear, Restore }

#[derive(Clone, Copy)]
struct Placed { x: usize, y: usize, w: usize, h: usize, after: After }

pub enum Next {
    /// The canvas shows the next frame, for this many microseconds.
    Frame(u64),
    End,
}

fn fits(w: u64, h: u64) -> Option<(usize, usize)> {
    (w > 0 && h > 0 && w <= 65_535 && h <= 65_535 && w * h <= MAX_PIXELS).then_some((w as usize, h as usize))
}

impl Reader {
    /// `None`: not an animation this reads, or too large.
    pub fn open(bytes: &Arc<[u8]>) -> Option<Reader> {
        let at = || Cursor::new(bytes.clone());
        if bytes.starts_with(b"GIF8") {
            let mut o = gif::DecodeOptions::new();
            o.set_color_output(gif::ColorOutput::Indexed);
            o.set_memory_limit(gif::MemoryLimit::Bytes(std::num::NonZeroU64::new(MAX_PIXELS * 4)?));
            let d = o.read_info(at()).ok()?;
            let (w, h) = fits(d.width() as u64, d.height() as u64)?;
            return Some(Reader { w, h, plays: plays_of_gif(bytes), canvas: vec![0; w * h * 4], kind: Kind::Gif { d, last: None, saved: vec![] } });
        }
        if bytes.starts_with(b"RIFF") {
            let mut d = image_webp::WebPDecoder::new(at()).ok()?;
            d.set_memory_limit(MAX_PIXELS as usize * 8);
            if !d.is_animated() { return None; }
            let (w, h) = d.dimensions();
            let (w, h) = fits(w as u64, h as u64)?;
            let plays = match d.loop_count() {
                image_webp::LoopCount::Forever => Plays::Forever,
                image_webp::LoopCount::Times(n) => Plays::Times(n.get() as u32),
            };
            let left = d.num_frames();
            let buf = vec![0; d.output_buffer_size()?];
            return Some(Reader { w, h, plays, canvas: vec![0; w * h * 4], kind: Kind::Webp { d: Box::new(d), left, buf } });
        }
        if bytes.starts_with(b"\x89PNG") {
            let mut d = png::Decoder::new_with_limits(at(), png::Limits { bytes: MAX_PIXELS as usize * 8 });
            d.set_transformations(png::Transformations::normalize_to_color8() | png::Transformations::ALPHA);
            let d = d.read_info().ok()?;
            let a = *d.info().animation_control()?;
            let (w, h) = fits(d.info().width as u64, d.info().height as u64)?;
            let plays = if a.num_plays == 0 { Plays::Forever } else { Plays::Times(a.num_plays) };
            let buf = vec![0; d.output_buffer_size()?];
            return Some(Reader { w, h, plays, canvas: vec![0; w * h * 4],
                                 kind: Kind::Png { d: Box::new(d), left: a.num_frames, last: None, saved: vec![], buf } });
        }
        None
    }

    /// `Err`: the file breaks off or is damaged here.
    pub fn next(&mut self) -> Result<Next, ()> {
        let (cw, ch, canvas) = (self.w, self.h, &mut self.canvas);
        match &mut self.kind {
            Kind::Gif { d, last, saved } => {
                let global = d.global_palette().map(<[u8]>::to_vec);
                let Some(f) = d.read_next_frame().map_err(drop)? else { return Ok(Next::End) };
                settle(canvas, cw, ch, last.take(), saved);
                let p = Placed { x: f.left as usize, y: f.top as usize, w: f.width as usize, h: f.height as usize, after: match f.dispose {
                    gif::DisposalMethod::Background => After::Clear,
                    gif::DisposalMethod::Previous => After::Restore,
                    _ => After::Stay,
                } };
                if p.after == After::Restore { saved.clone_from(canvas); }
                let colors: &[u8] = f.palette.as_deref().or(global.as_deref()).ok_or(())?;
                let see = f.transparent;
                for y in 0..p.h.min(ch.saturating_sub(p.y)) {
                    let row = f.buffer.get(y * p.w..(y + 1) * p.w).ok_or(())?;
                    for (x, &i) in row.iter().enumerate().take(cw.saturating_sub(p.x)) {
                        if Some(i) == see { continue; }
                        let Some(c) = colors.get(i as usize * 3..i as usize * 3 + 3) else { continue };
                        let o = ((p.y + y) * cw + p.x + x) * 4;
                        canvas[o..o + 4].copy_from_slice(&[c[0], c[1], c[2], 255]);
                    }
                }
                let us = f.delay as u64 * 10_000;
                *last = Some(p);
                Ok(Next::Frame(us))
            }
            Kind::Webp { d, left, buf } => {
                if *left == 0 { return Ok(Next::End); }
                *left -= 1;
                let ms = d.read_frame(buf).map_err(drop)?;
                if d.has_alpha() {
                    canvas.copy_from_slice(buf);
                } else {
                    for (o, i) in canvas.chunks_exact_mut(4).zip(buf.chunks_exact(3)) { o.copy_from_slice(&[i[0], i[1], i[2], 255]); }
                }
                Ok(Next::Frame(slow(ms as u64 * 1000)))
            }
            Kind::Png { d, left, last, saved, buf } => loop {
                if *left == 0 { return Ok(Next::End); }
                let info = d.next_frame(buf).map_err(drop)?;
                // The picture for viewers that can't animate is not a frame.
                let Some(f) = d.info().frame_control().copied() else { continue };
                *left -= 1;
                settle(canvas, cw, ch, last.take(), saved);
                let p = Placed { x: f.x_offset as usize, y: f.y_offset as usize, w: f.width as usize, h: f.height as usize, after: match f.dispose_op {
                    png::DisposeOp::None => After::Stay,
                    png::DisposeOp::Background => After::Clear,
                    png::DisposeOp::Previous => After::Restore,
                } };
                if p.x + p.w > cw || p.y + p.h > ch { return Err(()); }
                if p.after == After::Restore { saved.clone_from(canvas); }
                let n = info.color_type.samples();
                for y in 0..p.h {
                    let row = &buf[y * info.line_size..];
                    for x in 0..p.w {
                        let c = &row[x * n..x * n + n];
                        let px = match n { 4 => [c[0], c[1], c[2], c[3]], 2 => [c[0], c[0], c[0], c[1]], 3 => [c[0], c[1], c[2], 255], _ => [c[0], c[0], c[0], 255] };
                        let o = ((p.y + y) * cw + p.x + x) * 4;
                        let out = &mut canvas[o..o + 4];
                        if f.blend_op == png::BlendOp::Source || px[3] == 255 || out[3] == 0 { out.copy_from_slice(&px) } else { over(out, px) }
                    }
                }
                let den = if f.delay_den == 0 { 100 } else { f.delay_den as u64 };
                *last = Some(p);
                return Ok(Next::Frame(slow(f.delay_num as u64 * 1_000_000 / den)));
            },
        }
    }
}

/// Browsers show a frame of 10 ms or less for 100 ms. (In a GIF the number is kept as it is, so that they still do.)
fn slow(us: u64) -> u64 { if us <= 10_000 { 100_000 } else { us } }

fn over(out: &mut [u8], px: [u8; 4]) {
    let (sa, da) = (px[3] as u32, out[3] as u32);
    if sa == 0 { return; }
    let a = sa * 255 + da * (255 - sa);
    for i in 0..3 { out[i] = ((px[i] as u32 * sa * 255 + out[i] as u32 * da * (255 - sa) + a / 2) / a) as u8; }
    out[3] = ((a + 127) / 255) as u8;
}

/// What the last frame leaves behind.
fn settle(canvas: &mut [u8], cw: usize, ch: usize, last: Option<Placed>, saved: &[u8]) {
    let Some(p) = last else { return };
    match p.after {
        After::Stay => {}
        After::Restore => canvas.copy_from_slice(saved),
        After::Clear => for y in p.y.min(ch)..(p.y + p.h).min(ch) {
            canvas[(y * cw + p.x.min(cw)) * 4..(y * cw + (p.x + p.w).min(cw)) * 4].fill(0);
        },
    }
}

/// The looping block may stand anywhere before the first picture. Without one a GIF is shown once; its number counts
/// the repeats after the first time.
fn plays_of_gif(b: &[u8]) -> Plays {
    let mut plays = Plays::Times(1);
    crate::clean::walk_gif(b, |block, bytes| {
        if block == crate::clean::Block::App(*b"NETSCAPE2.0") || block == crate::clean::Block::App(*b"ANIMEXTS1.0") {
            if let Some(&[3, 1, lo, hi]) = bytes.get(14..18) {
                let n = u16::from_le_bytes([lo, hi]) as u32;
                plays = if n == 0 { Plays::Forever } else { Plays::Times(n + 1) };
            }
        }
    });
    plays
}
