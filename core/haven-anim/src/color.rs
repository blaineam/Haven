//! Choosing the few colors a GIF may have.

use std::collections::HashMap;

/// How different two colors look: the squared distance, with green counting most.
#[inline]
pub fn apart(a: [u8; 3], b: [u8; 3]) -> i32 {
    let d = |i: usize| a[i] as i32 - b[i] as i32;
    (d(0) * d(0) * 3 + d(1) * d(1) * 5 + d(2) * d(2) * 2) / 10
}

/// Counts colors, near ones together. As long as there are few it also knows them exactly.
#[derive(Default)]
pub struct Tally { bins: HashMap<u16, [u64; 4]>, exact: Vec<[u8; 3]>, met: Vec<u64>, many: bool, last: Option<[u8; 3]> }

impl Tally {
    pub fn add(&mut self, c: [u8; 3]) {
        let b = self.bins.entry((c[0] as u16 >> 3) << 11 | (c[1] as u16 >> 2) << 5 | c[2] as u16 >> 3).or_default();
        for i in 0..3 { b[i] += c[i] as u64; }
        b[3] += 1;
        
    }
    /// Only for `exactly`.
    #[inline]
    pub fn see(&mut self, c: [u8; 3]) {
        if self.many || self.last == Some(c) { return; }
        self.last = Some(c);
        if self.met.is_empty() { self.met = vec![0; 1 << 18]; }
        let k = u32::from_be_bytes([0, c[0], c[1], c[2]]) as usize;
        if self.met[k >> 6] & 1 << (k & 63) != 0 { return; }
        self.met[k >> 6] |= 1 << (k & 63);
        self.exact.push(c);
        if self.exact.len() > 255 { self.many = true; self.exact = vec![]; self.met = vec![]; }
    }
    pub fn counts(&self) -> bool { !self.many }
    pub fn exactly(&self) -> Option<Vec<[u8; 3]>> {
        if self.many { return None; }
        let mut v: Vec<_> = self.exact.clone();
        v.sort_unstable();
        Some(v)
    }

    /// How far these are from the real colors on average.
    pub fn far_from(&self, pal: &[[u8; 3]]) -> f64 {
        let (mut far, mut n) = (0f64, 0u64);
        let planes = Planes::of(pal);
        for b in self.bins.values() {
            far += planes.nearest([0, 1, 2].map(|i| (b[i] / b[3]) as u8)).1 as f64 * b[3] as f64;
            n += b[3];
        }
        if n == 0 { 0.0 } else { far / n as f64 }
    }

    /// Up to 255 colors: split where it helps most, then settle on the averages.
    pub fn palette(&self) -> Vec<[u8; 3]> {
        if self.bins.is_empty() { return vec![]; }
        let mut all: Vec<([f32; 3], f32)> = {
            let mut k: Vec<_> = self.bins.iter().collect();
            k.sort_unstable_by_key(|b| b.0);
            k.into_iter().map(|(_, b)| ([0, 1, 2].map(|i| b[i] as f32 / b[3] as f32), b[3] as f32)).collect()
        };
        struct Part { a: usize, b: usize, cost: f32, axis: usize }
        fn part(all: &[([f32; 3], f32)], a: usize, b: usize) -> Part {
            let (mut n, mut m, mut q) = (0f64, [0f64; 3], [0f64; 3]);
            for (c, w) in &all[a..b] {
                n += *w as f64;
                for i in 0..3 { m[i] += (c[i] * w) as f64; q[i] += (c[i] * c[i] * w) as f64; }
            }
            let v = [0, 1, 2].map(|i| (q[i] - m[i] * m[i] / n) * [3.0, 5.0, 2.0][i]);
            let axis = if v[1] >= v[0] && v[1] >= v[2] { 1 } else if v[0] >= v[2] { 0 } else { 2 };
            Part { a, b, cost: if b - a < 2 { 0.0 } else { v[axis].max(0.0) as f32 }, axis }
        }
        let mut parts = vec![part(&all, 0, all.len())];
        while parts.len() < 255 {
            let (i, p) = parts.iter().enumerate().max_by(|x, y| x.1.cost.total_cmp(&y.1.cost)).unwrap();
            if p.cost <= 0.0 { break; }
            let (a, b, axis) = (p.a, p.b, p.axis);
            all[a..b].sort_unstable_by(|x, y| x.0[axis].total_cmp(&y.0[axis]));
            let (n, sum) = all[a..b].iter().fold((0f64, 0f64), |s, (c, w)| (s.0 + *w as f64, s.1 + (c[axis] * w) as f64));
            let mean = (sum / n) as f32;
            let cut = (a + all[a..b].partition_point(|(c, _)| c[axis] <= mean)).clamp(a + 1, b - 1);
            parts[i] = part(&all, a, cut);
            parts.push(part(&all, cut, b));
        }
        let mean = |it: &mut dyn Iterator<Item = &([f32; 3], f32)>| {
            let (mut n, mut m) = (0f64, [0f64; 3]);
            for (c, w) in it { n += *w as f64; for i in 0..3 { m[i] += (c[i] * w) as f64; } }
            (n > 0.0).then(|| m.map(|x| (x / n + 0.5) as u8))
        };
        let mut pal: Vec<[u8; 3]> = parts.iter().filter_map(|p| mean(&mut all[p.a..p.b].iter())).collect();
        for _ in 0..2 {
            let mut sums = vec![([0f64; 3], 0f64); pal.len()];
            let planes = Planes::of(&pal);
            for (c, w) in &all {
                let at = planes.nearest(c.map(|x| x as u8)).0 as usize;
                for i in 0..3 { sums[at].0[i] += (c[i] * w) as f64; }
                sums[at].1 += *w as f64;
            }
            for (p, (m, n)) in pal.iter_mut().zip(&sums) { if *n > 0.0 { *p = m.map(|x| (x / n + 0.5) as u8); } }
        }
        pal.sort_unstable();
        pal.dedup();
        pal
    }
}

/// The colors side by side, the way a processor compares many at once.
struct Planes { r: Vec<i32>, g: Vec<i32>, b: Vec<i32> }

impl Planes {
    fn of(pal: &[[u8; 3]]) -> Planes {
        let p = |i: usize| pal.iter().map(|c| c[i] as i32).collect();
        Planes { r: p(0), g: p(1), b: p(2) }
    }
    fn nearest(&self, c: [u8; 3]) -> (u8, i32) {
        let c = c.map(i32::from);
        let mut far = [i32::MAX; 256];
        for (((f, r), g), b) in far.iter_mut().zip(&self.r).zip(&self.g).zip(&self.b) {
            let (r, g, b) = (r - c[0], g - c[1], b - c[2]);
            *f = r * r * 3 + g * g * 5 + b * b * 2;
        }
        let least = far.iter().copied().fold(i32::MAX, i32::min);
        (far.iter().position(|&f| f == least).unwrap_or(0) as u8, least / 10)
    }
}

/// `nearest`, remembering what was asked before. `exact`: these are all the colors there are; else ones that nobody can
/// tell apart are looked up together.
pub struct Match { pub pal: Vec<[u8; 3]>, planes: Planes, mask: u32, seen: Vec<(u32, u8, i32)> }

impl Match {
    pub fn new(pal: Vec<[u8; 3]>, exact: bool) -> Match {
        Match { planes: Planes::of(&pal), pal, mask: if exact { 0xFF_FFFF } else { 0xFE_FEFC }, seen: vec![(u32::MAX, 0, 0); 1 << 16] }
    }
    #[inline]
    pub fn of(&mut self, c: [u8; 3]) -> (u8, i32) {
        let k = u32::from_be_bytes([0, c[0], c[1], c[2]]) & self.mask;
        let slot = (k.wrapping_mul(0x9E37_79B1) >> 16) as usize;
        let s = self.seen[slot];
        if s.0 == k { return (s.1, s.2); }
        let (i, d) = self.planes.nearest(c);
        self.seen[slot] = (k, i, d);
        (i, d)
    }
}
