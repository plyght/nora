"""Composes the README images from CI's simulator screenshots.

usage: python3 tools/readme/compose.py <screenshots-dir> <out-dir>

Writes hero.png (five dark screens in a row, rounded like the device, on a
near-black field) and light.png (the same in light mode), plus one image per
screen for the feature table.
"""
import sys, os
from PIL import Image, ImageDraw, ImageFilter

src, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)

def screen(name, width):
    im = Image.open(os.path.join(src, name)).convert('RGB')
    h = round(im.height * width / im.width)
    im = im.resize((width, h), Image.LANCZOS)
    mask = Image.new('L', (width * 4, h * 4), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, width * 4 - 1, h * 4 - 1), radius=int(width * 4 * 0.135), fill=255)
    mask = mask.resize((width, h), Image.LANCZOS)
    return im, mask

def row(names, prefix, bg, outname, width=380, gap=36, pad=72, lift=None):
    shots = [screen(f'{prefix}-{n}.png', width) for n in names]
    h = max(im.height for im, _ in shots)
    lift = lift or [0] * len(shots)
    W = pad * 2 + width * len(shots) + gap * (len(shots) - 1)
    H = pad * 2 + h + max(lift)
    canvas = Image.new('RGB', (W, H), bg)
    shadow = Image.new('L', (W, H), 0)
    for i, ((im, mask), dy) in enumerate(zip(shots, lift)):
        x = pad + i * (width + gap); y = pad + max(lift) - dy
        shadow.paste(mask, (x, y + 18))
    shadow = shadow.filter(ImageFilter.GaussianBlur(28))
    dark = Image.new('RGB', (W, H), (0, 0, 0))
    canvas = Image.composite(dark, canvas, shadow.point(lambda v: int(v * 0.55)))
    for i, ((im, mask), dy) in enumerate(zip(shots, lift)):
        x = pad + i * (width + gap); y = pad + max(lift) - dy
        canvas.paste(im, (x, y), mask)
    canvas.save(os.path.join(out, outname), optimize=True)
    print(outname, canvas.size)

main = ['2-today', '3-sleep', '4-activity', '6-live', '7-ring']
row(main, 'dark', (10, 10, 11), 'hero.png', lift=[0, 24, 48, 24, 0])
row(main, 'light', (242, 241, 238), 'light.png', lift=[0, 24, 48, 24, 0])

for n in ['2-today', '3-sleep', '4-activity', '5-trends', '6-live', '7-ring', '8-summary', '9-chat', '1-onboarding']:
    p = os.path.join(src, f'dark-{n}.png')
    if os.path.exists(p):
        im, mask = screen(f'dark-{n}.png', 600)
        tile = Image.new('RGBA', im.size, (0, 0, 0, 0)); tile.paste(im, (0, 0), mask)
        tile.save(os.path.join(out, f'{n.split("-", 1)[1]}.png'), optimize=True)
