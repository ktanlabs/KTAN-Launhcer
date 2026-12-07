#!/usr/bin/env python3
"""Build the Ktan Launcher icon and in-app brand mark from the source logo.

The source is `assets/brand/logo-pixel-2026.png`: the pixel-art mark on a pure
black square (the 2026 replacement for the flat-gradient `ktan-logo.jpg`).
App icons keep the black backdrop (iOS masks the corners); the in-app mark is
keyed to transparency so it sits on any launcher surface.

Everything is centred on the mark's optical centre (its alpha-weighted middle),
not on the bounding box: the mark is a stack of chevrons whose mass sits right
of and below the box's middle, so a box-centred copy reads off-centre on the
splash, the sidebar and the home card.

Run from the repository root:
    python3 scripts/make-brand-assets.py
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "assets" / "brand" / "logo-pixel-2026.png"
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
ICON_MARK_FRACTION = 0.74
# Transparent margin the in-app mark keeps on every side of its canvas, so a
# rounded card or a shadow never clips it.
MARK_MARGIN = 0.06
# Black keying threshold for the transparent copy: below this the pixel is
# treated as backdrop.
KEY_FLOOR = 10


def content_box(image):
    """Bounding box of everything brighter than the black backdrop."""
    grey = image.convert("L")
    return grey.point(lambda value: 255 if value > KEY_FLOOR else 0).getbbox()


def cropped_source(image):
    box = content_box(image) or (0, 0, image.width, image.height)
    pad = 6
    return image.crop((
        max(0, box[0] - pad),
        max(0, box[1] - pad),
        min(image.width, box[2] + pad),
        min(image.height, box[3] + pad),
    ))


def weighted_centre(mask, box):
    """Centre of gravity of a single-channel mask, in full-image pixels."""
    crop = mask.crop(box)
    pixels = crop.load()
    total = 0.0
    sum_x = 0.0
    sum_y = 0.0
    for y in range(crop.height):
        for x in range(crop.width):
            weight = pixels[x, y]
            if weight <= KEY_FLOOR:
                continue
            total += weight
            sum_x += weight * x
            sum_y += weight * y
    if total <= 0.0:
        return (box[0] + box[2]) / 2.0, (box[1] + box[3]) / 2.0
    return box[0] + sum_x / total, box[1] + sum_y / total


def keyed(master):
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


def optical_mark(master, size, margin):
    """The mark on a square canvas with its optical centre in the middle.

    The mark is scaled so that its furthest point from that centre is `size *
    (1 - 2 * margin) / 2` away, and the centre is then placed at the canvas
    middle: equal room on every side, and the weight of the shape where the eye
    expects it.
    """
    rgba = keyed(master)
    alpha = rgba.split()[3]
    box = alpha.getbbox() or (0, 0, rgba.width, rgba.height)
    cx, cy = weighted_centre(alpha, box)
    radius = max(cx - box[0], box[2] - cx, cy - box[1], box[3] - cy)
    if radius <= 0.0:
        radius = max(box[2] - box[0], box[3] - box[1]) / 2.0
    scale = (size * (1.0 - 2.0 * margin)) / (2.0 * radius)
    crop = rgba.crop(box)
    scaled = crop.resize(
        (max(1, int(round(crop.width * scale))), max(1, int(round(crop.height * scale)))),
        Image.LANCZOS,
    )
    left = int(round(size / 2.0 - (cx - box[0]) * scale))
    top = int(round(size / 2.0 - (cy - box[1]) * scale))
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    canvas.paste(scaled, (left, top), scaled)
    return canvas


def make_icon(master, size):
    canvas = Image.new("RGB", (size, size), (0, 0, 0))
    mark = optical_mark(master, size, (1.0 - ICON_MARK_FRACTION) / 2.0)
    canvas.paste(mark, (0, 0), mark)
    return canvas


def main():
    if not SOURCE.exists():
        raise SystemExit(f"missing brand source: {SOURCE}")
    master = cropped_source(Image.open(SOURCE).convert("RGB"))

    ICON_DIR.mkdir(parents=True, exist_ok=True)
    for name, size in IOS_ICONS.items():
        make_icon(master, size).save(ICON_DIR / name, "PNG", optimize=True)
        print("icon", name)

    mark = optical_mark(master, 512, MARK_MARGIN)
    mark.save(MARK, "PNG", optimize=True)
    mark.save(ICON_DIR / "BrandIcon.png", "PNG", optimize=True)
    print("mark", MARK.relative_to(ROOT))

    # Report the offset that used to be visible rather than assume it is gone.
    alpha = mark.split()[3]
    box = alpha.getbbox() or (0, 0, mark.width, mark.height)
    cx, cy = weighted_centre(alpha, box)
    print("mark optical offset from centre: x=%+.1f y=%+.1f px (512 canvas)"
          % (cx - (mark.width - 1) / 2.0, cy - (mark.height - 1) / 2.0))


if __name__ == "__main__":
    main()
