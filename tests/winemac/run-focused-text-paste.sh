#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
set -eu
wsd=${1:?provide the prepared wsd source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations -I "$wsd" \
    "$here/focused-text-paste.m" "$wsd/FineWineMacHost.m" -o "$work/paste" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/paste"
