"""Made-up handheld footage: a dry hillside with grass over a gravel floor, filmed by someone standing and turning a little.
usage: ground.py seconds fps calm|shaky | ffmpeg (rgb24, 1080x1920)"""
import sys, numpy as np, cv2
secs, fps, kind = float(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
W, H, F, S = 1080, 1920, 1500.0, 4096
r = np.random.default_rng(5)
def noise(sx, sy, s=0):
    n = cv2.GaussianBlur(np.random.default_rng(s).normal(0, 1, (S, S)).astype(np.float32), (0, 0), sigmaX=sx, sigmaY=sy); return n / n.std()
# gravel: stones of several sizes, each with a lit and a dark side
g = sum(a * (noise(s, s, k) - np.roll(noise(s, s, k), (int(s) + 1, int(s) + 1), (0, 1))) for k, (s, a) in enumerate([(1.2, 1.), (2.5, 1.), (5, .8), (12, .5)]))
g = .46 + .085 * g / g.std() * 1.6 + .03 * noise(60, 60, 9)
grass = .40 + .10 * noise(1.0, 7, 11) + .07 * noise(2.2, 14, 12) + .05 * noise(40, 40, 13)
cols = (np.array([1.04, 1.0, .90], np.float32), np.array([.98, 1.0, .62], np.float32))
yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
def look(t):
    k = 1.0 if kind == 'shaky' else .25
    yaw = k * (.16 * np.sin(.55 * t) + .012 * np.sin(6.1 * t) + .005 * np.sin(17 * t)); pitch = .10 + k * (.03 * np.sin(.8 * t + 1) + .010 * np.sin(7.3 * t + 2) + .004 * np.sin(19 * t))
    roll = k * .015 * np.sin(1.7 * t); x = k * (.05 * np.sin(1.1 * t)); return yaw, pitch, roll, x
def draw(t):
    yaw, pitch, roll, cx = look(t); u = (xx - W / 2) / F; v = (yy - H * .45) / F
    u, v = u * np.cos(roll) - v * np.sin(roll), u * np.sin(roll) + v * np.cos(roll); v = v + pitch; u = u + yaw
    Z = 1.6 / np.maximum(v, 1e-3); hill = (v < .115) & (v > -.16)
    gz, gx = Z * 420, (u * Z + cx) * 420 + 2000
    a = cv2.remap(g, (gx % S).astype(np.float32), (gz % S).astype(np.float32), cv2.INTER_AREA, borderMode=cv2.BORDER_WRAP); a = .46 + (a - .46) * np.clip(9 / Z, 0, 1)
    b = cv2.remap(grass, ((u * 1900 + 900) % S).astype(np.float32), ((v * 2300 + 1500) % S).astype(np.float32), cv2.INTER_LINEAR, borderMode=cv2.BORDER_WRAP)
    img = a[..., None] * cols[0]; img[hill] = (b[..., None] * cols[1])[hill]
    sky = v <= -.16; img[sky] = np.array([.74, .84, .95], np.float32) + (v[sky][:, None] * .4)
    for px, pz in ((-.42, 3.4), (.30, 3.9)):          # two boards on stands
        m = (np.abs(u - px / pz * 1.2) < .30 / pz) & (np.abs(v + .02) < .45 / pz); img[m] = (.18, .42, .80)
        m2 = (np.abs(u - px / pz * 1.2) < .10 / pz) & (np.abs(v + .02) < .16 / pz); img[m2] = (.92, .88, .80)
    return img
def frame(i):
    t = i / fps; img = sum(draw(t + d / fps * .35) for d in (0, .5, 1)) / 3        # a daylight shutter
    img = img + np.random.default_rng(1000 + i).normal(0, .008, img.shape).astype(np.float32)
    return (np.clip(img, 0, 1) * 255).astype(np.uint8).tobytes()
if __name__ == '__main__':
    import multiprocessing as mp
    cv2.setNumThreads(1)
    with mp.get_context('spawn').Pool(mp.cpu_count()) as pool:
        for b in pool.imap(frame, range(int(secs * fps)), chunksize=2): sys.stdout.buffer.write(b)
