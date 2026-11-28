# Writes one .appiconset per finish into the iOS asset catalog: the render for the
# default and dark appearances, plus a grayscale variant for iOS's tinted mode.
import json, os, sys
from PIL import Image, ImageOps
OUT = sys.argv[1] if len(sys.argv) > 1 else 'out'
CAT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../ios/Nora/Assets.xcassets')
finishes = ['silver','black','titanium','stealth','gold','roseGold','ceramicWhite','ceramicNavy','ceramicTeal','ceramicPink']
for f in [x for x in finishes if os.path.exists(f'{OUT}/{x}.png')]:
    name = 'AppIcon' if f == 'silver' else f'AppIcon-{f}'
    d = f'{CAT}/{name}.appiconset'
    os.makedirs(d, exist_ok=True)
    for old in os.listdir(d): os.remove(f'{d}/{old}')
    im = Image.open(f'{OUT}/{f}.png').convert('RGB').resize((1024, 1024), Image.LANCZOS)
    im.save(f'{d}/icon.png', optimize=True)
    # Tinted: luminance only, black background (iOS applies the tint).
    g = ImageOps.autocontrast(ImageOps.grayscale(im), cutoff=0.5)
    g.save(f'{d}/icon-tinted.png', optimize=True)
    img = lambda fn, app=None: dict(filename=fn, idiom='universal', platform='ios', size='1024x1024', **({'appearances': [{'appearance': 'luminosity', 'value': app}]} if app else {}))
    json.dump({'images': [img('icon.png'), img('icon.png', 'dark'), img('icon-tinted.png', 'tinted')],
               'info': {'author': 'xcode', 'version': 1}}, open(f'{d}/Contents.json', 'w'))
    print(name)
