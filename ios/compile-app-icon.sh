#!/bin/bash
# Install the Ktan Launcher icon set.
#
# The PNG renditions are generated from the brand logo by
# `scripts/make-brand-assets.py`; copying them keeps the icon identical on any
# build host and does not depend on Icon Composer's macOS-only actool.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$1"
OUT="$2"
ICON_DIR="${3:-$ROOT/ios/icons}"

test -n "$APP"
test -d "$APP"
test -f "$ICON_DIR/AppIcon1024x1024.png"
test -f "$ICON_DIR/BrandIcon.png"

ICONS=(
    AppIcon29x29@2x.png
    AppIcon29x29@3x.png
    AppIcon40x40@2x.png
    AppIcon40x40@3x.png
    AppIcon60x60@2x.png
    AppIcon60x60@3x.png
    AppIcon76x76@2x~ipad.png
    AppIcon83.5x83.5@2x~ipad.png
)
for icon in "${ICONS[@]}"; do
    test -f "$ICON_DIR/$icon"
    cp "$ICON_DIR/$icon" "$APP/"
done

# The in-app brand mark (transparent) the sidebar, hero and splash draw.
cp "$ICON_DIR/BrandIcon.png" "$APP/"

# CFBundleIconName points at an asset catalog; there is none here, so the loose
# PNG set is declared instead. Leaving the key in drops the files on iOS 15+.
python3 - "$APP/Info.plist" <<'PY'
import plistlib
import sys
from pathlib import Path

path = Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
for key in (
    "CFBundleIconFile",
    "CFBundleIconFiles",
    "CFBundleIconName",
    "CFBundleIcons",
    "CFBundleIcons~ipad",
):
    info.pop(key, None)
files = ["AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5", "AppIcon40x40", "AppIcon29x29"]
info["CFBundleIconFiles"] = files
info["CFBundleIcons"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": files}}
path.write_bytes(plistlib.dumps(info, sort_keys=False))
PY

if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$APP/Info.plist"
fi
echo "Installed Ktan Launcher icons: $APP"
ls -1 "$APP" | grep -c '^AppIcon'
