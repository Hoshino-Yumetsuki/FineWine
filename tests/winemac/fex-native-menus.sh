#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: fex-native-menus.sh /prepared/wsd (optional SANITIZE=1)
set -eu
src=${1:?provide the prepared wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fex-native-menus.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" CLANG_MODULE_CACHE_PATH="$work/modules"
set --
if [ "${SANITIZE:-0}" = 1 ]; then
    set -- -fsanitize=address,undefined -fno-sanitize-recover=all
fi
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations "$@" \
    -I "$src" "$here/fex-native-menus.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/check"
