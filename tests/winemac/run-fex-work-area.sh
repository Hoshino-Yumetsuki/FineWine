#!/bin/sh
# Both clients run in-process, with a synthetic screen and no real Space switch.
set -eu
src=${1:?provide the prepared wsd source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-work-area.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/check"
