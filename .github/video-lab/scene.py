"""A made-up night scene: a walk through a tunnel hung with thousands of tiny lights. Writes raw rgb48le, already HLG / BT.2020.
usage: scene.py seconds fps [start] | ffmpeg ...   (portrait 1080x1920)"""
import sys, numpy as np, cv2
secs, fps = float(sys.argv[1]), int(sys.argv[2]); t0 = float(sys.argv[3]) if len(sys.argv) > 3 else 0
W, H, F = 1080, 1920, 1150.0
rng = np.random.default_rng(7)
N = 7600
z = rng.uniform(0.6, 34, N); side = rng.choice([-1, 1], N); u = rng.uniform(0, 1, N) ** .8
# an A-frame roof: from the rail (x=2.1,y=-.2) up to the ridge (x=0,y=-4.2)
P = np.stack([side * (2.1 * (1 - u) + .02), -.2 - 4.0 * u, z], 1) + rng.normal(0, .035, (N, 3))
C = np.tile([.06, 1.0, .22], (N, 1)); far = z > 20
C[far & (rng.random(N) < .5)] = [1.0, .45, .05]; C[rng.random(N) < .05] = [.12, .08, 1.0]
L = rng.uniform(.5, 1.6, N)
R = 2600; rz = rng.uniform(.6, 26, R); rs = rng.choice([-1, 1], R)       # red lights under the rails
P2 = np.stack([rs * rng.uniform(1.5, 2.6, R), rng.uniform(.3, 1.5, R), rz], 1)
P = np.vstack([P, P2]); C = np.vstack([C, np.tile([1.0, .05, .04], (R, 1))]); L = np.concatenate([L, rng.uniform(.2, .9, R)])
wood = cv2.GaussianBlur(rng.normal(0, 1, (4096, 1024)).astype(np.float32), (0, 0), sigmaX=22, sigmaY=.8); wood = 1 + .5 * wood / wood.std()
wood[::64] *= .25; wood[1::64] *= .35
yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
kern = {}
for r in (0, 1, 2, 3, 5, 8):
    k = cv2.getGaussianKernel(2 * (r * 3 + 2) + 1, .62 + r * .75); kern[r] = (k @ k.T / (k.max() ** 2)).astype(np.float32)
keys = np.array(sorted(kern))
HLGa, HLGb, HLGc = .17883277, .28466892, .55991073
def hlg(e):
    e = np.clip(e, 0, 1); return np.where(e <= 1 / 12, np.sqrt(3 * e), HLGa * np.log(np.maximum(12 * e - HLGb, 1e-6)) + HLGc)
def person(img, cx, foot, h, ph):
    cx, foot = int(cx), int(foot)
    def seg(a, b, w): cv2.line(img, (int(cx + a[0] * h), int(foot + a[1] * h)), (int(cx + b[0] * h), int(foot + b[1] * h)), 1.0, max(1, int(w * h)), cv2.LINE_AA)
    s = .13 * np.sin(ph); seg((0, -.5), (s, 0), .1); seg((0, -.5), (-s, 0), .1); seg((0, -.8), (0, -.5), .24); seg((.12, -.8), (.16 - s, -.45), .06); seg((-.12, -.8), (-.16 + s, -.45), .06)
    cv2.circle(img, (cx, int(foot - .92 * h)), int(.075 * h), 1.0, -1, cv2.LINE_AA)
def frame(i):
    nr = np.random.default_rng(1000 + i); t = t0 + i / fps
    # hand-held walk: bob, sway, slow turn and small jitter
    cam = np.array([.10 * np.sin(5.6 * t), -.75 + .035 * np.sin(11.2 * t), .95 * t])
    yaw = .05 * np.sin(.9 * t) + .006 * np.sin(13 * t); pitch = -.02 + .03 * np.sin(.7 * t + 1) + .006 * np.sin(17 * t + 2); roll = .02 * np.sin(1.3 * t)
    q = P.copy(); q[:, 2] = (q[:, 2] - cam[2]) % 34 + .5; q[:, 0] -= cam[0]; q[:, 1] -= cam[1]
    X = q[:, 0] - yaw * q[:, 2]; Y = q[:, 1] - pitch * q[:, 2]; Z = q[:, 2]
    px, py = F * X / Z, F * Y / Z
    sx = W / 2 + px * np.cos(roll) - py * np.sin(roll); sy = H * .56 + px * np.sin(roll) + py * np.cos(roll)
    img = np.zeros((H, W, 3), np.float32)
    # wooden floor, lit green
    hz = H * .56 - pitch * F; d = np.maximum(yy - hz - roll * (xx - W / 2), 1); fz = F * (.75 + 1.0 + cam[1] * 0) / d
    fx = (xx - W / 2) * fz / F + cam[0] + yaw * fz; m = (yy > hz + 40) & (np.abs(fx) < 1.45)
    tex = cv2.remap(wood, ((fx + 2) * 256 % 1024).astype(np.float32), ((fz + cam[2]) * 420 % 4096).astype(np.float32), cv2.INTER_LINEAR, borderMode=cv2.BORDER_WRAP)
    tex = np.where(fz > 6, 1 + (tex - 1) * 6 / fz, tex)
    lit = np.where(m, .16 * tex / (1 + .05 * fz * fz), .0045)
    img += lit[..., None] * np.array([.10, 1.0, .16], np.float32)
    ok = np.where((sx > -40) & (sx < W + 40) & (sy > -40) & (sy < H + 40) & (Z > .5))[0]
    size = np.clip(F * .0042 / Z, 0, 8); amp = L * np.clip(4.5 / Z, .22, 1.0) * 1.5
    lay = np.zeros((H + 120, W + 120, 3), np.float32)
    for j in ok:
        r = keys[np.argmin(abs(keys - size[j]))]; k = kern[r]; n = k.shape[0] // 2; x, y = int(sx[j]) + 60, int(sy[j]) + 60
        lay[y - n:y + n + 1, x - n:x + n + 1] += k[..., None] * (C[j] * amp[j]).astype(np.float32)
    lay = lay[60:-60, 60:-60]
    small = cv2.resize(lay, (W // 8, H // 8), interpolation=cv2.INTER_AREA); glow = cv2.resize(cv2.GaussianBlur(small, (0, 0), 7), (W, H))
    img += lay + glow * 1.1
    mask = np.zeros((H, W), np.float32)
    for k, (dx, dz) in enumerate([(-.7, 5.2), (-.35, 6.4), (.45, 5.8)]):
        zz = dz + .4 * np.sin(.4 * t + k); person(mask, W / 2 + F * (dx - cam[0] - yaw * zz) / zz, hz + F * 1.75 / zz, F * 1.7 / zz, 6 * t + k * 2)
    img *= (1 - .93 * mask)[..., None]
    cv2_line = lambda a, b, w, c: cv2.line(img, a, b, c, w, cv2.LINE_AA)
    # what a phone leaves after its own noise reduction: fine shot noise and a little slow blotch, mostly in colour
    g = nr.normal(0, 1, (H, W, 3)).astype(np.float32); b = cv2.resize(nr.normal(0, 1, (H // 6, W // 6, 3)).astype(np.float32), (W, H), interpolation=cv2.INTER_CUBIC)
    img += np.sqrt(np.maximum(img, 0) * 1.1e-5 + 6e-8) * (1.0 * g + .8 * b)
    return (hlg(img) * 65535).astype('<u2').tobytes()
if __name__ == '__main__':
    import multiprocessing as mp
    cv2.setNumThreads(1)
    with mp.get_context('spawn').Pool(mp.cpu_count()) as pool:
        for b in pool.imap(frame, range(int(secs * fps)), chunksize=2): sys.stdout.buffer.write(b)
