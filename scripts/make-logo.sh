#!/usr/bin/env bash
# Builds every raster the logo needs from the vector masters in assets/logo:
#
#   AppIcon.icns  the app icon, every size macOS asks for
#   mark.png      the mark alone, transparent, for placing on any surface
#   banner.png    the README header, mark over nardo with the wordmark
#
# All three are committed, so nobody needs to run this to build the app. It exists so
# they can be regenerated when the masters change.
#
# Needs Pillow: python3 -m pip install pillow
set -euo pipefail

cd "$(dirname "$0")/.."

LOGO="assets/logo"
FONTS="SlothieSmooth Design System/fonts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v iconutil >/dev/null || { echo "iconutil is missing (Xcode command line tools)"; exit 1; }
python3 -c "import PIL" 2>/dev/null || {
    echo "Pillow is needed for the alpha work: python3 -m pip install pillow"
    exit 1
}

# ---------------------------------------------------------------- the icon

qlmanage -t -s 1024 -o "$WORK" "$LOGO/field.svg"       >/dev/null 2>&1
qlmanage -t -s 1024 -o "$WORK" "$LOGO/field-small.svg" >/dev/null 2>&1
mv "$WORK/field.svg.png" "$WORK/full.png"
mv "$WORK/field-small.svg.png" "$WORK/small.png"

# qlmanage renders SVG onto opaque white, which would put a white frame around the tile
# at every size. The tile's own rounded rect is the alpha the icon should have.
python3 - "$WORK" <<'PY'
import sys
from PIL import Image, ImageDraw

work = sys.argv[1]
SS = 4                      # supersampled so the tile edge antialiases like the art does
BOX = (100, 100, 924, 924)  # Apple's 824pt square, centred on a 1024pt canvas
RADIUS = 185.4

for name in ("full.png", "small.png"):
    path = f"{work}/{name}"
    im = Image.open(path).convert("RGBA")
    mask = Image.new("L", (im.width * SS, im.height * SS), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        [BOX[0] * SS, BOX[1] * SS, BOX[2] * SS - 1, BOX[3] * SS - 1],
        radius=RADIUS * SS, fill=255)
    im.putalpha(mask.resize(im.size, Image.LANCZOS))
    im.save(path)
PY

ISET="$WORK/AppIcon.iconset"
mkdir -p "$ISET"

# Apple asks for simplified art at 16 and 32pt: the faint outer arc pair is mush there.
sips -z 16 16   "$WORK/small.png" --out "$ISET/icon_16x16.png"      >/dev/null
sips -z 32 32   "$WORK/small.png" --out "$ISET/icon_16x16@2x.png"   >/dev/null
sips -z 32 32   "$WORK/small.png" --out "$ISET/icon_32x32.png"      >/dev/null
sips -z 64 64   "$WORK/full.png"  --out "$ISET/icon_32x32@2x.png"   >/dev/null
sips -z 128 128 "$WORK/full.png"  --out "$ISET/icon_128x128.png"    >/dev/null
sips -z 256 256 "$WORK/full.png"  --out "$ISET/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$WORK/full.png"  --out "$ISET/icon_256x256.png"    >/dev/null
sips -z 512 512 "$WORK/full.png"  --out "$ISET/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$WORK/full.png"  --out "$ISET/icon_512x512.png"    >/dev/null
cp "$WORK/full.png" "$ISET/icon_512x512@2x.png"

iconutil -c icns "$ISET" -o "$LOGO/AppIcon.icns"

# ------------------------------------------------- the mark, and the banner

# The tile trick above cannot help here: the mark has no tile, and every antialiased edge
# has already been blended into white. So render the art twice, over white and over
# black, and solve for the alpha it actually has.
python3 - "$WORK" "$LOGO" <<'PY'
import pathlib, sys
work, logo = sys.argv[1], sys.argv[2]
src = pathlib.Path(f"{logo}/field-mark.svg").read_text()
head, rest = src.split(">", 1)
for name, colour in (("on-white", "#ffffff"), ("on-black", "#000000")):
    pathlib.Path(f"{work}/{name}.svg").write_text(
        f'{head}><rect x="100" y="100" width="824" height="824" fill="{colour}"/>{rest}')
PY

qlmanage -t -s 1024 -o "$WORK" "$WORK/on-white.svg" >/dev/null 2>&1
qlmanage -t -s 1024 -o "$WORK" "$WORK/on-black.svg" >/dev/null 2>&1

python3 - "$WORK" "$LOGO" "$FONTS" <<'PY'
import sys
from PIL import Image, ImageDraw, ImageFont

work, logo, fonts = sys.argv[1], sys.argv[2], sys.argv[3]

#   onWhite = fg*a + 255*(1-a)      onBlack = fg*a
# so a = 1 - (onWhite - onBlack)/255 and fg = onBlack/a. Exact, and a luminance key can
# never match it: once an edge is blended into white the original colour is gone.
w = Image.open(f"{work}/on-white.svg.png").convert("RGB")
b = Image.open(f"{work}/on-black.svg.png").convert("RGB")
mark = Image.new("RGBA", w.size)
wp, bp, mp = w.load(), b.load(), mark.load()
for y in range(w.height):
    for x in range(w.width):
        wr, wg, wb = wp[x, y]
        br, bg, bb = bp[x, y]
        a = 255 - max(wr - br, wg - bg, wb - bb)
        if a <= 0:
            mp[x, y] = (0, 0, 0, 0)
        else:
            k = 255 / a
            mp[x, y] = (min(255, int(br*k)), min(255, int(bg*k)), min(255, int(bb*k)), a)
mark.save(f"{logo}/mark.png")

NARDO, SAGE, MUTED = (30, 32, 32), "#BFDCC9", "#8E9A92"
W, H = 2400, 1260          # 1200x630 at 2x, the size GitHub uses for a social preview
canvas = Image.new("RGBA", (W, H), NARDO + (255,))
draw = ImageDraw.Draw(canvas)

size = 470
canvas.alpha_composite(mark.resize((size, size), Image.LANCZOS), ((W - size) // 2, 250))

title = ImageFont.truetype(f"{fonts}/JetBrainsMono-Bold.ttf", 132)
sub = ImageFont.truetype(f"{fonts}/JetBrainsMono-Regular.ttf", 54)

def centre(text, font, y, fill):
    width = draw.textbbox((0, 0), text, font=font)[2]
    draw.text(((W - width) // 2, y), text, font=font, fill=fill)

centre("xm5-head-tracking", title, 810, SAGE)
centre("head-tracked spatial audio for the WF-1000XM5", sub, 990, MUTED)
canvas.convert("RGB").save(f"{logo}/banner.png", optimize=True)
PY

echo "built $LOGO/AppIcon.icns, $LOGO/mark.png, $LOGO/banner.png"
