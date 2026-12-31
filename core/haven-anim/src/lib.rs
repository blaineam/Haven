//! Makes animated pictures (GIF, animated WebP, APNG) smaller while they go on moving: all their frames, how long each
//! stays, how often they repeat and what is see-through in them survive.
//!
//! The result is a GIF, because every version of Haven on every platform plays one; only a picture with soft, half
//! see-through edges becomes a WebP. What can't be made smaller stays as it is, without its comments and camera data.
//! It never answers with a still picture.

mod clean;
mod color;
mod gif_out;
mod read;
mod scale;
mod webp_out;
#[cfg(test)]
mod tests;

pub use clean::is_marked;
use gif_out::{GifOut, Look};
use read::{Next, Reader};
use std::sync::Arc;

#[derive(Clone, Copy, Debug)]
pub struct Options {
    /// Make it smaller. Off: only take out what isn't picture, unless it is over `most`.
    pub smaller: bool,
    /// Longest side.
    pub edge: usize,
    /// Bytes to aim for: so many for each second, within these limits.
    pub per_second: usize,
    pub least: usize,
    pub goal: usize,
    /// Never more than this.
    pub most: usize,
}

impl Options {
    pub fn usual(most: usize) -> Options { Options { smaller: true, edge: 720, per_second: 1_200_000, least: 2_000_000, goal: 6_000_000, most } }
    /// Haven Plus, "Higher quality photos and videos".
    pub fn fine(most: usize) -> Options { Options { smaller: true, edge: 1080, per_second: 2_500_000, least: 4_000_000, goal: 12_000_000, most } }
    pub fn as_it_is(most: usize) -> Options { Options { smaller: false, ..Options::usual(most) } }
}

#[derive(Debug, PartialEq)]
pub enum Done {
    /// Not an animation (or none that can be read).
    Still,
    /// It stays as it is, less what isn't picture.
    Kept(Vec<u8>),
    Smaller(Vec<u8>),
    /// Over the limit whatever is done.
    TooLarge,
}

/// Below this there is nothing worth winning.
const SMALL: usize = 200_000;
/// Every friend loads the new one, so it has to be clearly smaller.
const WORTH: f64 = 0.9;
/// Not smaller than this, or it can't be made out any more.
const LEAST_EDGE: usize = 200;

/// All of it at once.
pub fn prepare(bytes: Vec<u8>, options: Options) -> Done {
    let bytes: Arc<[u8]> = bytes.into();
    let run = std::panic::AssertUnwindSafe(|| {
        let mut job = Job::new(bytes.clone(), options);
        loop { if let Some(d) = job.step() { return d; } }
    });
    // Whatever goes wrong with a file from outside, the app goes on and the picture stays as it was.
    std::panic::catch_unwind(run).unwrap_or_else(|_| if bytes.len() <= options.most { Done::Kept(bytes.to_vec()) } else { Done::TooLarge })
}

/// The same frame by frame, for a browser tab that has only one thread and must not stand still.
pub struct Job { bytes: Arc<[u8]>, options: Options, kind: Kind, frames: usize, study: Study, stage: Stage, tries: usize, best: Option<Vec<u8>> }

#[derive(Clone, Copy, PartialEq)]
enum Kind { Gif, Webp, Png }

struct Study { us: u64, tally: color::Tally, soft: u64, solid: u64, anew: bool, full: bool, before: Vec<u8> }

enum Stage { Study(Box<Reader>), Write(Box<Pass>), Over }

struct Pass { reader: Reader, scaler: scale::Scaler, small: Vec<u8>, out: Out, at: Setting, seen: usize, first: usize, clock: u64, told: u64 }

enum Out { Gif(Box<GifOut>), Webp(webp_out::WebpOut) }

#[derive(Clone, Copy, Debug)]
struct Setting { edge: usize, look: Look }

fn looks(level: usize) -> Look { [Look { still: 6, near: 20 }, Look { still: 24, near: 70 }, Look { still: 45, near: 140 }][level.min(2)] }

impl Job {
    pub fn new(bytes: impl Into<Arc<[u8]>>, options: Options) -> Job {
        let bytes: Arc<[u8]> = bytes.into();
        let kind = if bytes.starts_with(b"GIF") { Kind::Gif } else if bytes.starts_with(b"RIFF") { Kind::Webp } else { Kind::Png };
        let stage = match Reader::open(&bytes) { Some(r) => Stage::Study(Box::new(r)), None => Stage::Over };
        let study = Study { us: 0, tally: Default::default(), soft: 0, solid: 0, anew: false, full: false, before: vec![] };
        Job { bytes, options, kind, frames: 0, study, stage, tries: 0, best: None }
    }

    /// Goes on by one frame. `Some`: this is the result.
    pub fn step(&mut self) -> Option<Done> {
        match std::mem::replace(&mut self.stage, Stage::Over) {
            Stage::Over => Some(Done::Still),
            Stage::Study(mut r) => match r.next() {
                Ok(Next::Frame(us)) => {
                    self.frames += 1;
                    self.study.see(&r, us);
                    self.stage = Stage::Study(r);
                    None
                }
                end => self.decide(r.w, r.h, end.is_err()),
            },
            Stage::Write(mut p) => {
                let goes = matches!(p.reader.next(), Ok(Next::Frame(us)) if p.add(us, self.kind).is_some());
                p.seen += 1;
                if p.seen == 1 { p.first = p.out.len(); }
                let goal = self.goal();
                // The first frame is whole, of the others often only a part is drawn.
                let whole = p.first + (p.out.len() - p.first) / (p.seen - 1).max(1) * (self.frames - 1);
                // On its way to far too much: no need to see the end of it.
                let hopeless = goes && p.seen >= 3 && p.seen * 12 >= self.frames && self.may_go_on(p.at.edge) && whole > goal * 3 / 2;
                if goes && !hopeless { self.stage = Stage::Write(p); return None; }
                let (at, size) = (p.at, whole);
                if !hopeless {
                    let made = p.out.finish();
                    // Small enough, and enough smaller for all to load it again. If only that is missing: once more, with a
                    // stronger look and all its pixels.
                    let fits = made.len() <= goal;
                    let done = fits && (self.tries > 2 || made.len() as f64 <= self.bytes.len() as f64 * WORTH);
                    if self.best.as_ref().is_none_or(|b| made.len() < b.len()) { self.best = Some(made); }
                    if done || (!fits && !self.may_go_on(at.edge)) { return Some(self.choose()); }
                }
                // First a stronger look, which brings nearly half; what is still missing then comes off the sides.
                let gain = if self.tries < 3 { 1.5 } else { 0.9 };
                let f = (goal as f64 * gain / size as f64).sqrt().clamp(0.5, if self.tries < 3 { 1.0 } else { 0.92 });
                let edge = ((at.edge as f64 * f) as usize).max(if self.tries < 4 { LEAST_EDGE.min(at.edge) } else { 64 });
                self.begin(Setting { edge, look: looks(self.tries) })
            }
        }
    }

    fn may_go_on(&self, edge: usize) -> bool {
        // Over the limit any size is better than a picture that stands still.
        let over = self.best.as_ref().is_none_or(|b| b.len() > self.options.most);
        (self.tries < 4 && edge > LEAST_EDGE) || (self.tries < 12 && over && edge > 64)
    }
    fn goal(&self) -> usize {
        let o = self.options;
        ((self.study.us as f64 / 1e6 * o.per_second as f64) as usize).clamp(o.least, o.goal).min(o.most)
    }
    fn is_soft(&self) -> bool { self.study.soft * 200 > self.study.solid }

    fn decide(&mut self, w: usize, h: usize, broken: bool) -> Option<Done> {
        if self.frames < 2 { return Some(Done::Still); }
        let (size, o) = (self.bytes.len(), self.options);
        if size <= o.most {
            // A file that breaks off is played as far as it goes; it stays exactly as it is.
            if broken { return Some(Done::Kept(self.bytes.to_vec())); }
            let fine = match self.kind {
                Kind::Gif => size <= SMALL || is_marked(&self.bytes),
                Kind::Webp => size <= self.goal(),
                Kind::Png => false,                    // Android doesn't play these
            };
            if !o.smaller || fine { return Some(self.kept()); }
        }
        let longest = w.max(h);
        self.begin(Setting { edge: longest.min(o.edge), look: looks(0) })
    }

    fn begin(&mut self, at: Setting) -> Option<Done> {
        let Some(reader) = Reader::open(&self.bytes) else { return Some(self.choose()) };
        self.tries += 1;
        let (w, h) = (reader.w, reader.h);
        let k = (at.edge as f64 / w.max(h) as f64).min(1.0);
        let to = (((w as f64 * k).round() as usize).max(1), ((h as f64 * k).round() as usize).max(1));
        let out = if self.is_soft() {
            Out::Webp(webp_out::WebpOut::new(to.0, to.1, reader.plays))
        } else {
            let few = self.study.tally.exactly().filter(|_| to == (w, h));
            let exact = few.is_some();
            let colors = few.unwrap_or_else(|| self.study.tally.palette());
            let look = if exact && self.tries == 1 { Look { still: 0, near: 0 } } else { at.look };
            let usual = if exact { 0.0 } else { self.study.tally.far_from(&colors) };
            Out::Gif(Box::new(GifOut::new(to.0, to.1, look, colors, exact, usual, self.study.anew, reader.plays)))
        };
        self.stage = Stage::Write(Box::new(Pass { reader, scaler: scale::Scaler::new((w, h), to), small: vec![], out, at, seen: 0, first: 0, clock: 0, told: 0 }));
        None
    }

    fn kept(&self) -> Done { Done::Kept(clean::clean(&self.bytes).unwrap_or_else(|| self.bytes.to_vec())) }

    fn choose(&mut self) -> Done {
        let (size, o) = (self.bytes.len(), self.options);
        match self.best.take() {
            Some(b) if b.len() <= o.most && (size > o.most || b.len() as f64 <= size as f64 * WORTH || (self.kind == Kind::Png && b.len() <= self.goal().max(size))) => Done::Smaller(b),
            _ if size <= o.most => self.kept(),
            _ => Done::TooLarge,
        }
    }
}

impl Study {
    fn see(&mut self, r: &Reader, us: u64) {
        self.us += if us <= 10_000 { 100_000 } else { us };
        let px = r.w * r.h;
        // Enough of a large picture to know its colors.
        let every = (px / 60_000).max(1) | 1;
        if self.tally.counts() {
            for p in r.canvas.chunks_exact(4) { if p[3] >= 128 { self.tally.see([p[0], p[1], p[2]]); } }
        }
        for i in (0..px).step_by(every) {
            let p = &r.canvas[i * 4..i * 4 + 4];
            if p[3] >= 128 {
                self.tally.add([p[0], p[1], p[2]]);
                // Made smaller, an edge gets colors that lie between.
                if let Some(q) = r.canvas.get(i * 4 + 4..i * 4 + 8).filter(|q| q[3] >= 128 && color::apart([p[0], p[1], p[2]], [q[0], q[1], q[2]]) > 200) {
                    for k in 1..4u16 { self.tally.add([0, 1, 2].map(|c| ((p[c] as u16 * k + q[c] as u16 * (4 - k)) / 4) as u8)); }
                }
            }
            if p[3] > 8 { self.solid += 1; if p[3] < 247 { self.soft += 1; } }
        }
        // Does anything turn see-through again?
        if self.anew || r.canvas.chunks_exact(4).all(|p| p[3] >= 128) { self.before.clear(); self.full = !self.anew; return; }
        if self.full {
            self.anew = true;
        } else if self.before.len() == r.canvas.len() {
            self.anew = r.canvas.chunks_exact(4).zip(self.before.chunks_exact(4)).any(|(a, b)| b[3] >= 128 && a[3] < 128);
        }
        self.before.clone_from(&r.canvas);
    }
}

impl Pass {
    fn add(&mut self, us: u64, kind: Kind) -> Option<()> {
        self.scaler.run(&self.reader.canvas, &mut self.small);
        match &mut self.out {
            Out::Gif(g) => {
                if kind == Kind::Gif { g.frame(&self.small, (us / 10_000).min(65_535) as u16); return Some(()); }
                // Hundredths of a second, with what rounding takes from one frame given to the next. A GIF can't show more
                // than 50 frames a second: of faster ones as many are left out as it takes to keep the pace.
                self.clock += us;
                let ticks = ((self.clock + 5_000) / 10_000).saturating_sub(self.told);
                if ticks < 2 && self.told > 0 { return Some(()); }
                let ticks = ticks.clamp(2, 65_535);
                self.told += ticks;
                g.frame(&self.small, ticks as u16);
                Some(())
            }
            Out::Webp(o) => {
                self.clock += us;
                let ms = ((self.clock + 500) / 1000).saturating_sub(self.told);
                self.told += ms;
                o.frame(&self.small, ms.min(0xFF_FFFF) as u32)
            }
        }
    }
}

impl Out {
    fn len(&self) -> usize { match self { Out::Gif(g) => g.out.len(), Out::Webp(w) => w.len() } }
    fn finish(self) -> Vec<u8> { match self { Out::Gif(g) => g.finish(), Out::Webp(w) => w.finish() } }
}
