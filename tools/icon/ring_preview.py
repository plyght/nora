"""Offline preview of Nora's procedural ring (mirrors ios/Nora/Design/Ring3D.swift).

Ray-marches the swept cross-section (same measured profile tables), shades it by
reflecting into the same high-key studio environment with roughness-blurred
lookups, and uses the same calibrated sRGB finish values. Not SceneKit, but the
same geometry, materials and lighting idea, for quick visual review.
"""
import math, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

# ---------- profile (mirror of RingProfile) ----------
PROFILES = {
    "ring5": dict(drop=[(0.025, .24), (0.05, .15), (0.075, .10), (0.10, .067), (0.15, .034), (0.20, .02), (0.25, .01), (0.30, 0)],
                  edge=0.34, side=0.24, domes=[-60, -36, 36, 60], w=6.09, t=2.28),
    "ring4": dict(drop=[(0.025, .25), (0.05, .11), (0.075, .07), (0.10, .045), (0.20, .008), (0.30, 0)],
                  edge=0.36, side=0.42, domes=[], w=7.90, t=2.88),
    "ceramic": dict(drop=[(0.05, .07), (0.10, .035), (0.15, .025), (0.25, .01), (0.40, 0)],
                    edge=0.15, side=0.38, domes=[], w=7.90, t=3.51),
}

def drop_at(p, u):
    if u <= 0: return p["edge"]
    prev = (0.0, p["edge"])
    for x, d in p["drop"]:
        if u <= x: return prev[1] + (d - prev[1]) * (u - prev[0]) / (x - prev[0])
        prev = (x, d)
    return 0.0

def polygon(p, size=9):
    inner_r = (11.63 + 0.8128 * size) / 2
    t, w = p["t"], p["w"]; R = inner_r + t; half = w / 2; n = 20
    outer = [(-half * math.cos(math.pi * k / n), 0) for k in range(n + 1)]
    outer = [(x, R - t * drop_at(p, (half - abs(x)) / w)) for x, _ in outer]
    depth = min(p["edge"] + p["side"], 0.82)
    inner = []
    for k in range(n + 1):
        x = half * math.cos(math.pi * k / n)
        e = math.sqrt(max(0, 1 - (x / half) ** 2))
        inner.append((x, R - t * (depth + (1 - depth) * e)))
    poly = outer + [(half, R - t * depth)] + inner + [(-half, R - t * depth)]
    # drop consecutive duplicates (zero-length edges), normalise so outer radius = 1
    P = [poly[0]]
    for q in poly[1:]:
        if math.dist(q, P[-1]) > 1e-9: P.append(q)
    if math.dist(P[0], P[-1]) < 1e-9: P.pop()
    return np.array(P) / R, inner_r / R, t / R, w / R

def sd_polygon(q, V):
    """Signed distance from 2D points q (N,2) to closed polygon V (M,2), vectorised over edges."""
    A = V; B = np.roll(V, 1, axis=0)                      # edge i: from V[i-1] to V[i]
    E = B - A                                             # (M,2)
    W = q[:, None, :] - A[None]                           # (N,M,2)
    tt = np.clip(np.einsum('nmk,mk->nm', W, E) / np.maximum(np.sum(E * E, 1), 1e-12), 0, 1)
    Bv = W - tt[..., None] * E[None]
    d = np.min(np.einsum('nmk,nmk->nm', Bv, Bv), axis=1)
    c1 = q[:, None, 1] >= A[None, :, 1]; c2 = q[:, None, 1] < B[None, :, 1]
    c3 = E[None, :, 0] * W[..., 1] > E[None, :, 1] * W[..., 0]
    flips = ((c1 & c2 & c3) | (~c1 & ~c2 & ~c3)).sum(1)
    return np.where(flips % 2 == 1, -1.0, 1.0) * np.sqrt(d)

def scene_sdf(P, poly, domes):
    q = np.stack([P[:, 2], np.hypot(P[:, 0], P[:, 1])], axis=1)   # (axial, radial)
    d = sd_polygon(q, poly)
    for (c, radii) in domes:                                       # ellipsoids (approx SDF)
        k0 = np.linalg.norm((P - c) / radii, axis=1)
        k1 = np.linalg.norm((P - c) / (radii ** 2), axis=1)
        d = np.minimum(d, k0 * (k0 - 1) / np.maximum(k1, 1e-6))
    return d

# ---------- studio environment (mirror of studioEnvironment) ----------
def studio(W=512, H=256):
    img = Image.new("RGB", (W, H)); px = np.zeros((H, W, 3))
    v = np.linspace(0, 1, H)[:, None]
    g = np.where(v < 0.5, 0.55 + (0.80 - 0.55) * v / 0.5, 0.80 + (0.40 - 0.80) * (v - 0.5) / 0.5)
    px[:] = (g * np.array([0.91, 0.89, 0.88]))[:, None, :].repeat(W, 1).reshape(H, W, 3) if False else g[:, :, None] * np.array([0.91, 0.89, 0.88])
    im = Image.fromarray((np.clip(px, 0, 1) * 255).astype(np.uint8)); d = ImageDraw.Draw(im)
    def box(x0, y0, x1, y1, val): d.rounded_rectangle([x0 * W, y0 * H, x1 * W, y1 * H], radius=8, fill=(int(val * 255),) * 3)
    box(0.30, 0.05, 0.70, 0.25, 1.0)
    for u in (0.5 - 1 / 6, 0.5 + 1 / 6): box(u - 0.025, 0.2, u + 0.025, 0.7, 0.85)
    im = im.filter(ImageFilter.GaussianBlur(3)); d = ImageDraw.Draw(im)
    for u in (0.5 - 25 / 360, 0.5 + 25 / 360): d.rectangle([(u - 0.03) * W, 0.12 * H, (u + 0.03) * W, 0.82 * H], fill=(8, 8, 8))
    return im

ENV = studio()
ENV_BLUR = {r: np.asarray(ENV.filter(ImageFilter.GaussianBlur(r)), dtype=np.float32) / 255 for r in (0, 2, 5, 10, 22, 45)}

def env_lookup(dirs, rough):
    lv = min(ENV_BLUR, key=lambda r: abs(r - rough * 60))
    E = ENV_BLUR[lv]; H, W, _ = E.shape
    # equirect: SceneKit-ish (+y up, camera looks along -z)
    u = (np.arctan2(dirs[:, 0], -dirs[:, 2]) / (2 * np.pi) + 0.5) % 1
    v = np.arccos(np.clip(dirs[:, 1], -1, 1)) / np.pi
    return E[(v * (H - 1)).astype(int), (u * (W - 1)).astype(int)]

def srgb2lin(c): c = np.asarray(c) / 255; return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)
def lin2srgb(c): c = np.clip(c, 0, 1); return np.where(c <= 0.0031308, c * 12.92, 1.055 * c ** (1 / 2.4) - 0.055)

FINISHES = {   # hex, metalness, roughness, clearcoat
    "Silver": (0xCACACA, 1, .18, 0), "Brushed Silver": (0xC6C6C6, 1, .32, 0), "Black": (0x444445, 1, .22, .6),
    "Stealth": (0x3A393A, .9, .55, 0), "Gold (R5)": (0xEED8B4, 1, .18, 0), "Gold (R4)": (0xCCA97A, 1, .25, 0),
    "Rose": (0xAF7E67, 1, .20, 0), "Ceramic White": (0xECE9E7, 0, .25, 1), "Ceramic Navy": (0x0D1E28, 0, .25, 1),
}

def rot(ax, a):
    c, s = math.cos(a), math.sin(a)
    return {"x": np.array([[1, 0, 0], [0, c, -s], [0, s, c]]), "y": np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]]),
            "z": np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])}[ax]

def render(model, finish, spin=0.6, N=300, bg=(15, 15, 15)):
    p = PROFILES[model]; poly, rin, t, w = polygon(p)
    domes = []
    for deg in p["domes"]:
        a = math.radians(-90 + deg); h = 0.2 * t
        c = np.array([(rin + h * 0.35) * math.cos(a), (rin + h * 0.35) * math.sin(a), 0])
        domes.append((c, np.array([h, h, 0.225 * w]) * 0 + np.array([max(h, 1e-3), 0.25 * w, 0.225 * w])))
    # camera like the app: at (0, .9, 4.6) looking at origin, FOV 30°
    cam = np.array([0, 0.9, 4.6]); fwd = -cam / np.linalg.norm(cam)
    right = np.cross(fwd, [0, 1, 0]); right /= np.linalg.norm(right); up = np.cross(right, fwd)
    f = 1 / math.tan(math.radians(30) / 2)
    ys, xs = np.mgrid[0:N, 0:N]; sx = (xs + .5) / N * 2 - 1; sy = 1 - (ys + .5) / N * 2
    D = (sx[..., None] * right + sy[..., None] * up + f * fwd).reshape(-1, 3); D /= np.linalg.norm(D, axis=1)[:, None]
    # ring transform: tilt -0.32 about x, then spin about y (world); invert into object space
    M = rot("y", spin) @ rot("x", -0.32); Mi = M.T
    O = (Mi @ cam)[None].repeat(len(D), 0); Do = D @ Mi.T
    bproj = -np.sum(O * Do, 1); cdist = np.sum(O * O, 1) - bproj ** 2
    alive = cdist < 1.06 ** 2
    tt = np.where(alive, bproj - np.sqrt(np.maximum(1.06 ** 2 - cdist, 0)), 0.0)
    hit = np.zeros(len(D), bool)
    for _ in range(70):
        idx = np.where(alive)[0]
        if len(idx) == 0: break
        P = O[idx] + Do[idx] * tt[idx, None]
        d = scene_sdf(P, poly, domes)
        tt[idx] += d * 0.9
        hit[idx[d < 4e-4]] = True; alive[idx[(d < 4e-4) | (tt[idx] > 8)]] = False
    img = np.tile(np.array(bg, np.float32) / 255, (len(D), 1))
    hi = np.where(hit)[0]
    if len(hi):
        P = O[hi] + Do[hi] * tt[hi, None]; e = 1e-4
        n = np.stack([scene_sdf(P + np.array(v) * e, poly, domes) - scene_sdf(P - np.array(v) * e, poly, domes)
                      for v in ([1, 0, 0], [0, 1, 0], [0, 0, 1])], 1)
        n /= np.linalg.norm(n, axis=1)[:, None]
        radial = P[:, :2] / np.maximum(np.linalg.norm(P[:, :2], axis=1)[:, None], 1e-6)
        is_inner = np.sum(n[:, :2] * radial, axis=1) < -0.3
        is_dome = np.zeros(len(P), bool)
        for c, r in domes: is_dome |= np.linalg.norm((P - c) / r, axis=1) < 1.05
        nw = n @ M.T; dw = D[hi]                                     # world space
        refl = dw - 2 * np.sum(dw * nw, 1)[:, None] * nw
        hexv, metal, rough, coat = FINISHES[finish]
        base = srgb2lin([(hexv >> 16) & 255, (hexv >> 8) & 255, hexv & 255])
        cosv = np.clip(-np.sum(dw * nw, 1), 0, 1)[:, None]
        def shade(base, metal, rough, coat):
            F0 = 0.04 * (1 - metal) + base * metal
            F = F0 + (1 - F0) * (1 - cosv) ** 5
            spec = srgb2lin(env_lookup(refl, rough) * 255) * F
            diff = srgb2lin(env_lookup(nw, 0.9) * 255) * base * (1 - metal) * (1 - F)
            col = spec + diff
            if coat: col = col * (1 - 0.04 * coat) + srgb2lin(env_lookup(refl, 0.03) * 255) * (0.04 + 0.96 * (1 - cosv) ** 5) * coat
            return col * 1.2
        col = shade(base, metal, rough, coat)
        silver = shade(srgb2lin([202, 202, 202]), 1, 0.10, 0)
        col = np.where(is_inner[:, None], silver, col)
        glass = shade(srgb2lin([8, 8, 8]), 0, 0.06, 1)
        col = np.where(is_dome[:, None], glass, col)
        img[hi] = lin2srgb(col)
    im = Image.fromarray((img.reshape(N, N, 3) * 255).astype(np.uint8))
    return im

if __name__ == "__main__":
    out = sys.argv[1]
    shots = [("ring5", "Silver"), ("ring5", "Black"), ("ring5", "Gold (R5)"), ("ring5", "Rose"),
             ("ring5", "Stealth"), ("ring5", "Brushed Silver"), ("ring4", "Gold (R4)"), ("ring4", "Stealth"),
             ("ceramic", "Ceramic White"), ("ceramic", "Ceramic Navy")]
    tiles = []
    for i, (m, f) in enumerate(shots):
        im = render(m, f, spin=0.5 + 0.35 * (i % 3))
        d = ImageDraw.Draw(im); d.text((14, 12), f"{ {'ring5':'Ring 5','ring4':'Ring 4','ceramic':'Ring 4 Ceramic'}[m]} · {f}", fill=(200, 200, 200))
        tiles.append(im); print("rendered", m, f, flush=True)
    cols = 5; W = tiles[0].width
    sheet = Image.new("RGB", (cols * W, math.ceil(len(tiles) / cols) * W), (15, 15, 15))
    for i, t in enumerate(tiles): sheet.paste(t, ((i % cols) * W, (i // cols) * W))
    sheet.save(out); print("saved", out)
