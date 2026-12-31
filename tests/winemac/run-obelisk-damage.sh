#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: run-obelisk-damage.sh /path/to/bridged-wine-source
set -eu
src=${1:?pass the Wine source after wine12-display.py}
here=$(cd -P "$(dirname "$0")" && pwd)
drv=$src/dlls/wineobelisk.drv
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Compile the actual copy and history logic without a FEX or WSD process.
awk '/^#define NB_BUFFERS / {print}
     /^struct obelisk_(buffer|damage)$|^static void (copy_layered_row|copy_opaque_rect|add_damage|update_gdi_buffer)\(/ {p=1}
     p{print} /^};?$/{p=0}' "$drv/obelisk.c" > "$work/pixels.inc"
/usr/bin/clang -std=gnu23 -O2 -Wall -Werror -D__WINESRC__ -DWINE_UNIX_LIB \
    -I "$work" -I "$drv" -I "$src/include" "$here/obelisk-damage.c" -o "$work/check"
"$work/check"
