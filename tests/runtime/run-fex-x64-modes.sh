#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Prepared WSD sources + disposable x64 probe. No wsd main or macOS window.
set -euo pipefail
umask 077
if [[ $# != 5 ]]; then
    echo "usage: $0 OLD_WSD NEW_WSD OLD_FEX_ROOT NEW_FEX_ROOT NEW_WORK_DIR" >&2
    exit 2
fi
here=$(cd -P -- "$(dirname -- "$0")" && pwd)
mkdir -- "$5"
work=$(cd -P -- "$5" && pwd)
mkdir "$work/bin" "$work/home" "$work/tmp"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp" CLANG_MODULE_CACHE_PATH="$work/tmp/cache"
export FINEWINE_NATIVE_DISPLAY_MODE=0 FINEWINE_GAME_INPUT_SOURCE=0
for tree in before after; do
    if [[ $tree == before ]]; then src=$1; else src=$2; fi
    /usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations -I "$src" \
        "$here/../winemac/fex-mode-hello.m" "$src/FineWineMacHost.m" -o "$work/bin/$tree" \
        -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
        -framework AudioToolbox -framework CoreAudio -framework IOKit -framework UserNotifications
    /usr/bin/nm -u "$work/bin/$tree" > "$work/$tree.imports"
    if grep -E '_CG(BeginDisplayConfiguration|ConfigureDisplay|CompleteDisplayConfiguration|Display(Set|Capture)|SetDisplayTransfer|CaptureAll|WarpMouse|AssociateMouse)' "$work/$tree.imports"; then
        echo 'display write or cursor import in read-only helper' >&2; exit 1
    fi
done
x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -s -Wl,--no-insert-timestamp \
    "$here/fex-x64-modes.c" -o "$work/bin/modes.exe" -luser32
shasum -a 256 "$work"/bin/{before,after,modes.exe}
python3 -IB "$here/fex-x64-modes.py" "$3" "$4" --bin "$work/bin" --work "$work/results"
