#!/bin/sh
# Exercise the patched WineMetalLayer and the window's alpha decision on a real Metal drawable.
# Usage: tests/winemac/run-metal-alpha.sh [patched Wine tree, default build/finewine-runtime-src]
# Run in a graphical macOS session. Only the test's own window is sampled. No environment settings.
set -eu
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${1:-$REPO/build/finewine-runtime-src}/dlls/winemac.drv/cocoa_window.m"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
awk '/^@interface WineMetalLayer :/{p=1} /^@implementation WineMetalLayer$/{impl=1}
     p{print} impl && /^@end/{exit}' "$SRC" > "$WORK/layer.inc"
awk '/^    - \(BOOL\) compositesMetalAlpha$/{p=1} p{print} p && /^    }/{exit}' "$SRC" > "$WORK/window.inc"
awk '/^@implementation WineMetalView$/{view=1} view && /^    - \(void\) updateCompositesAlpha$/{p=1}
     p{print} p && /^    }/{exit}' "$SRC" > "$WORK/view.inc"
clang -fno-objc-arc -Wall -Werror -framework Cocoa -framework Metal -framework QuartzCore \
    -I "$WORK" -I "$(dirname "$SRC")" "$(dirname "$SRC")/FineWineMacHost.m" \
    "$REPO/tests/winemac/metal-alpha.m" -o "$WORK/check"
"$WORK/check"
