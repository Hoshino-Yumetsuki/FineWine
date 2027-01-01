#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage WineProgress's native layout and update code for ARC. The host builder
# stages finewine-progress.h separately, alongside the other wire headers.
set -euo pipefail
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
[[ $# == 1 && -n $1 ]] || { echo 'usage: stage-progress.sh DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
[[ -f "$wsd/wsd.m" ]] || { echo 'stage-progress: expected wsd.m' >&2; exit 1; }
work=$(mktemp -d "$wsd/.progress.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
/usr/bin/git -C "$work" init -q --template=
source_file=dlls/winemac.drv/cocoa_maclook.m
for number in 0103 0109 0111 0130; do
    patches=("$repo"/patches/runtime/"$number"-*.patch)
    [[ ${#patches[@]} == 1 && -f ${patches[0]} ]] || { echo "stage-progress: expected patch $number" >&2; exit 1; }
    /usr/bin/git -C "$work" apply --include="$source_file" "${patches[0]}"
    if [[ $number == 0103 || $number == 0111 ]]; then
        /usr/bin/git -C "$work" apply --include=dlls/winemac.drv/maclook.h "${patches[0]}"
    fi
done

# The notification helper is not installed beside WSD. Use its actual icon
# generator and dark exports, without depending on the foreground game's icon.
/usr/bin/swift -module-cache-path "$work/modules" "$repo/finewine-app/scripts/make-icns.swift" \
    "$repo/finewine-app/Resources/FW_Icon/Icon Exports" Dark "$work/AppIcon.icns"
python3 -IB - "$work" "$source_file" <<'PY'
import base64
import hashlib
from pathlib import Path
import sys

work = Path(sys.argv[1])
source = (work / sys.argv[2]).read_text(encoding='utf-8')


def section(start, end):
    if source.count(start) != 1 or source.count(end) != 1:
        sys.exit('stage-progress: missing or ambiguous WineProgress boundary: ' + start)
    return source[source.index(start):source.index(end)]


# The same 0103 + 0111 source also provides offscreen controls. Keep the
# Windows-only APIs, modal loops and test hooks out of the display process.
controls = section('static NSColor* bezel_color(', '#ifdef MACLOOK_STANDALONE')
header = (work / 'dlls/winemac.drv/maclook.h').read_text(encoding='utf-8')
constants = header[header.index('#define MACDRV_CONTROL_PUSH_BUTTON'):header.index('struct macdrv_draw_control_params\n')]
if (hashlib.sha256(controls.encode()).hexdigest() != '52286abc337c57b5543a3f31237f167108c656b5997e2bb9e425f5abc8b5d145' or
        hashlib.sha256(constants.encode()).hexdigest() != 'a9abf69912a41eabe2b8db1793d1d5e75a697d97ca68461ee673d230f52db59d'):
    sys.exit('stage-progress: review changed control renderer and ABI before staging')
controls = controls.replace('[[[', '[[').replace('] autorelease]', ']')  # WSD uses ARC
(work / 'FineWineControlDrawing.inc').write_text(
    '// SPDX-License-Identifier: LGPL-2.1-or-later\n' + constants + controls, encoding='utf-8')

body = (section('static NSString* mac_label(', 'static NSImage* image_from_bits(')
        + section('static NSTextField* progress_label(', '@implementation WineProgress')
        + section('    - (void) createPanel\n', '    - (BOOL) startWithRequest:')
        .removesuffix('    /* On the main thread. */\n'))
if hashlib.sha256(body.encode()).hexdigest() != '055f28c32059e4e60b1e7bd9216a874c8145db31669f251e34694be667fb62d1':
    sys.exit('stage-progress: review changed WineProgress renderer before staging')
# ARC owns the bar. The guest supplies the translated button title in apply:.
for old, new in [('[[[NSProgressIndicator alloc] init] autorelease]', '[[NSProgressIndicator alloc] init]'),
                 ('buttonWithTitle:@"Cancel"', 'buttonWithTitle:@""'),
                 ('raise_above_wine_windows(panel);', '[self raiseAboveClientWindows];')]:
    if body.count(old) != 1:
        sys.exit('stage-progress: unexpected renderer adapter count: ' + old)
    body = body.replace(old, new)

# The panel shows a 52 pt image; the 128 px representation covers Retina.
icon = (work / 'AppIcon.icns').read_bytes()
if icon[:4] != b'icns' or icon[8:12] != b'ic07' or icon[16:24] != b'\x89PNG\r\n\x1a\n':
    sys.exit('stage-progress: missing native 128 px icon')
png = icon[16:8 + int.from_bytes(icon[12:16], 'big')]
(work / 'FineWineProgressPanel.inc').write_text(
    '// SPDX-License-Identifier: LGPL-2.1-or-later\n'
    'static const char fw_progress_icon[] = "' + base64.b64encode(png).decode('ascii') + '";\n\n'
    + body, encoding='utf-8')
PY
cp "$repo/runtime-extras/mac-host/FineWineProgress.h" "$work/"
cp "$repo/runtime-extras/mac-host/FineWineControls.h" "$repo/scripts/fex-x64/finewine-control.h" "$work/"
for file in FineWineProgressPanel.inc FineWineProgress.h FineWineControlDrawing.inc FineWineControls.h finewine-control.h; do
    mv -f "$work/$file" "$wsd/$file"
done
