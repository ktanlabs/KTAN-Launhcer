#!/bin/bash
# Build the full Horizon iOS shell or engine app.
#
# The standalone legacy launcher UI is built by ios/build-launcher.sh.
# This script builds the complete launcher or a custom engine-linked entrypoint.
#
# Inputs:
#   HORIZON_DIR       checkout of horizon-rust/horizon with horizon-ios added
#   CARGO_TARGET_DIR  cargo target directory (default: $HORIZON_DIR/target)
#   APP_NAME          app/executable name (default: KtanLauncher)
#   MAIN_SOURCE       Objective-C entry source (default: $ROOT/ios/main_l1.m)
#   BUNDLE_ID         CFBundleIdentifier (default: dev.ktanlabs.ktanlauncher)
#   DISPLAY_NAME      Home-screen name (default: Ktan Launcher)
#   CODESIGN_IDENTITY Apple identity to sign with ("Apple Distribution: ...").
#                     Unset keeps the ad-hoc signature that Sideloadly, AltStore
#                     and LiveContainer re-sign themselves.
#   PROVISIONING_PROFILE  .mobileprovision to embed when signing for a device
#   ENTITLEMENTS      .plist of entitlements for that signature (optional)
#   IPA_NAME          output IPA name (default: ${APP_NAME}-dev-unsigned.ipa)
#   BUILD_DIR         app build directory (default: $ROOT/build)
#   DIST_DIR          IPA output directory (default: $ROOT/dist)
#   BUILD_NUMBER      CFBundleVersion (default: UTC timestamp)
#   SDK_NAME          iphoneos (default) or iphonesimulator
#   ARCH              arm64 (default), or x86_64 for the simulator
#   IPHONEOS_DEPLOYMENT_TARGET  minimum OS version (default: 15.0)
#   SHIP_BUNDLE       ship.hzr3 to place in the app for first-run assembly
#                     (default: $ROOT/ship.hzr3 when present)
#   WASM_STD          horizon-wasm-std.wasm placed beside the executable
#                     (optional legacy member, in addition to WASM_STD_DIR)
#   WASM_STD_DIR      manifested members (default: $ROOT/ios/wasm-std)
set -euxo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HORIZON_DIR="${HORIZON_DIR:-/tmp/horizon}"
TARGET_DIR="${CARGO_TARGET_DIR:-$HORIZON_DIR/target}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
PROFILE="${PROFILE:-release}"
APP_NAME="${APP_NAME:-KtanLauncher}"
MAIN_SOURCE="${MAIN_SOURCE:-$ROOT/ios/main_l1.m}"
BUNDLE_ID="${BUNDLE_ID:-dev.ktanlabs.ktanlauncher}"
DISPLAY_NAME="${DISPLAY_NAME:-Ktan Launcher}"
IPA_NAME="${IPA_NAME:-${APP_NAME}-dev-unsigned.ipa}"
SHIP_BUNDLE="${SHIP_BUNDLE-}"
INFO_PLIST="${INFO_PLIST:-$ROOT/ios/Info.plist}"
RESOURCE_DIR="${RESOURCE_DIR:-}"
ICON_DIR="${ICON_DIR:-$ROOT/ios/icons}"
OUT="${BUILD_DIR:-$ROOT/build}"
APP="$OUT/$APP_NAME.app"
DIST="${DIST_DIR:-$ROOT/dist}"
WASM_STD_DIR="${WASM_STD_DIR-$ROOT/ios/wasm-std}"
STD_ARGS=()
if [ -n "${WASM_STD:-}" ]; then
    STD_ARGS+=(--legacy "$WASM_STD")
fi
# Reject missing or corrupt inputs before compilation or deleting old outputs.
python3 "$ROOT/scripts/wasm-std.py" "$WASM_STD_DIR" ${STD_ARGS[@]+"${STD_ARGS[@]}"}

source "$ROOT/scripts/ios-swift-support.sh"
nclr_configure_ios_toolchain
test -f "$MAIN_SOURCE"
if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    bash "$ROOT/scripts/check-launcher-source.sh" "$MAIN_SOURCE"
fi

STATIC_LIB="$TARGET_DIR/$RUST_TARGET/$PROFILE/libhorizon_ios.a"
test -f "$STATIC_LIB"
HORIZON_DIR="$HORIZON_DIR" CARGO_TARGET_DIR="$TARGET_DIR" \
    bash "$ROOT/scripts/verify-wasm-std.sh" "$WASM_STD_DIR" ${STD_ARGS[@]+"${STD_ARGS[@]}"}

rm -rf "$OUT" "$DIST"
mkdir -p "$APP" "$DIST"

nclr_compile_ios_sources "$MAIN_SOURCE" "$OUT/Objects"

"${IOS_LINKER[@]}" \
    -Xlinker -stack_size -Xlinker 0xA000000 \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -framework UIKit \
    -framework Foundation \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework CoreImage \
    -framework Metal \
    -framework QuartzCore \
    -framework Security \
    -framework AuthenticationServices \
    -framework SafariServices \
    -framework IOKit \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework AVFoundation \
    -framework SceneKit \
    -framework CoreMotion \
    -framework GameController \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    "${IOS_OBJECTS[@]}" \
    "$STATIC_LIB" \
    -o "$APP/$APP_NAME"

if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    xcrun nm -m -U "$APP/$APP_NAME" > "$OUT/launcher-symbols.txt"
    grep -Fq 'downloadSourceChanged:' "$OUT/launcher-symbols.txt"
    grep -Fq -- '-[NCLRResourceDownloader fetchResource:' "$OUT/launcher-symbols.txt"
    if grep -Fq 'NCLRCommunityRequest' "$MAIN_SOURCE"; then
        grep -Fq -- '-[NCLRAccountController handleWardrobeAction:values:]' "$OUT/launcher-symbols.txt"
        grep -Fq -- '-[NCLRAccountController createOfflineAccount]' "$OUT/launcher-symbols.txt"
        grep -Fq -- '-[NCLRAccountController showSettingsForAccount:' "$OUT/launcher-symbols.txt"
        grep -Fq 'NCLRAccountWardrobeController' "$OUT/launcher-symbols.txt"
        grep -Fq 'NCLRAccountSheetController' "$OUT/launcher-symbols.txt"
        cp "$ROOT/ios/icons/NCLRDefaultSteve.png" "$APP/NCLRDefaultSteve.png"
        grep -Fq -- '-[NCLRAccountController authenticateCommunity:' "$OUT/launcher-symbols.txt"
        LC_ALL=C strings -a "$APP/$APP_NAME" > "$OUT/launcher-strings.txt"
        grep -Fq 'account-settings.json' "$OUT/launcher-strings.txt"
        grep -Fq '/sessionserver/session/minecraft/join' "$OUT/launcher-strings.txt"
    fi
fi

cp "$INFO_PLIST" "$APP/Info.plist"
nclr_stage_touchpad_resources "$MAIN_SOURCE" "$APP"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $APP_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :MinimumOSVersion $IPHONEOS_DEPLOYMENT_TARGET" "$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleSupportedPlatforms:0 $BUNDLE_PLATFORM" "$APP/Info.plist"

# The engine app looks for a prepared resource tree in its bundle. It stays
# empty in the development package: Mojang assets are never bundled.
mkdir -p "$APP/horizon-client/26.3"

if [ -n "${RESOURCE_DIR:-}" ]; then
    test -f "$RESOURCE_DIR/horizon-resources.json"
    cp -R "$RESOURCE_DIR/"* "$APP/horizon-client/26.3/"
fi

# Compile the native Icon Composer app icon before signing.
bash "$ROOT/ios/compile-app-icon.sh" "$APP" "$OUT" "$ICON_DIR"

# The shipped table bundle sits at the app root, where the shell looks it up by
# name (pathForResource:@"ship" ofType:@"hzr3"). With it, a first run needs no
# computer: the app downloads its own copy from Mojang and assembles around it.
# Leave SHIP_BUNDLE unset for a build that carries no derived data at all.
if [ -n "${SHIP_BUNDLE:-}" ]; then
    test -f "$SHIP_BUNDLE"
    cp "$SHIP_BUNDLE" "$APP/ship.hzr3"
    ls -lh "$APP/ship.hzr3"
fi

# Stage the verified inventory before signing the app resources.
python3 "$ROOT/scripts/wasm-std.py" "$WASM_STD_DIR" ${STD_ARGS[@]+"${STD_ARGS[@]}"} \
    --stage "$APP" --engine "$STATIC_LIB" --root "$ROOT"

if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    nclr_embed_swift_runtime "$APP" "$APP_NAME"
fi

# Ad-hoc by default: the IPA stays re-signable by Sideloadly/AltStore and by
# LiveContainer, which installs guest apps unsigned. Setting CODESIGN_IDENTITY
# produces a build signed for a registered device instead.
SIGN_ARGS=()
if [ -n "${ENTITLEMENTS:-}" ]; then
    test -f "$ENTITLEMENTS"
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
fi
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    if [ -n "${PROVISIONING_PROFILE:-}" ]; then
        test -f "$PROVISIONING_PROFILE"
        cp "$PROVISIONING_PROFILE" "$APP/embedded.mobileprovision"
    fi
    codesign --force --timestamp=none --sign "$CODESIGN_IDENTITY" \
        ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} "$APP/$APP_NAME"
    codesign --force --timestamp=none --sign "$CODESIGN_IDENTITY" \
        ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} "$APP"
else
    codesign --force --sign - --timestamp=none "$APP/$APP_NAME"
    codesign --force --sign - --timestamp=none "$APP"
fi

mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
IPA_CANDIDATE="$DIST/.${IPA_NAME%.ipa}.unverified.ipa"
trap 'rm -f "$IPA_CANDIDATE" "${IPA_CANDIDATE%.ipa}.manifest.json"' EXIT
(cd "$OUT" && zip -qry "$IPA_CANDIDATE" Payload)

# Publish the requested filename only after the final archive passes.
if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    WASM_STD_DIR="$WASM_STD_DIR" HORIZON_DIR="$HORIZON_DIR" CARGO_TARGET_DIR="$TARGET_DIR" \
        SDK_NAME="$SDK_NAME" ARCH="$ARCH" \
        bash "$ROOT/scripts/verify-launcher-ipa.sh" "$IPA_CANDIDATE" "$MAIN_SOURCE"
else
    WASM_STD_DIR="$WASM_STD_DIR" HORIZON_DIR="$HORIZON_DIR" CARGO_TARGET_DIR="$TARGET_DIR" \
        python3 "$ROOT/scripts/verify-wasm-ipa.py" "$IPA_CANDIDATE"
fi
mv "$IPA_CANDIDATE" "$DIST/$IPA_NAME"
python3 - "$DIST/${IPA_NAME%.ipa}.manifest.json" "${IPA_CANDIDATE%.ipa}.manifest.json" "$IPA_NAME" <<'PY_MANIFEST'
import json, sys
from pathlib import Path
output, candidate, name = sys.argv[1:]
manifest = json.loads(Path(candidate).read_text())
manifest["ipa"] = name
Path(output).write_text(json.dumps(manifest, indent=2) + "\n")
Path(candidate).unlink()
PY_MANIFEST

echo "--- artifact ---"
echo "entrypoint: $MAIN_SOURCE"
ls -lh "$DIST/$IPA_NAME"
shasum -a 256 "$DIST/$IPA_NAME"
echo "--- app ---"
file "$APP/$APP_NAME"
plutil -p "$APP/Info.plist" | sed -n '1,40p'
unzip -l "$DIST/$IPA_NAME" | sed -n '1,30p'
