#!/bin/bash
# Clone/pin upstream Horizon and overlay the iOS port crate, its four data
# crates, and the patch that adds them.
#
# Inputs:
#   HORIZON_DIR  upstream checkout (default: sibling ../horizon)
set -euxo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HORIZON_DIR="${HORIZON_DIR:-$ROOT/../horizon}"
PIN="69ab572dbd1bf2f2924a424f791014e09d9d0b50"

ARCHIVE_PARTS="$ROOT/vendor/horizon-69ab572.tar.gz"
fresh=false
if [ ! -d "$HORIZON_DIR/crates/horizon-core" ]; then
    fresh=true
    rm -rf "$HORIZON_DIR"
    mkdir -p "$HORIZON_DIR"
    cat "$ARCHIVE_PARTS".?? | tar -xzf - -C "$HORIZON_DIR"
fi

# Stop Git discovery at the parent so vendor trees inside this checkout are
# patched relative to Horizon even when they do not have their own .git.
HORIZON_DIR="$(cd "$HORIZON_DIR" && pwd -P)"
apply_horizon_patch() {
    (cd "$HORIZON_DIR" && GIT_CEILING_DIRECTORIES="$(dirname "$HORIZON_DIR")" git apply "$@")
}

# The port crate plus the four crates it depends on.
rm -rf "$HORIZON_DIR/crates/horizon-ios"
cp -R "$ROOT/port/horizon-ios" "$HORIZON_DIR/crates/horizon-ios"

for crate in hzr-pack hzr-fetch hzr-device hzr-download hzr-bytecode hzr-export \
    hzr-export-behaviour hzr-export-blocks hzr-export-commands hzr-export-creative \
    hzr-export-entity hzr-export-gameplay hzr-export-items hzr-export-mob \
    hzr-export-models hzr-export-registries hzr-export-render hzr-export-shapes \
    hzr-export-structure hzr-export-world; do
    rm -rf "$HORIZON_DIR/crates/$crate"
    cp -R "$ROOT/port/$crate" "$HORIZON_DIR/crates/$crate"
done

# The patched winit carries the UIScene adoption and the late-start path that
# lets the launcher call UIApplicationMain first and start the engine on tap.
rm -rf "$HORIZON_DIR/third_party/winit"
cp -R "$ROOT/port/winit" "$HORIZON_DIR/third_party/winit"

python3 - "$HORIZON_DIR" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
members = ["horizon-ios", "hzr-pack", "hzr-fetch", "hzr-device", "hzr-download",
           "hzr-bytecode", "hzr-export", "hzr-export-behaviour", "hzr-export-blocks",
           "hzr-export-commands", "hzr-export-creative", "hzr-export-entity",
           "hzr-export-gameplay", "hzr-export-items", "hzr-export-mob",
           "hzr-export-models", "hzr-export-registries", "hzr-export-render",
           "hzr-export-shapes", "hzr-export-structure", "hzr-export-world"]

# Each crate ships with a standalone `[workspace]` so it can be tested on its
# own; inside Horizon it has to join the parent workspace instead.
for crate in members:
    manifest = root / "crates" / crate / "Cargo.toml"
    lines = manifest.read_text().splitlines()
    kept = [line for line in lines if line.strip() != "[workspace]"]
    manifest.write_text("\n".join(kept).rstrip() + "\n")

workspace = root / "Cargo.toml"
text = workspace.read_text()
for crate in members:
    marker = f'"crates/{crate}"'
    if marker not in text:
        text = text.replace("members = [", "members = [\n    " + marker + ",", 1)
if "[patch.crates-io]" not in text:
    text = text.rstrip() + '\n\n[patch.crates-io]\nwinit = { path = "third_party/winit" }\n'
elif 'winit = { path = "third_party/winit" }' not in text:
    text = text.replace(
        "[patch.crates-io]",
        '[patch.crates-io]\nwinit = { path = "third_party/winit" }',
        1,
    )
workspace.write_text(text)
PY

# Apply overlays in dependency order and remove them in reverse before
# checking ios-all.patch. Restore any removed overlay if preparation fails.
touch_patches=(
    mod-api-touch-input
    pixel-touch-controls
    touchpad-layout
    touchpad-hardware-mode
    touchpad-opacity
    touchpad-menu
    touchpad-scene-opacity
    touchpad-input-mode
    touchpad-sensitivity
    touchpad-sprint
    touchpad-esc-art
    touchpad-chat-scene
    touchpad-attack-indicator
    touchpad-sneak
    wasm-memory
    wasm-reservation
    ios-frame-generation
    ios-title-touch
    ios-input-audit
    ios-controller
    ios-gamepad-touch-visibility
    ios-yggdrasil
    ios-touch-routing
    ios-touch-walk-persist
    ios-inventory-close
    touch-gestures-ime
    touchpad-menu-hold
)
removed_touch_patches=()
restore_touch_overlay() {
    for index in "${!touch_patches[@]}"; do
        if [ "${removed_touch_patches[index]:-false}" = true ]; then
            apply_horizon_patch "$ROOT/patches/${touch_patches[index]}.patch"
        fi
    done
}
trap restore_touch_overlay EXIT

if [ "$fresh" = false ]; then
    for ((index = ${#touch_patches[@]} - 1; index >= 0; index--)); do
        patch_path="$ROOT/patches/${touch_patches[index]}.patch"
        if apply_horizon_patch --reverse --check "$patch_path" 2>/dev/null; then
            apply_horizon_patch --reverse "$patch_path"
            removed_touch_patches[index]=true
        fi
    done
fi

if apply_horizon_patch --check "$ROOT/patches/ios-all.patch"; then
    apply_horizon_patch "$ROOT/patches/ios-all.patch"
elif apply_horizon_patch --reverse --check "$ROOT/patches/ios-all.patch"; then
    echo "iOS patch already applied"
else
    echo "iOS patch does not apply to $PIN" >&2
    exit 1
fi

# Every engine line also reaches stderr on iOS, which the shell redirects to
# Documents/engine.log: an unbuffered file that survives a kill the log writer
# never flushed. Without it a startup that dies leaves four lines and no clue.
if apply_horizon_patch --check "$ROOT/patches/ios-stderr-log.patch"; then
    apply_horizon_patch "$ROOT/patches/ios-stderr-log.patch"
elif apply_horizon_patch --reverse --check "$ROOT/patches/ios-stderr-log.patch"; then
    echo "ios-stderr-log already applied"
else
    echo "ios-stderr-log does not apply to $PIN" >&2
    exit 1
fi

# The shell can move the main thread onto a 136 MiB stack, but the thread's
# registered stack size cannot change. The guest-entry check must accept the
# installed stack or the engine refuses every wasm call on such a host.
if apply_horizon_patch --check "$ROOT/patches/ios-guest-stack.patch"; then
    apply_horizon_patch "$ROOT/patches/ios-guest-stack.patch"
elif apply_horizon_patch --reverse --check "$ROOT/patches/ios-guest-stack.patch"; then
    echo "ios-guest-stack already applied"
else
    echo "ios-guest-stack does not apply to $PIN" >&2
    exit 1
fi

for index in "${!touch_patches[@]}"; do
    patch="${touch_patches[index]}"
    if apply_horizon_patch --check "$ROOT/patches/$patch.patch"; then
        apply_horizon_patch "$ROOT/patches/$patch.patch"
    elif apply_horizon_patch --reverse --check "$ROOT/patches/$patch.patch"; then
        echo "$patch already applied"
    else
        echo "patch $patch does not apply to $PIN" >&2
        exit 1
    fi
    removed_touch_patches[index]=false
done

# The experimental touch sprites are embedded by the renderer at build time.
mkdir -p "$HORIZON_DIR/crates/horizon-client-render/src/touch/assets"
cp -R "$ROOT/assets/bedrock-touch/." "$HORIZON_DIR/crates/horizon-client-render/src/touch/assets/"

echo "prepared $HORIZON_DIR at $PIN"
