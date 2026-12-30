# meadow.py OUT first last step w h samples : a flower meadow in the evening wind, four seconds that repeat. Everything is made here, nothing is copied.
import bpy, numpy as np, sys, math
out, first, last, step, W, H, spp = sys.argv[1], *map(int, sys.argv[2:8])
FPS, N = 60, 240
R = np.random.default_rng(7)
bpy.ops.wm.read_factory_settings(use_empty=True)
S = bpy.context.scene; S.render.engine = 'CYCLES'; C = S.cycles
C.samples = spp; C.use_adaptive_sampling = True; C.adaptive_threshold = .03; C.use_denoising = True; C.denoiser = 'OPENIMAGEDENOISE'
C.max_bounces = 6; C.transmission_bounces = 4; C.diffuse_bounces = 3; C.transparent_max_bounces = 4; C.caustics_reflective = C.caustics_refractive = False
S.render.resolution_x, S.render.resolution_y = W, H; S.render.use_persistent_data = False
S.view_settings.view_transform = 'AgX'; S.view_settings.look = 'AgX - Medium High Contrast'; S.view_settings.exposure = .25
S.render.image_settings.file_format = 'PNG'; S.render.image_settings.color_depth = '16'

def mat(name, col, trans=.5, rough=.55, vary=.0):
    m = bpy.data.materials.new(name); m.use_nodes = True; t = m.node_tree; t.nodes.clear(); n = t.nodes.new; L = t.links.new
    o = n('ShaderNodeOutputMaterial'); mix = n('ShaderNodeMixShader'); mix.inputs[0].default_value = trans
    d = n('ShaderNodeBsdfPrincipled'); d.inputs['Roughness'].default_value = rough; tr = n('ShaderNodeBsdfTranslucent')
    a = n('ShaderNodeVertexColor'); a.layer_name = 'Col'
    L(a.outputs[0], d.inputs['Base Color']); L(a.outputs[0], tr.inputs['Color']); L(d.outputs[0], mix.inputs[1]); L(tr.outputs[0], mix.inputs[2]); L(mix.outputs[0], o.inputs[0]); return m
def mesh(name, verts, faces, cols, material, smooth=True):
    me = bpy.data.meshes.new(name); nf, k = faces.shape
    me.vertices.add(len(verts)); me.loops.add(nf * k); me.polygons.add(nf)
    me.vertices.foreach_set('co', verts.astype('f').ravel()); me.loops.foreach_set('vertex_index', faces.astype('i').ravel())
    me.polygons.foreach_set('loop_start', np.arange(0, nf * k, k, dtype='i')); me.polygons.foreach_set('use_smooth', np.full(nf, smooth))
    c = me.color_attributes.new('Col', 'FLOAT_COLOR', 'POINT'); c.data.foreach_set('color', np.c_[cols, np.ones(len(cols))].astype('f').ravel())
    me.update(calc_edges=True); me.validate(); ob = bpy.data.objects.new(name, me); me.materials.append(material); S.collection.objects.link(ob); return ob
def move(ob, verts): ob.data.vertices.foreach_set('co', verts.astype('f').ravel()); ob.data.update()
def srgb(h): v = np.array([int(h[i:i+2], 16) for i in (0, 2, 4)]) / 255; return np.where(v <= .04045, v / 12.92, ((v + .055) / 1.055) ** 2.4)
TAU = 2 * math.pi
def ground(x, y): return .16 * np.sin(x * .55 + 1) * np.sin(y * .42) + .012 * np.maximum(0, y) ** 1.35
def wind(x, y, t, ph):   # how far things lean, x and y; repeats every N frames
    g = .55 + .45 * np.sin(TAU * (t - x * .11 - y * .07)); q = np.sin(TAU * (2 * t + ph) - x * 1.3) ; f = np.sin(TAU * (5 * t + ph * 3))
    return .30 * g + .10 * q * g + .035 * f, .08 * np.sin(TAU * (t + ph)) + .04 * f

# ---- where things stand: thick near the camera, thinner far away
def places(n, near, far, power=1.6):
    y = near + (far - near) * R.random(n) ** power; x = (R.random(n) * 2 - 1) * (1.0 + y * .62); return x, y
CAM = np.array([0, -1.55, .60])

# ---- grass
ng = 260000; gx, gy = places(ng, -1.0, 13); gh = (.26 + .34 * R.random(ng) ** 1.5) * (1 + .15 * np.sin(gx * 2) * np.cos(gy * 1.7)); gw = .0030 + .0026 * R.random(ng) + gy.clip(0) * .0007
ga = R.random(ng) * TAU; gp = R.random(ng); gl = (R.random(ng) - .5) * .5; gl2 = (R.random(ng) - .5) * .5
SEG = 5; s = np.linspace(0, 1, SEG)
def grass(t):
    wx, wy = wind(gx, gy, t, gp); z0 = ground(gx, gy)
    lx = (gl + wx)[:, None] * s ** 2 * gh[:, None]; ly = (gl2 + wy)[:, None] * s ** 2 * gh[:, None]
    z = z0[:, None] + gh[:, None] * s * (1 - .18 * (gl + wx)[:, None] ** 2 * s); w = gw[:, None] * (1 - s ** 1.6 * .93)
    a = np.stack([gx[:, None] + lx - np.cos(ga)[:, None] * w, gy[:, None] + ly - np.sin(ga)[:, None] * w, z], -1); b = np.stack([gx[:, None] + lx + np.cos(ga)[:, None] * w, gy[:, None] + ly + np.sin(ga)[:, None] * w, z], -1)
    return np.stack([a, b], 2).reshape(-1, 3)
q = np.array([[2*i, 2*i+1, 2*i+3, 2*i+2] for i in range(SEG - 1)]); gf = (q[None] + np.arange(ng)[:, None, None] * 2 * SEG).reshape(-1, 4)
c1, c2, c3 = srgb('2f5a34'), srgb('7f9f4a'), srgb('47705a'); k = R.random((ng, 1)); base = np.where(k < .5, c1 + (c2 - c1) * k * 2, c2 + (c3 - c2) * (k * 2 - 1))
gc = (base[:, None, None] * (.25 + .85 * s[None, :, None, None])).repeat(2, 2).reshape(-1, 3)
GR = mesh('grass', grass(0), gf, gc, mat('grass', None, .42, .45))

# ---- flowers: stem, eight broad petals with a notched tip and fine veins, a yellow eye of many small beads
NF = 1500; fx, fy = places(NF, -.75, 13, 1.45); keep = ~((np.abs(fx) < .20) & (fy < -.45)); fx, fy = fx[keep], fy[keep]; NF = len(fx)
fh = .42 + .30 * R.random(NF); fr = .040 + .020 * R.random(NF); fp = R.random(NF); fl = (R.random(NF) - .5) * .35; fl2 = -R.random(NF) * .25; ft = .55 + .75 * R.random(NF); fz = R.random(NF) * TAU; fd = R.random(NF) * TAU; cup = .10 + .35 * R.random(NF)
def head(t):
    wx, wy = wind(fx, fy, t, fp); lean, lean2 = fl + wx, fl2 + wy
    return np.stack([fx + lean * fh, fy + lean2 * fh, ground(fx, fy) + fh * (1 - .2 * lean ** 2)], -1), lean, lean2
NP, U, V = 8, 7, 5; u = np.linspace(0, 1, U); v = np.linspace(-1, 1, V)
uu, vv = np.meshgrid(u, v, indexing='ij'); width = .40 * np.sin(np.pi * np.clip(uu * .80 + .06, 0, 1)) ** .75; rad = .13 + uu * .87 - .07 * (uu ** 6) * (1 - np.cos(vv * np.pi * 1.5)) * .6
px, py = rad, width * vv; pz = .10 * np.sin(vv * np.pi * 2.5) * uu * .35 - .06 * vv ** 2
def frame(lean, lean2):   # which way each head faces: to the light and the camera, nodding with the wind
    n = np.stack([lean * 1.2 + .45 * np.cos(fd) * np.sin(ft), -.75 + lean2 + .35 * np.sin(fd) * np.sin(ft), .75 * np.cos(ft * .6) + .25], -1); n /= np.linalg.norm(n, axis=1, keepdims=True)
    a = np.cross(n, [0, 0, 1.]); a /= np.linalg.norm(a, axis=1, keepdims=True) + 1e-9; return n, a, np.cross(n, a)
def petals(t):
    c, l, l2 = head(t); n, a, b = frame(l, l2); th = fz[:, None] + np.arange(NP) * TAU / NP; fl_ = .05 * np.sin(TAU * (3 * t + fp[:, None] + np.arange(NP) * .37))
    x = px[None, None] * np.cos(th)[..., None, None] - py[None, None] * np.sin(th)[..., None, None]; y = px[None, None] * np.sin(th)[..., None, None] + py[None, None] * np.cos(th)[..., None, None]
    z = pz[None, None] + (cup[:, None] + fl_)[..., None, None] * px[None, None] ** 2 + .015 * (np.arange(NP) % 2)[None, :, None, None]
    P = (x[..., None] * a[:, None, None, None] + y[..., None] * b[:, None, None, None] + z[..., None] * n[:, None, None, None]) * fr[:, None, None, None, None] + c[:, None, None, None]
    return P.reshape(-1, 3)
qp = np.array([[i*V+j, i*V+j+1, (i+1)*V+j+1, (i+1)*V+j] for i in range(U - 1) for j in range(V - 1)]); pf = (qp[None] + np.arange(NF * NP)[:, None, None] * U * V).reshape(-1, 4)
kinds = np.array([[srgb('c3358f'), srgb('f59ad0')], [srgb('8a2fc4'), srgb('d49bf2')], [srgb('f3d9f1'), srgb('fffaff')], [srgb('e0559f'), srgb('ffc4de')], [srgb('9b2ab0'), srgb('e58cf0')]]); kd = R.choice(5, NF, p=[.27, .24, .2, .17, .12])
g = (uu ** .8)[..., None]; vein = 1 - .22 * (np.abs(np.sin(vv * np.pi * 2)) < .35)[..., None] * (1 - uu[..., None] * .5)
pc = ((kinds[kd, 0][:, None, None, None] * (1 - g) + kinds[kd, 1][:, None, None, None] * g) * vein * (.82 + .25 * R.random((NF, 1, 1, 1, 1)))).repeat(NP, 1).reshape(-1, 3)
PE = mesh('petals', petals(0), pf, pc, mat('petals', None, .5, .5))
# the eye: beads
NB = 34; bi = np.arange(NB) + .5; br = np.sqrt(bi / NB) * .20; bt = bi * 2.39996; bz = .10 * np.sqrt(np.clip(1 - (br / .21) ** 2, 0, 1)) + .02
O = np.array([[1,0,0],[-1,0,0],[0,1,0],[0,-1,0],[0,0,1],[0,0,-1]], float) * .026; of = np.array([[0,2,4],[2,1,4],[1,3,4],[3,0,4],[2,0,5],[1,2,5],[3,1,5],[0,3,5]])
def eyes(t):
    c, l, l2 = head(t); n, a, b = frame(l, l2); p = np.stack([br * np.cos(bt), br * np.sin(bt), bz], -1)[:, None] + O[None]
    return ((p[None, ..., 0:1] * a[:, None, None] + p[None, ..., 1:2] * b[:, None, None] + p[None, ..., 2:3] * n[:, None, None]) * fr[:, None, None, None] + c[:, None, None]).reshape(-1, 3)
ef = (of[None] + np.arange(NF * NB)[:, None, None] * 6).reshape(-1, 3); ec = (srgb('f2a81d') * (.55 + .7 * R.random((NF * NB, 1)))).repeat(6, 0)
EY = mesh('eyes', eyes(0), ef, ec, mat('eyes', None, .1, .7))
SS = 7; ss = np.linspace(0, 1, SS)
def stems(t):
    c, l, l2 = head(t); x = fx[:, None] + l[:, None] * fh[:, None] * ss ** 2; y = fy[:, None] + l2[:, None] * fh[:, None] * ss ** 2; z = ground(fx, fy)[:, None] + (c[:, 2] - ground(fx, fy))[:, None] * ss
    an = np.arange(4) * TAU / 4; w = .0032 * (1 - .35 * ss)
    return np.stack([x[..., None] + np.cos(an) * w[None, :, None], y[..., None] + np.sin(an) * w[None, :, None], np.repeat(z[..., None], 4, 2)], -1).reshape(-1, 3)
qs = np.array([[i*4+j, i*4+(j+1)%4, (i+1)*4+(j+1)%4, (i+1)*4+j] for i in range(SS - 1) for j in range(4)]); sf = (qs[None] + np.arange(NF)[:, None, None] * 4 * SS).reshape(-1, 4)
ST = mesh('stems', stems(0), sf, np.tile(srgb('4d7a3f'), (NF * 4 * SS, 1)), mat('stems', None, .2, .5))

# ---- lavender and tiny white sprays between them: beads on thin stalks
NL = 2600; vx, vy = places(NL, -.8, 11, 1.4); vh = .34 + .30 * R.random(NL); vp = R.random(NL); vl = (R.random(NL) - .5) * .4; vk = R.random(NL) < .62; BL = 70
bu = R.random((NL, BL)); ban = R.random((NL, BL)) * TAU; spray = np.where(vk[:, None], .011 * (1 - .55 * bu), .062 * np.sqrt(R.random((NL, BL)))); up = np.where(vk[:, None], 1 - .34 * bu, 1 - .10 * bu); bs = np.where(vk, .0042, .0032)[:, None] * (.7 + .6 * R.random((NL, BL)))
def lav(t):
    wx, wy = wind(vx, vy, t, vp); l = vl + wx; z0 = ground(vx, vy)
    c = np.stack([vx[:, None] + (l * vh)[:, None] * up ** 2 + spray * np.cos(ban), vy[:, None] + (wy * vh)[:, None] * up ** 2 + spray * np.sin(ban), z0[:, None] + vh[:, None] * up], -1)
    return (c[:, :, None] + O[None, None] / .026 * bs[:, :, None, None]).reshape(-1, 3)
lc = np.where(vk[:, None, None], srgb('9a4fd8') + (srgb('dcaef5') - srgb('9a4fd8')) * R.random((NL, BL, 1)), srgb('fff4fb') * (.75 + .25 * R.random((NL, BL, 1)))).repeat(6, 1).reshape(-1, 3)
LV = mesh('lav', lav(0), (of[None] + np.arange(NL * BL)[:, None, None] * 6).reshape(-1, 3), lc, mat('lav', None, .35, .6))
def lst(t):
    wx, wy = wind(vx, vy, t, vp); l = vl + wx; k_ = np.linspace(0, 1, 5); x = vx[:, None] + (l * vh)[:, None] * k_ ** 2; y = vy[:, None] + (wy * vh)[:, None] * k_ ** 2; z = ground(vx, vy)[:, None] + vh[:, None] * k_
    return np.stack([np.stack([x - .0016, y, z], -1), np.stack([x + .0016, y, z], -1)], 2).reshape(-1, 3)
LS = mesh('lst', lst(0), (q[None] + np.arange(NL)[:, None, None] * 10).reshape(-1, 4), np.tile(srgb('5f8a4d'), (NL * 10, 1)), mat('lst', None, .3, .6))

# ---- soil, hills, trees far away
def sheet_(name, x0, x1, y0, y1, nx, ny, f, col):
    X, Y = np.meshgrid(np.linspace(x0, x1, nx), np.linspace(y0, y1, ny)); v_ = np.stack([X, Y, f(X, Y)], -1).reshape(-1, 3); i = (np.arange(ny - 1)[:, None] * nx + np.arange(nx - 1)).ravel()
    return mesh(name, v_, np.stack([i, i + 1, i + nx + 1, i + nx], -1), np.tile(srgb(col), (len(v_), 1)), mat(name, None, 0, 1))
sheet_('soil', -14, 14, -3, 16, 120, 120, lambda x, y: ground(x, y) - .01, '2c3a20')
sheet_('hill1', -60, 60, 16, 45, 90, 30, lambda x, y: .2 + (y - 16) * .10 + 1.0 * np.sin(x * .09 + .6), '4c5c57'); sheet_('hill2', -150, 150, 50, 90, 90, 20, lambda x, y: 1 + (y - 50) * .20 + 3 * np.sin(x * .035 + 2.1), '6d6a8e')
nt = 260; tx = (R.random(nt) * 2 - 1) * 34; ty = 17 + R.random(nt) * 10; tr = .7 + 1.3 * R.random(nt); tv, tc = [], []
for i in range(nt):
    m_ = 1500; d_ = R.normal(size=(m_, 3)); d_ /= np.linalg.norm(d_, axis=1, keepdims=True); p_ = d_ * (R.random((m_, 1)) ** .33) * [1, 1, 1.35] * tr[i] + [tx[i], ty[i], .5 + (ty[i] - 16) * .1 + tr[i] * 1.1]
    e1 = R.normal(size=(m_, 3)) * .050; e2 = R.normal(size=(m_, 3)) * .050; tv.append(np.stack([p_, p_ + e1, p_ + e1 + e2, p_ + e2], 1).reshape(-1, 3)); tc.append(np.tile(srgb(['39543f', '4d6846', '5c5a50', '4a4a66'][i % 4]) * (.7 + .5 * R.random()), (m_ * 4, 1)))
tv = np.concatenate(tv); mesh('trees', tv, np.arange(len(tv)).reshape(-1, 4), np.concatenate(tc), mat('trees', None, .35, .9), False)

# ---- petals and seeds in the air, each on its own path that closes
NA = 90; ax = (R.random(NA) * 2 - 1) * 2.4; ay = -.7 + R.random(NA) * 5; az = .35 + R.random(NA) * 1.1; aph = R.random(NA); ar = .008 + .010 * R.random(NA); arot = R.integers(1, 3, NA)
def air(t):
    tt = (t + aph) % 1; x = ax + (tt - .5) * 1.7; z = az + .10 * np.sin(TAU * (2 * tt + aph)) - (tt - .5) * .22; y = ay + .08 * np.sin(TAU * tt); r_ = TAU * arot * tt; fade = np.clip(np.minimum(tt, 1 - tt) * 12, 0, 1)
    a = np.stack([np.cos(r_), np.sin(r_) * .4, np.sin(r_ * 1) * .8], -1); b = np.stack([-np.sin(r_) * .3, np.cos(r_) * .9, .5 * np.cos(r_ + aph * 6)], -1); c = np.stack([x, y, z], -1)[:, None]
    q_ = np.array([[-1, 0], [-.3, -.62], [.7, -.45], [1, 0], [.7, .45], [-.3, .62]]); return (c + (q_[None, :, :1] * a[:, None] + q_[None, :, 1:] * b[:, None]) * (ar * fade)[:, None, None]).reshape(-1, 3)
AI = mesh('air', air(0), np.arange(NA * 6).reshape(-1, 6), np.repeat(kinds[R.integers(0, 5, NA), 1], 6, 0), mat('air', None, .5, .6))

# ---- low sun behind the flowers, evening sky
w = bpy.data.worlds.new('w'); S.world = w; w.use_nodes = True; t = w.node_tree; bg = t.nodes['Background']; tc_ = t.nodes.new('ShaderNodeTexCoord'); sx = t.nodes.new('ShaderNodeSeparateXYZ'); ra = t.nodes.new('ShaderNodeValToRGB')
t.links.new(tc_.outputs['Generated'], sx.inputs[0]); t.links.new(sx.outputs['Z'], ra.inputs[0]); t.links.new(ra.outputs[0], bg.inputs[0]); e = ra.color_ramp.elements
e[0].position = 0; e[0].color = (*srgb('ffc9a8'), 1); e[1].position = .55; e[1].color = (*srgb('5a63b8'), 1)
for p_, h_ in ((.05, 'ffb7b0'), (.13, 'e39ccb'), (.27, '9a86d6')): x_ = e.new(p_); x_.color = (*srgb(h_), 1)
bg.inputs[1].default_value = 1.0
def sun(rot, power, col, ang): l = bpy.data.lights.new('sun', 'SUN'); l.energy = power; l.color = col; l.angle = ang; o = bpy.data.objects.new('sun', l); o.rotation_euler = rot; S.collection.objects.link(o)
sun((math.radians(-61), 0, math.radians(-32)), 9.0, (1, .74, .50), .02); sun((math.radians(52), 0, math.radians(35)), 1.0, (.78, .76, 1), .5)

# ---- a phone held in two hands: drifts sideways and trembles a little
cam = bpy.data.cameras.new('c'); co = bpy.data.objects.new('c', cam); S.collection.objects.link(co); S.camera = co; cam.lens = 38; cam.sensor_width = 36; cam.dof.use_dof = True; cam.dof.aperture_fstop = 9; cam.dof.focus_distance = 1.7
def camera(t):
    a = TAU * t; co.location = CAM + np.array([.16 * math.sin(a), .05 * math.cos(a), .02 * math.sin(2 * a + 1)])
    co.rotation_euler = (math.radians(87.2) + .006 * math.sin(3 * a) + .0022 * math.sin(11 * a + 1), .005 * math.sin(2 * a + .5), -.030 * math.sin(a) + .003 * math.sin(7 * a + 2) + .0015 * math.sin(13 * a))
for f in range(first, last, step):
    t = f / N; move(GR, grass(t)); move(PE, petals(t)); move(EY, eyes(t)); move(ST, stems(t)); move(LV, lav(t)); move(LS, lst(t)); move(AI, air(t)); camera(t)
    S.render.filepath = f'{out}/{f:04d}.png'; bpy.ops.render.render(write_still=True)
