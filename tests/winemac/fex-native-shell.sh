#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
set -euo pipefail
wsd=${1:?provide a prepared WSD through 0042}
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for name in FineWineShell.h FineWineLiveControls.h; do cmp "$here/../../runtime-extras/mac-host/$name" "$wsd/$name"; done
cmp "$here/../../scripts/fex-x64/finewine-shell.h" "$wsd/finewine-shell.h"
flags=(-arch arm64 -fobjc-arc -Wall -Werror -Wno-deprecated-declarations -I "$wsd")
/usr/bin/clang "${flags[@]}" -DFW_NOTIFICATION_CENTER=1 -fsyntax-only "$wsd/wsd.m"
/usr/bin/clang "${flags[@]}" -O2 "$here/fex-native-shell.m" "$wsd/FineWineMacHost.m" -o "$work/test" \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework AudioToolbox -framework CoreAudio -framework IOKit
env -i PATH=/usr/bin:/bin HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work" "$work/test"
