#!/usr/bin/env bash
# Compiles assets/logo/*.svg into assets/logo/AppIcon.icns.
#
# The .icns is committed, so nobody needs to run this to build the app. It exists so the
# icon can be regenerated from the vector masters when they change.
#
# Needs Pillow for one step: `python3 -m pip install pillow`.
set -euo pipefail

cd "$(dirname "$0")/.."

LOGO="assets/logo"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v iconutil >/dev/null || { echo "iconutil is missing (Xcode command line tools)"; exit 1; }
python3 -c "import PIL" 2>/dev/null || {
    echo "Pillow is needed to cut the icon's transparency: python3 -m pip install pillow"
    exit 1
}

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
echo "built $LOGO/AppIcon.icns"
