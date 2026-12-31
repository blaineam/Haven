"""The app's own measure of kept detail (RecoverMatch.detail), at 960 pixels, on every tenth picture: mean and the worst third."""
import os, re, subprocess, sys, numpy as np
F, ref, files = sys.argv[1], sys.argv[2], [f for f in sys.argv[3:] if os.path.exists(f)]
e = subprocess.run([F, '-hide_banner', '-i', ref], capture_output=True, text=True).stderr
w, h = map(int, re.search(r'Video:.*? (\d{3,4})x(\d{3,4})', e).groups()); k = 960 / max(w, h); w, h = int(w * k) // 8 * 8, int(h * k) // 8 * 8
def pics(f):
    r = subprocess.run([F, '-hide_banner', '-loglevel', 'error', '-i', f, '-vf', f"select=not(mod(n\\,10)),scale={w}:{h}:flags=area,format=gray", '-fps_mode', 'passthrough', '-f', 'rawvideo', '-'], capture_output=True).stdout
    return np.frombuffer(r, np.uint8).reshape(-1, h, w).astype(np.float64)
def sq(a): return a.reshape(h // 8, 8, w // 8, 8).mean((1, 3))
R = pics(ref)
for f in files:
    P = pics(f); v = []
    for a, b in zip(R, P):
        ma, mb = sq(a), sq(b); va, vb, c = sq(a * a) - ma ** 2, sq(b * b) - mb ** 2, sq(a * b) - ma * mb; v.append(((2 * c + 58.5) / (va + vb + 58.5)).mean())
    v = sorted(v); print(f"K {f:30s} kept {np.mean(v):.4f} worst third {np.mean(v[:max(1, len(v) // 3)]):.4f}")
