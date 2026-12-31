#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Default: no windows. --window also exercises the real nonactivating panel.
set -eu
src=${1:?provide the patched, staged wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset FINEWINE_SHADER_ACTIVITY FINEWINE_SHADER_NOTIFY FINEWINE_SHADER_OVERLAY \
      FINEWINE_TEST_OVERLAY_FALLBACK_MATERIAL MTL_HUD_ENABLED
cmp "$here/../../runtime-extras/mac-host/FineWineShaderOverlay.h" "$src/FineWineShaderOverlay.h"
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-shader-overlay.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
for mode in missing off compact detailed; do
    "$work/check" "$mode" "$work/$mode"
done
if [ "${2:-}" = --window ]; then
    "$work/check" window "$work/window"
    FINEWINE_TEST_OVERLAY_FALLBACK_MATERIAL=1 "$work/check" window "$work/fallback"
fi
