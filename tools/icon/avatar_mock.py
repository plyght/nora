import math, numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter
exec(open('ring_preview.py').read().split('if __name__')[0])

def closeup(model, finish, N=360, spin=0.9, zoom=2.1, shift=(0.38, -0.30), bg=(25, 25, 24)):
    # Same renderer, but with a narrower field of view and an off-centre aim, so
    # the band crosses the frame and is cropped by the circle.
    global math
    src = open('ring_preview.py').read()
    return render_cam(model, finish, N, spin, zoom, shift, bg)

def render_cam(model, finish, N, spin, zoom, shift, bg):
    p = PROFILES[model]; poly, rin, t, w = polygon(p)
    domes = []
    cam = np.array([0, 0.9, 4.6]); fwd = -cam / np.linalg.norm(cam)
    right = np.cross(fwd, [0, 1, 0]); right /= np.linalg.norm(right); up = np.cross(right, fwd)
    f = zoom / math.tan(math.radians(30) / 2)
    ys, xs = np.mgrid[0:N, 0:N]; sx = (xs + .5) / N * 2 - 1 + shift[0]; sy = 1 - (ys + .5) / N * 2 + shift[1]
    D = (sx[..., None] * right + sy[..., None] * up + f * fwd).reshape(-1, 3); D /= np.linalg.norm(D, axis=1)[:, None]
    M = rot("y", spin) @ rot("x", -0.38); Mi = M.T
    O = (Mi @ cam)[None].repeat(len(D), 0); Do = D @ Mi.T
    bproj = -np.sum(O * Do, 1); cdist = np.sum(O * O, 1) - bproj ** 2
    alive = cdist < 1.06 ** 2
    tt = np.where(alive, bproj - np.sqrt(np.maximum(1.06 ** 2 - cdist, 0)), 0.0); hit = np.zeros(len(D), bool)
    for _ in range(70):
        idx = np.where(alive)[0]
        if len(idx) == 0: break
        P = O[idx] + Do[idx] * tt[idx, None]; d = scene_sdf(P, poly, domes)
        tt[idx] += d * 0.9; hit[idx[d < 4e-4]] = True; alive[idx[(d < 4e-4) | (tt[idx] > 8)]] = False
    img = np.tile(np.array(bg, np.float32) / 255, (len(D), 1)); hi = np.where(hit)[0]
    P = O[hi] + Do[hi] * tt[hi, None]; e = 1e-4
    n = np.stack([scene_sdf(P + np.array(v) * e, poly, domes) - scene_sdf(P - np.array(v) * e, poly, domes) for v in ([1,0,0],[0,1,0],[0,0,1])], 1)
    n /= np.linalg.norm(n, axis=1)[:, None]
    radial = P[:, :2] / np.maximum(np.linalg.norm(P[:, :2], axis=1)[:, None], 1e-6)
    inner = np.sum(n[:, :2] * radial, 1) < -0.3
    nw = n @ M.T; dw = D[hi]; refl = dw - 2 * np.sum(dw * nw, 1)[:, None] * nw
    hexv, metal, rough, coat = FINISHES[finish]
    base = srgb2lin([(hexv >> 16) & 255, (hexv >> 8) & 255, hexv & 255]); cosv = np.clip(-np.sum(dw * nw, 1), 0, 1)[:, None]
    def shade(base, metal, rough):
        F0 = 0.04 * (1 - metal) + base * metal; F = F0 + (1 - F0) * (1 - cosv) ** 5
        return (srgb2lin(env_lookup(refl, rough) * 255) * F + srgb2lin(env_lookup(nw, .9) * 255) * base * (1 - metal) * (1 - F)) * 1.2
    col = np.where(inner[:, None], shade(srgb2lin([202,202,202]), 1, .1), shade(base, metal, rough))
    img[hi] = lin2srgb(col)
    return Image.fromarray((img.reshape(N, N, 3) * 255).astype(np.uint8))

def avatar(model, finish, px=132, dark=True):
    bg = (30, 30, 29) if dark else (226, 223, 217)
    S = 360
    im = render_cam(model, finish, S, 0.45, 2.3, (-0.64, -0.74), bg)
    # Progressive edge blur: sharp in the middle, easing into a soft blur at the rim.
    blurred = im.filter(ImageFilter.GaussianBlur(S * 0.018))
    yy, xx = np.mgrid[0:S, 0:S]; r = np.hypot(xx - S / 2, yy - S / 2) / (S / 2)
    t = np.clip((r - 0.62) / 0.38, 0, 1); t = t * t * (3 - 2 * t)          # smoothstep
    im = Image.composite(blurred, im, Image.fromarray((t * 255).astype(np.uint8)))
    im = im.resize((px, px), Image.LANCZOS)
    mask = Image.new("L", (px * 4, px * 4), 0); ImageDraw.Draw(mask).ellipse([0, 0, px * 4 - 1, px * 4 - 1], fill=255)
    out = Image.new("RGBA", (px, px)); out.paste(im, (0, 0), mask.resize((px, px), Image.LANCZOS))
    rim = Image.new("RGBA", (px * 4, px * 4)); ImageDraw.Draw(rim).ellipse([2, 2, px * 4 - 3, px * 4 - 3], outline=(255, 255, 255, 40) if dark else (0, 0, 0, 26), width=6)
    out.alpha_composite(rim.resize((px, px), Image.LANCZOS))
    return out

def font(size, bold=False):
    for f in (["/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"] if bold else ["/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"]):
        try: return ImageFont.truetype(f, size)
        except OSError: pass
    return ImageFont.load_default()

def header(model, finish, dark=True, W=1179, H=330):
    bg = (15, 15, 15) if dark else (245, 243, 239); ink = (242, 241, 238) if dark else (22, 22, 21)
    sub = (170, 169, 166) if dark else (110, 109, 106)
    im = Image.new("RGBA", (W, H), bg); d = ImageDraw.Draw(im)
    d.text((60, 70), "Friday", font=font(102, True), fill=ink)
    d.text((62, 196), "November 27", font=font(46), fill=sub)
    av = avatar(model, finish, 132, dark); im.alpha_composite(av, (W - 60 - 132, 92))
    return im.convert("RGB")

rows = [header("ring5", "Silver", True), header("ring5", "Gold (R5)", True), header("ring4", "Stealth", False), header("ring5", "Rose", False)]
sheet = Image.new("RGB", (rows[0].width, sum(r.height for r in rows) + 12 * 3), (80, 80, 80)); y = 0
for r in rows: sheet.paste(r, (0, y)); y += r.height + 12
sheet.save("avatar_mock.png"); print("ok")
