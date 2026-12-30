# night.py OUT first last step w h samples : a snowy lane between firs full of tiny lights, snow falling, four seconds that repeat. Everything is made here.
import bpy, numpy as np, sys, math
out, first, last, step, W, H, spp = sys.argv[1], *map(int, sys.argv[2:8]); N = 240; R = np.random.default_rng(5); TAU = 2 * math.pi
src = open(__file__.replace('night.py', 'meadow.py')).read(); exec(src[src.index('bpy.ops.wm.read'):src.index('TAU = 2')])     # the same small helpers
S.view_settings.exposure = .1; S.view_settings.look = 'AgX - Punchy'
def glow(name, power):
    m = bpy.data.materials.new(name); m.use_nodes = True; t = m.node_tree; t.nodes.clear(); o = t.nodes.new('ShaderNodeOutputMaterial'); e = t.nodes.new('ShaderNodeEmission'); a = t.nodes.new('ShaderNodeVertexColor'); a.layer_name = 'Col'; e.inputs[1].default_value = power
    t.links.new(a.outputs[0], e.inputs[0]); t.links.new(e.outputs[0], o.inputs[0]); m.cycles.emission_sampling = 'NONE'; return m
G = np.array([[math.cos(k * TAU / 8), 0, math.sin(k * TAU / 8)] for k in range(8)])      # a round dot that faces the camera
def beads(c, r): return (c[:, None] + G[None] * np.asarray(r).reshape(-1, 1, 1)).reshape(-1, 3)
def bf(n): return np.arange(n * 8).reshape(-1, 8)
# ---- firs, both sides of the lane: whorls of drooping boughs, each a fan of needles, snow on top
trees = [(s * (1.75 + .5 * R.random() + .05 * k), 1.2 + k * 1.55 + R.random() * .5, 2.3 + 1.1 * R.random()) for k in range(12) for s in (-1, 1)] + [(s * (3.9 + R.random()), 2.0 + k * 2.1, 3 + R.random()) for k in range(9) for s in (-1, 1)]
nv, nc, lv, lc, lp = [], [], [], [], []
pal = np.array([srgb(h) for h in ('ffb35c', 'ffd9a0', 'ff4f9a', '9a5cff', '58b8ff', 'fff1dd')]); pick = [.30, .28, .15, .14, .05, .08]
for x, y, h in trees:
    n = int(15000 * h / 2.8 / (1 + max(0, y - 5) * .10)); u = R.random(n) ** .8; a = R.random(n) * TAU; tier = np.floor(u * 15) / 15 + .012; zc = .18 + tier * (h - .18); rm = (1 - tier) * h * .30 + .03; k = R.random(n) ** .55; r = rm * k
    z = zc - .30 * r + .05 * np.sin(a * 9 + tier * 40) * k; c = np.stack([x + r * np.cos(a), y + r * np.sin(a), z], -1); d = np.stack([np.cos(a), np.sin(a), np.full(n, -.25)], -1); t_ = np.stack([-np.sin(a), np.cos(a), np.zeros(n)], -1)
    L_ = (.045 + .04 * R.random(n))[:, None]; sp = (R.random(n)[:, None] - .5) * 1.6; tip = c + (d + t_ * sp) * L_ + [0, 0, .01]; w = t_ * .0045 + np.array([0, 0, .003])
    nv.append(np.stack([c - w, c + w, tip], 1).reshape(-1, 3)); snow = (R.random(n) < .24 + .3 * (k > .8))[:, None]; g = srgb('1f4a3a') * (.5 + .9 * R.random((n, 1))); nc.append(np.where(snow, srgb('dfe6ff'), g).repeat(3, 0))
    m = int(420 * h / 2.8 / (1 + max(0, y - 6) * .05)); u = R.random(m); a = u * 60 + R.random(m) * .5; rr = (1 - u) * h * .30 + .05; lv.append(np.stack([x + rr * np.cos(a), y + rr * np.sin(a), .22 + u * (h - .2) - .27 * rr], -1)); lc.append(pal[R.choice(6, m, p=pick)]); lp.append(np.full(m, .0085))
nv = np.concatenate(nv); mesh('firs', nv, np.arange(len(nv)).reshape(-1, 3), np.concatenate(nc), mat('firs', None, .15, .7), False)
# strings of lights over the lane
for k in range(9):
    y = 1.6 + k * 1.7; s = np.linspace(0, 1, 64); lv.append(np.stack([-1.75 + 3.5 * s, y + .3 * np.sin(s * 3 + k), 2.35 - .55 * np.sin(s * math.pi) + .03 * np.sin(k * 7)], -1)); lc.append(np.tile(pal[[0, 1, 2, 3][k % 4]], (64, 1))); lp.append(np.full(64, .012))
lv, lc, lp = map(np.concatenate, (lv, lc, lp)); tw = R.random(len(lv)); LM = mesh('lights', beads(lv, lp), bf(len(lv)), lc.repeat(8, 0), glow('lights', 26), False)
# the ground: trodden snow that glitters
gx, gy = np.meshgrid(np.linspace(-7, 7, 420), np.linspace(-1, 19, 560)); bumps = sum(np.sin(gx * f * np.cos(p) + gy * f * np.sin(p) + p * 5) / f for f, p in zip(R.uniform(3, 26, 22), R.random(22) * TAU)) * .035 + .012 * R.random(gx.shape); gz = bumps * (.6 + .4 * (np.abs(gx) < .9)) + .14 * np.clip(np.abs(gx) - .95, 0, 1)
gv = np.stack([gx, gy, gz], -1).reshape(-1, 3); i = (np.arange(559)[:, None] * 420 + np.arange(419)).ravel(); GM = mat('ground', None, 0, .38); mesh('ground', gv, np.stack([i, i + 1, i + 421, i + 420], -1), np.tile(srgb('c9d2f2'), (len(gv), 1)), GM)
# soft light from the trees onto the snow: a few lamps in the firs' colours
for x, y, h in trees[:18]:
    l = bpy.data.lights.new('l', 'POINT'); l.energy = 16; l.color = tuple(pal[R.choice(4, p=[.4, .25, .2, .15])]); l.shadow_soft_size = .5; o = bpy.data.objects.new('l', l); o.location = (x * .62, y - .1, .75); S.collection.objects.link(o)
# snow in the air, each flake on a path that closes
NS = 5200; fx = (R.random(NS) - .5) * 9; fy = .7 + 14 * R.random(NS) ** 1.3; fz = R.random(NS); fs = R.integers(1, 3, NS); fr = .0045 + .006 * R.random(NS); fp = R.random(NS); HT = 3.4
def snow(t): z = HT * ((fz - t * fs * .5 * 2 / 2) % 1); return beads(np.stack([fx + .12 * np.sin(TAU * (t + fp)) + .05 * np.sin(TAU * (3 * t + fp * 2)), fy + .08 * np.cos(TAU * (t + fp)), z], -1), fr)
SN = mesh('snow', snow(0), bf(NS), np.tile(srgb('f4f6ff'), (NS * 8, 1)) * .9, glow('snow', .55), False)
w = bpy.data.worlds.new('w'); S.world = w; w.use_nodes = True; w.node_tree.nodes['Background'].inputs[0].default_value = (*srgb('2a2350'), 1); w.node_tree.nodes['Background'].inputs[1].default_value = .55
cam = bpy.data.cameras.new('c'); co = bpy.data.objects.new('c', cam); S.collection.objects.link(co); S.camera = co; cam.lens = 27; cam.dof.use_dof = True; cam.dof.aperture_fstop = 8; cam.dof.focus_distance = 3.2
base = lc.repeat(8, 0); col = LM.data.color_attributes['Col']
for f in range(first, last, step):
    t = f / N; a = TAU * t; move(SN, snow(t)); k = .55 + .45 * np.sin(TAU * (np.where(tw < .5, 1, 2) * t + tw * 9)) ; col.data.foreach_set('color', np.c_[base * k.repeat(8)[:, None], np.ones(len(base))].astype('f').ravel()); LM.data.update()
    co.location = (.14 * math.sin(a), -.2 + .12 * math.cos(a), 1.15 + .025 * math.sin(2 * a)); co.rotation_euler = (math.radians(89) + .008 * math.sin(3 * a) + .003 * math.sin(11 * a), .006 * math.sin(2 * a), -.05 * math.sin(a) + .004 * math.sin(7 * a + 1))
    S.render.filepath = f'{out}/{f:04d}.png'; bpy.ops.render.render(write_still=True)
