#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: fex-progress.sh /prepared/wsd. No NSApplication, NSWindow or Wine.
set -eu
src=${1:?provide the prepared wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-progress.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/check"
