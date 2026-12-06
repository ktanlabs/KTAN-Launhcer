#!/usr/bin/env python3
"""Build the Ktan Launcher icon and in-app brand mark from the source logo.

The source is `assets/brand/ktan-logo.jpg`: the mark on a pure black square.
App icons keep the black backdrop (iOS masks the corners); the in-app mark is
keyed to transparency so it sits on any launcher surface.

Run from the repository root:
    python3 scripts/make-brand-assets.py
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "assets" / "brand" / "ktan-logo.jpg"
ICON_DIR = ROOT / "ios" / "icons"
MARK = ROOT / "assets" / "brand" / "ktan-mark.png"

IOS_ICONS = {
    "AppIcon29x29@2x.png": 58,
    "AppIcon29x29@3x.png": 87,
    "AppIcon40x40@2x.png": 80,
    "AppIcon40x40@3x.png": 120,
    "AppIcon60x60@2x.png": 120,
    "AppIcon60x60@3x.png": 180,
    "AppIcon76x76@2x~ipad.png": 152,
    "AppIcon83.5x83.5@2x~ipad.png": 167,
    "AppIcon1024x1024.png": 1024,
}

# How much of the icon's width the mark spans. iOS' rounded mask eats the
# corners, so the mark stops short of the edge.
ICON_MARK_FRACTION = 0.78
# Black keying threshold for the transparent copy: below this the pixel is
# treated as backdrop.
KEY_FLOOR = 10


def content_box(image):
    """Bounding box of everything brighter than the black backdrop."""
    grey = image.convert("L")
    return grey.point(lambda value: 255 if value > KEY_FLOOR else 0).getbbox()


def square_crop(image):
    box = content_box(image) or (0, 0, image.width, image.height)
    side = max(box[2] - box[0], box[3] - box[1])
    cx = (box[0] + box[2]) // 2
    cy = (box[1] + box[3]) // 2
    half = side // 2 + 6
    left = max(0, cx - half)
    top = max(0, cy - half)
    right = min(image.width, left + 2 * half)
    bottom = min(image.height, top + 2 * half)
    return image.crop((left, top, right, bottom))


def make_icon(master, size):
    canvas = Image.new("RGB", (size, size), (0, 0, 0))
    inner = max(1, int(round(size * ICON_MARK_FRACTION)))
    mark = master.resize((inner, inner), Image.LANCZOS)
    offset = (size - inner) // 2
    canvas.paste(mark, (offset, offset))
    return canvas


def make_transparent(master):
    """Keep the gradient, drop the black backdrop: rgb scaled by coverage."""
    rgb = master.convert("RGB")
    pixels = rgb.load()
    alpha = Image.new("L", rgb.size, 0)
    alpha_pixels = alpha.load()
    for y in range(rgb.height):
        for x in range(rgb.width):
            r, g, b = pixels[x, y]
            peak = max(r, g, b)
            if peak <= KEY_FLOOR:
                continue
            a = min(255, int(peak * 1.04))
            scale = 255.0 / a
            pixels[x, y] = (
                min(255, int(r * scale)),
                min(255, int(g * scale)),
                min(255, int(b * scale)),
            )
            alpha_pixels[x, y] = a
    out = rgb.convert("RGBA")
    out.putalpha(alpha)
    return out


def main():
    if not SOURCE.exists():
        raise SystemExit(f"missing brand source: {SOURCE}")
    source = Image.open(SOURCE).convert("RGB")
    master = square_crop(source)

    ICON_DIR.mkdir(parents=True, exist_ok=True)
    for name, size in IOS_ICONS.items():
        make_icon(master, size).save(ICON_DIR / name, "PNG", optimize=True)
        print("icon", name)

    mark = make_transparent(master)
    mark = mark.resize((512, 512), Image.LANCZOS)
    mark.save(MARK, "PNG", optimize=True)
    mark.save(ICON_DIR / "BrandIcon.png", "PNG", optimize=True)
    print("mark", MARK.relative_to(ROOT))


if __name__ == "__main__":
    main()
