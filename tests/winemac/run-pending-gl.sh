#!/bin/sh
# Check that AppKit promotes pending GL contexts without trying to update them itself.
# Usage: tests/winemac/run-pending-gl.sh [patched Wine tree, default build/finewine-runtime-src]
# Extract the driver methods, compile and run. No environment settings or visible window.
set -eu
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${1:-$REPO/build/finewine-runtime-src}/dlls/winemac.drv"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
awk '/^    - \(void\) viewWillDraw$/{p=1} p{print} p && /^    }/{exit}' \
    "$SRC/cocoa_window.m" > "$WORK/view.inc"
awk '/^void macdrv_(update|flush)_opengl_context\(/{p=1; braces=0}
     p{print} p && /^}$/{if (++braces == 2) p=0}' "$SRC/cocoa_opengl.m" > "$WORK/gl.inc"
clang -fno-objc-arc -Wall -Werror -framework Cocoa -I "$WORK" "$REPO/tests/winemac/pending-gl.m" -o "$WORK/check"
"$WORK/check"
