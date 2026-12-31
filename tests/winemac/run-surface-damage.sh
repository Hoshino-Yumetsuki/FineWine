#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: tests/winemac/run-surface-damage.sh [patched Wine tree] [Wine build with generated headers]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
src=${1:-"$here/../../build/finewine-runtime-src"}
obj=${2:-"$here/../../build/finewine-runtime-build"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Compile the real pixel conversion and buffer swap, without creating a Cocoa window.
awk '/^struct macdrv_window_surface$|^IOSurfaceRef create_io_surface\(|^static void (update_shape|copy_opaque_rect|update_io_surface)\(/ {p=1}
     p{print} /^};?$/{p=0}' "$src/dlls/winemac.drv/surface.c" > "$work/pixels.inc"
clang -std=gnu23 -O2 -Wall -Werror -D__WINESRC__ -DWINE_UNIX_LIB -I "$work" \
    -I "$obj/dlls/winemac.drv" -I "$src/dlls/winemac.drv" -I "$obj/include" -I "$src/include" \
    -framework Accelerate -framework IOSurface -framework CoreFoundation \
    "$here/surface-damage.c" -o "$work/check"
"$work/check"
