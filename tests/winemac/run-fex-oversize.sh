#!/bin/sh
# Only the in-process WSD guest display mode changes.
set -eu
src=${1:?provide the prepared wsd source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-oversize.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/check"
