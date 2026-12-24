#!/bin/sh
# Test cursor confinement and camera lock without moving or capturing the Mac's cursor.
# Usage: tests/winemac/run-fullscreen-cursor.sh [patched Wine tree, default build/finewine-runtime-src]
set -eu
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${1:-$REPO/build/finewine-runtime-src}/dlls"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
awk '/^    - \(void\) updateCursor:\(BOOL\)force$/{p=1} /^    - \(void\) setCursor:/{p=0}
     /^    - \(BOOL\) mouseLookActive$/{p=1} /^    - \(void\) updateWindowsForCursorClipping$/{p=0}
     /^    - \(void\) centerCursorInWindow:/{p=1} /^    - \(BOOL\) isKeyPressed:/{p=0}
     /^    - \(void\) handleMouseMove:/{p=1} /^#define WHEEL_STEP/{p=0}
     p{print}' "$SRC/winemac.drv/cocoa_app.m" > "$WORK/mac.inc"
awk '/^    - \(BOOL\) hasMetalDescendant$/{p=1} p{print} p&&/^    }/{exit}' \
    "$SRC/winemac.drv/cocoa_window.m" > "$WORK/metal.inc"
awk '/^    - \(BOOL\) finewine(DrawsWithGPU|IsFullScreenOnDisplay|InFullScreenTransition)$/{p=1}
     p{print} /^    }/{p=0}' "$SRC/winemac.drv/cocoa_window.m" > "$WORK/window.inc"
awk '/^static void clip_cursor_location\(/{p=1} /^@implementation WineEventTapClipCursorHandler/{p=0}
     /^@implementation WineConfinementClipCursorHandler/{p=1} p{print}' \
    "$SRC/winemac.drv/cocoa_cursorclipping.m" > "$WORK/handler.inc"
awk '/^static void (suspend_cursor_clip|update_cursor_clip)\(/{p=1} p{print} /^}/{p=0}' \
    "${SRC%/dlls}/server/queue.c" > "$WORK/server.inc"
awk '/^BOOL process_wine_clipcursor\(/{p=1} p{print} p&&/^}/{exit}' "$SRC/win32u/input.c" > "$WORK/win.inc"
awk '/^BOOL macdrv_ClipCursor\(/{p=1} p{print} p&&/^}/{exit}' "$SRC/winemac.drv/mouse.c" > "$WORK/driver.inc"
awk '/^#define SET_CURSOR_(CLIP|NOCLIP|FSCLIP|RESTORE) /' "${SRC%/dlls}/include/wine/server_protocol.h" > "$WORK/flags.inc"
clang -fno-objc-arc -fsanitize=address -Wall -Werror -g -framework Cocoa -I "$WORK" -I "$SRC/winemac.drv" \
    "$REPO/tests/winemac/fullscreen-cursor.m" -o "$WORK/t"
"$WORK/t"
