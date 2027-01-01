#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offscreen only. Tests the prepared renderer and the current Unix receiver.
set -eu
src=${1:?provide a WSD directory prepared with host/0032}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cmp "$src/finewine-control.h" "$here/../../scripts/fex-x64/finewine-control.h"
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" -I "$here/../../scripts/fex-x64" "$here/fex-controls.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
HOME="$work" CFFIXED_USER_HOME="$work" "$work/check"
