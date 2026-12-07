#!/bin/bash
# Verify the complete launcher's source and optionally compile its UI objects.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPILE=0
if [ "${1:-}" = --compile ]; then
    COMPILE=1
    shift
fi
MAIN_SOURCE="${1:-$ROOT/ios/main_l1.m}"
if [ "$#" -gt 1 ]; then
    echo 'usage: check-launcher-source.sh [--compile] [source]' >&2
    exit 1
fi
source "$ROOT/scripts/ios-swift-support.sh"

test -f "$MAIN_SOURCE"

# The greps below cannot see structure. A method written after an @end (or a
# method missing from its class) is reported by clang as "missing context for
# method declaration", which only shows up on the macOS build. Catch it here by
# tracking Objective-C blocks instead.
awk '
    /^[[:space:]]*@(interface|implementation|protocol)[[:space:]]/ { depth = 1; next }
    /^[[:space:]]*@end[[:space:]]*$/ { depth = 0; next }
    depth == 0 && /^[-+][[:space:]]*\(/ {
        printf "%s:%d: method outside an Objective-C block: %s\n", FILENAME, NR, $0
        bad = 1
    }
    END { exit bad ? 1 : 0 }
' "$MAIN_SOURCE"

grep -q 'initWithConcurrency:concurrency' "$MAIN_SOURCE"
grep -q 'downloadConcurrencyChanged:' "$MAIN_SOURCE"
grep -q 'downloadSourceChanged:' "$MAIN_SOURCE"
grep -q 'languageChanged:' "$MAIN_SOURCE"
grep -q 'NCLRLanguageDidChangeNotification' "$MAIN_SOURCE"

if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
    test -s "$ROOT/ios/NCLRSidebar.swift"
    test -s "$ROOT/ios/NCLRSidebar.h"
    grep -Eq '^[[:space:]]*#[[:space:]]*import[[:space:]]*[<"]NCLRSidebar[.]h[>"]' "$MAIN_SOURCE"
    grep -Eq '^[[:space:]]*import[[:space:]]+SwiftUI([[:space:]]|$)' "$ROOT/ios/NCLRSidebar.swift"
    grep -Eq '@interface[[:space:]]+NCLRSidebarController([[:space:]:]|$)' "$ROOT/ios/NCLRSidebar.h"
    grep -Eq '@objc\(NCLRSidebarController\)' "$ROOT/ios/NCLRSidebar.swift"
    test -s "$ROOT/ios/NCLRLocalization.swift"
    test -s "$ROOT/ios/NCLRLocalization.m"
    test -s "$ROOT/ios/NCLRLocalization.h"
    grep -Fq '#import "NCLRLocalization.h"' "$MAIN_SOURCE"
    grep -Fq 'NCLRLanguageModeTurkish' "$ROOT/ios/NCLRLocalization.h"
fi

if nclr_uses_touchpad_layout "$MAIN_SOURCE"; then
    test -s "$ROOT/ios/NCLRTouchpad.m"
    test -s "$ROOT/ios/NCLRTouchpad.h"
    test -s "$ROOT/assets/bedrock-touch/custom_button.png"
    test -s "$ROOT/assets/bedrock-touch/native_so/keyboard.png"
    test -s "$ROOT/assets/bedrock-touch/native_so/esc.png"
    test -s "$ROOT/assets/bedrock-touch/native_so/esc_pressed.png"
fi

if [ "$COMPILE" = 1 ]; then
    nclr_configure_ios_toolchain
    OBJECT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nclr-source-check.XXXXXX")"
    trap 'rm -rf "$OBJECT_DIR"' EXIT
    nclr_compile_ios_sources "$MAIN_SOURCE" "$OBJECT_DIR"
    if nclr_uses_swift_sidebar "$MAIN_SOURCE"; then
        xcrun nm -U "$OBJECT_DIR/NCLRSidebar.o" > "$OBJECT_DIR/swift-symbols.txt"
        grep -Eq '[[:space:]]_OBJC_CLASS_\$_NCLRSidebarController$' "$OBJECT_DIR/swift-symbols.txt"
    fi
    printf 'UI object compilation passed: %s\n' "$IOS_TARGET"
fi

printf 'source check passed: %s\n' "$MAIN_SOURCE"
