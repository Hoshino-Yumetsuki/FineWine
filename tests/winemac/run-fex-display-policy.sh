#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# This fixture must not link any API that changes physical displays.
set -eu
src=${1:?provide the prepared wsd directory}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The combined WSD entry references the optional HID bridge. The fixture
# never starts the entry point or opens a controller.
set --
if [ -f "$src/dualsense-host.c" ]; then set -- "$src/dualsense-host.c"; fi
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations \
    -I "$src" "$here/fex-display-policy.m" "$src/FineWineMacHost.m" "$@" -o "$work/check" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit -framework UserNotifications
/usr/bin/nm -u "$work/check" > "$work/imports"
if grep -E '_CG(BeginDisplayConfiguration|ConfigureDisplay|CompleteDisplayConfiguration|Display(Set|Capture)|SetDisplayTransfer|CaptureAll)' "$work/imports"; then
    echo 'refusing physical display APIs in synthetic test' >&2
    exit 1
fi
unset FINEWINE_NATIVE_DISPLAY_MODE FINEWINE_RESTORE_GAMMA
"$work/check"
FINEWINE_NATIVE_DISPLAY_MODE=1 "$work/check" --modes
