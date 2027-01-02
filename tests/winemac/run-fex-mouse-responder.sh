#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Only constructs hidden windows; no event monitor, desktop input or Space switch.
set -eu
src=${1:?provide the prepared wsd source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fex-mouse-responder.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="$work/modules"
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-mouse-responder.m" "$src/FineWineMacHost.m" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit -framework UserNotifications
HOME="$work" CFFIXED_USER_HOME="$work" FINEWINE_GAME_INPUT_SOURCE=0 FINEWINE_NATIVE_DISPLAY_MODE=0 "$work/check"
