"""measure.py ffmpeg ref file... : one line per file, against the picture the encoder was given.
VMAF (mean and worst tenth) when this ffmpeg has it, and four numbers for the dark parts, where blocks show and VMAF looks away:
 block  extra steps on the 8-pixel grid (0 = none), after lifting the shadows the way a bright phone screen does
 colour mean colour error in the dark, 0-255 steps
 detail how much fine detail is left there (1 = all)
 psnr   of the lifted picture"""
import os, sys, subprocess, json, re, tempfile, numpy as np, cv2
from concurrent.futures import ThreadPoolExecutor
F, ref, files = sys.argv[1], sys.argv[2], [f for f in sys.argv[3:] if os.path.exists(f) and os.path.getsize(f) > 9999]
hasv = 'libvmaf' in subprocess.run([F, '-hide_banner', '-filters'], capture_output=True, text=True).stdout
def probe(f):
    e = subprocess.run([F, '-hide_banner', '-i', f], capture_output=True, text=True).stderr
    w, h = map(int, re.search(r'Video:.*? (\d{3,4})x(\d{3,4})', e).groups()); d = re.search(r'Duration: (\d+):(\d+):([\d.]+)', e).groups()
    return w, h, int(d[0]) * 3600 + int(d[1]) * 60 + float(d[2])
W, H, _ = probe(ref); STEP = 9
def frames(f):
    r = subprocess.run([F, '-hide_banner', '-loglevel', 'error', '-i', f, '-vf', f"select=not(mod(n\\,{STEP})),scale={W}:{H}:flags=bicubic,format=yuv444p", '-fps_mode', 'passthrough', '-f', 'rawvideo', '-'], capture_output=True).stdout
    return np.frombuffer(r, np.uint8).reshape(-1, 3, H, W).astype(np.float32)
R = frames(ref)
lift = lambda y: 255 * (np.clip(y - 16, 0, 219) / 219) ** .6
RL = [lift(r[0]) for r in R]
DARK = [cv2.blur(r[0], (33, 33)) < 80 for r in R]
def grid(d, m, axis):
    g = np.abs(np.diff(d, axis=axis)); mm = m[:, 1:] if axis == 1 else m[1:, :]
    n = g.shape[axis]; on = (np.arange(n) % 8) == 7
    a = g[:, on][mm[:, on]] if axis == 1 else g[on][mm[on]]; b = g[:, ~on][mm[:, ~on]] if axis == 1 else g[~on][mm[~on]]
    return a.mean() / max(b.mean(), .05) if a.size and b.size else 1.0
RB = [(grid(l, m, 0) + grid(l, m, 1)) / 2 if m.any() else 1 for l, m in zip(RL, DARK)]
hp = lambda y: y - cv2.GaussianBlur(y, (0, 0), 1.6)
def one(f):
    w, h, d = probe(f); D = frames(f); n = min(len(D), len(R)); b, c, e, p = [], [], [], []
    for i in range(n):
        m = DARK[i]
        if not m.any(): continue
        l = lift(D[i][0])
        b.append((grid(l, m, 0) + grid(l, m, 1)) / 2 - RB[i]); c.append(np.abs(D[i][1:] - R[i][1:])[:, m].mean())
        e.append(np.sqrt((hp(l)[m] ** 2).mean() / max((hp(RL[i])[m] ** 2).mean(), 1e-6))); p.append(10 * np.log10(65025 / max(((l - RL[i])[m] ** 2).mean(), 1e-3)))
    v = ''
    if hasv:
        with tempfile.NamedTemporaryFile(suffix='.json') as t:
            subprocess.run([F, '-hide_banner', '-loglevel', 'error', '-i', f, '-i', ref, '-lavfi', f"[0:v]scale={W}:{H}:flags=bicubic,format=yuv420p,setpts=N/30/TB[a];[1:v]format=yuv420p,setpts=N/30/TB[b];[a][b]libvmaf=log_fmt=json:log_path={t.name}:n_threads=1:n_subsample=3", '-f', 'null', '-'])
            x = sorted(q['metrics']['vmaf'] for q in json.load(open(t.name))['frames']); v = f"vmaf {np.mean(x):5.1f} low {np.mean(x[:max(1, len(x) // 10)]):5.1f}  "
    return f"M {os.path.basename(f):34s} {w}x{h} {os.path.getsize(f) * 8 / d / 1000:6.0f} kbps  {v}dark: block {np.mean(b):5.2f} worst {np.max(b):5.2f} colour {np.mean(c):4.2f} detail {np.mean(e):4.2f} psnr {np.mean(p):4.1f}"
with ThreadPoolExecutor(3) as ex:
    for l in ex.map(one, files): print(l, flush=True)
