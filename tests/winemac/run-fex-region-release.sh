#!/bin/sh
# Usage: run-fex-region-release.sh /prepared/wsd
set -eu
src=${1:?provide the prepared wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for test in fex-region-release fex-redisplay; do
    /usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
        -I "$src" "$here/$test.m" "$src/FineWineMacHost.m" -o "$work/check" \
        -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
        -framework AudioToolbox -framework CoreAudio -framework IOKit
    "$work/check"
done
