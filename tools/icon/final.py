import sys, time
finish_key = sys.argv[1]; N = int(sys.argv[2])
sys.argv = ['x']
exec(open('avatar_mock.py').read().split('def font(')[0])
FINISHES.update({
 'silver': (0xCACACA,1,.18,0), 'titanium': (0xC6C6C6,1,.32,0), 'black': (0x444445,1,.22,.6),
 'stealth': (0x3A393A,.9,.55,0), 'gold': (0xEED8B4,1,.18,0), 'roseGold': (0xAF7E67,1,.20,0),
 'ceramicWhite': (0xECE9E7,0,.25,1), 'ceramicNavy': (0x0D1E28,0,.25,1),
 'ceramicTeal': (0x1E4A4C,0,.25,1), 'ceramicPink': (0xD9B3AE,0,.25,1)})
# A finer cross-section (smooth normals on the curved inner shell), evaluated in
# chunks so rays x edges never has to sit in memory at once.
# Smooth profile: interpolate the crown's drop table with a monotone cubic
# (Fritsch-Carlson) instead of straight segments, so the curve has no creases.
def drop_at(p, u):
    xs = [0.0] + [x for x, _ in p["drop"]]; ys = [p["edge"]] + [d for _, d in p["drop"]]
    if u <= 0: return ys[0]
    if u >= xs[-1]: return ys[-1]
    n = len(xs); h = [xs[i+1] - xs[i] for i in range(n-1)]; dl = [(ys[i+1] - ys[i]) / h[i] for i in range(n-1)]
    m = [dl[0]] + [0.0 if dl[i-1] * dl[i] <= 0 else 3 * (h[i-1] + h[i]) / ((2*h[i] + h[i-1]) / dl[i-1] + (h[i] + 2*h[i-1]) / dl[i]) for i in range(1, n-1)] + [dl[-1]]
    i = max(k for k in range(n-1) if xs[k] <= u); t = (u - xs[i]) / h[i]
    return ((2*t**3 - 3*t**2 + 1) * ys[i] + (t**3 - 2*t**2 + t) * h[i] * m[i]
            + (-2*t**3 + 3*t**2) * ys[i+1] + (t**3 - t**2) * h[i] * m[i+1])
_poly_src = open('ring_preview.py').read().split('def polygon(')[1].split('def sd_polygon')[0]
exec('def polygon(' + _poly_src.replace('n = 20', 'n = 160'))
_sd_polygon = sd_polygon
def sd_polygon(q, V):
    out = np.empty(len(q))
    for i in range(0, len(q), 60000):
        out[i:i + 60000] = _sd_polygon(q[i:i + 60000], V)
    return out
# Smooth reflections: a 4x larger studio map, sampled bilinearly (the preview's
# nearest-neighbour lookup into a 512x256 map bands on large curved surfaces).
ENV = studio(2048, 1024)
ENV_BLUR = {r: np.asarray(ENV.filter(ImageFilter.GaussianBlur(r * 4)), dtype=np.float32) / 255 for r in (0, 2, 5, 10, 22, 45)}
def env_lookup(dirs, rough):
    lv = min(ENV_BLUR, key=lambda r: abs(r - rough * 60))
    E = ENV_BLUR[lv]; H, W, _ = E.shape
    u = ((np.arctan2(dirs[:, 0], -dirs[:, 2]) / (2 * np.pi) + 0.5) % 1) * (W - 1)
    v = (np.arccos(np.clip(dirs[:, 1], -1, 1)) / np.pi) * (H - 1)
    x0 = np.floor(u).astype(int); y0 = np.floor(v).astype(int)
    x1 = np.minimum(x0 + 1, W - 1); y1 = np.minimum(y0 + 1, H - 1)
    fx = (u - x0)[:, None]; fy = (v - y0)[:, None]
    return (E[y0, x0] * (1 - fx) * (1 - fy) + E[y0, x1] * fx * (1 - fy)
            + E[y1, x0] * (1 - fx) * fy + E[y1, x1] * fx * fy)
_rc = open('avatar_mock.py').read().split('def render_cam(')[1].split('def avatar(')[0]
exec('def render_cam(' + _rc.replace('range(70)', 'range(260)').replace('4e-4', '1.5e-4').replace('tt[idx] += d * 0.9', 'tt[idx] += d * 0.8'))
model = 'ceramic' if finish_key.startswith('ceramic') else 'ring4'
t = time.time()
im = render_cam(model, finish_key, N, 0.9, 1.9, (0.30, -0.42), (15, 15, 15))
im.resize((1024, 1024), Image.LANCZOS).save(f'../icon/out/{finish_key}.png')
print(finish_key, round(time.time() - t), 's', flush=True)
