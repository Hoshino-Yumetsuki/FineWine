#!/bin/sh
# Pass a patched Wine tree and a patched wsd/ directory, both with staged headers.
# No windows, system key injection, pasteboard access or Accessibility permission.
set -eu
arm=${1:?provide the prepared Wine tree}/dlls/winemac.drv
wsd=${2:?provide the prepared wsd source directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for src in "$arm" "$wsd"; do
    cmp "$here/../../runtime-extras/mac-host/FineWineMacKeys.h" "$src/FineWineMacKeys.h"
done

# Run the patched Wine methods with a recording postKey: instead of a Wine event queue.
awk '/^static inline void fix_device_modifiers_by_generic/{p=1}
     /^static void update_key_repeat/{p=0} p' "$arm/cocoa_window.m" > "$work/modifiers.inc"
awk '/^    - \(void\) postKeyEvent:|^    - \(void\) flagsChanged:|^    - \(void\) wine_syncModifiers:|^    - \(void\)windowDidResignKey:/{p=1}
     p {print} /^    }$/{p=0}' "$arm/cocoa_window.m" > "$work/dispatch.inc"
/usr/bin/clang -arch arm64 -fno-objc-arc -O2 -Wall -Werror -I "$arm" -I "$work" \
    "$here/command-keys.m" -framework Cocoa -framework Carbon -o "$work/wine"
"$work/wine"
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations -I "$wsd" \
    "$here/command-keys.m" "$wsd/FineWineMacHost.m" -o "$work/wsd" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
"$work/wsd"
