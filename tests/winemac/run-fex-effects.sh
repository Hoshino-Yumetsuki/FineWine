#!/bin/sh
# Usage: run-fex-effects.sh /prepared/wsd
set -eu
src=${1:?provide the prepared wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-effects.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
FINEWINE_ROUNDED_WINDOWS=0 MTL_HUD_ENABLED=1 "$work/check"
