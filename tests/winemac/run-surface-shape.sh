#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: run-surface-shape.sh /path/to/wine-source
set -eu
src=${1:?pass the Wine source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Compile the actual 1bpp rectangle helper without configuring or running Wine.
awk '/^static void set_surface_shape_rect\(/ {p=1}
     p{print} p && /^}$/ {exit}' "$src/dlls/win32u/dce.c" > "$work/surface-shape.inc"
"${CC:-clang}" -std=gnu23 -O2 -Wall -Werror -I "$work" "$here/surface-shape.c" -o "$work/check"
"$work/check"
