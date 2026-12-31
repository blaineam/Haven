//! Making a picture smaller: every new pixel is the average of what it covers, weighted by how solid that is.

pub struct Scaler { from: (usize, usize), to: (usize, usize), xs: Vec<Vec<(usize, f32)>>, ys: Vec<Vec<(usize, f32)>>, rows: Vec<f32> }

fn weights(from: usize, to: usize) -> Vec<Vec<(usize, f32)>> {
    let r = from as f64 / to as f64;
    (0..to).map(|i| {
        let (a, b) = (i as f64 * r, ((i + 1) as f64 * r).min(from as f64));
        (a as usize..(b.ceil() as usize).min(from)).filter_map(|s| {
            let w = (b.min((s + 1) as f64) - a.max(s as f64)) / r;
            (w > 1e-6).then_some((s, w as f32))
        }).collect()
    }).collect()
}

impl Scaler {
    pub fn new(from: (usize, usize), to: (usize, usize)) -> Scaler {
        Scaler { from, to, xs: weights(from.0, to.0), ys: weights(from.1, to.1), rows: vec![] }
    }
    pub fn run(&mut self, src: &[u8], out: &mut Vec<u8>) {
        if self.from == self.to { out.clear(); out.extend_from_slice(src); return; }
        let ((sw, sh), (w, h)) = (self.from, self.to);
        self.rows.clear();
        self.rows.resize(w * sh * 4, 0.0);
        for y in 0..sh {
            let row = &src[y * sw * 4..(y + 1) * sw * 4];
            for (o, ws) in self.rows[y * w * 4..(y + 1) * w * 4].chunks_exact_mut(4).zip(&self.xs) {
                let mut s = [0f32; 4];
                for &(x, k) in ws {
                    let p = &row[x * 4..x * 4 + 4];
                    let a = k * p[3] as f32;
                    s[0] += a * p[0] as f32; s[1] += a * p[1] as f32; s[2] += a * p[2] as f32; s[3] += a;
                }
                o.copy_from_slice(&s);
            }
        }
        out.clear();
        out.resize(w * h * 4, 0);
        let mut line = vec![0f32; w * 4];
        for y in 0..h {
            line.fill(0.0);
            for &(sy, k) in &self.ys[y] {
                for (l, r) in line.iter_mut().zip(&self.rows[sy * w * 4..(sy + 1) * w * 4]) { *l += k * r; }
            }
            for (o, s) in out[y * w * 4..(y + 1) * w * 4].chunks_exact_mut(4).zip(line.chunks_exact(4)) {
                if s[3] < 0.5 { continue; }
                for i in 0..3 { o[i] = (s[i] / s[3] + 0.5).min(255.0) as u8; }
                o[3] = (s[3] + 0.5).min(255.0) as u8;
            }
        }
    }
}
