#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage winemac's menu descriptions and AppKit renderer, not its event loop.
set -euo pipefail
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=
[[ $# == 1 && -n $1 ]] || { echo 'usage: stage-menus.sh DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
[[ -f "$wsd/wsd.m" ]] || { echo 'stage-menus: expected wsd.m' >&2; exit 1; }
work=$(mktemp -d "$wsd/.menus.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
/usr/bin/git -C "$work" init -q --template=

python3 -IB - "$repo/patches/runtime" "$work" <<'PY'
import hashlib
from pathlib import Path
import re
import subprocess
import sys

runtime, work = map(Path, sys.argv[1:])
source = 'dlls/winemac.drv/cocoa_nativemenu.m'
header = 'dlls/winemac.drv/macdrv_cocoa.h'


def require(condition, message):
    if not condition:
        sys.exit('stage-menus: ' + message)


def section(text, start, end):
    require(text.count(start) == text.count(end) == 1, 'missing or ambiguous boundary: ' + start)
    return text[text.index(start):text.index(end)]


def replay(number, *paths):
    patches = list(runtime.glob(number + '-*.patch'))
    require(len(patches) == 1, 'expected one runtime patch ' + number)
    patch = patches[0].read_bytes()
    for path in (source, header):
        require(patch.count(f'+++ b/{path}\n'.encode()) == 1, f'{number}: expected one change to {path}')
    result = subprocess.run(['/usr/bin/git', 'apply', *('--include=' + p for p in paths), '-'],
                            cwd=work, input=patch)
    require(result.returncode == 0, 'could not replay ' + number)
    return patch.decode('utf-8')


# 0107 creates the .m, but inserts the entire menu API into an existing Wine
# header. Only that contiguous addition is needed as preimage for 0112.
initial = replay('0107', source)
changes = initial.split('+++ b/' + header + '\n', 1)[1].split('\ndiff --git ', 1)[0]
blocks = re.findall(r'^\+#define MACDRV_MENU_SEPARATOR .*\n(?:\+.*\n)+', changes, re.M)
require(len(blocks) == 1, 'expected one menu declaration block in 0107')
(work / header).write_text(''.join(line[1:] for line in blocks[0].splitlines(True)), encoding='utf-8')
replay('0112', source, header)

types = section((work / header).read_text(encoding='utf-8'), '#define MACDRV_MENU_SEPARATOR',
                'extern void macdrv_free_menu')
body = section((work / source).read_text(encoding='utf-8'), '/*\n * ---------- building NSMenus ----------',
               '/*\n * ---------- pop-up menus ----------')
# Pin only the two shared slices, before editing them. Review ABI and ownership
# again if either changes; never splice arbitrary patch text into a host build.
require(hashlib.sha256((types + body).encode()).hexdigest() ==
        '3f93b0080ae9664d6ec58f0287a8920aaea0277aac86485b259e2ded9173e1fc',
        'shared menu declarations or renderer changed; review before staging')
body, autos = re.subn(r'\[(\[\[NS\w+ alloc\] [^;]+?\]) autorelease\]', r'\1', body)
body, retains = re.subn(r'\[(\[\[NSImage imageWithSystemSymbolName:[^;]+?\]) retain\]', r'\1', body)
require((autos, retains) == (4, 1), 'unexpected manual ownership in menu renderer')
# Some consumers only build individual items. Keep -Wall -Werror clean even
# when fill_menu's only caller in the translation unit is its recursive call.
body, entries = re.subn(r'^static void fill_menu\(', r'__attribute__((unused))\n\g<0>', body, flags=re.M)
require(entries == 1, 'expected one fill_menu entry point')

out = work / 'FineWineMenuRenderer.inc'
out.write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n#pragma once\n#import <Cocoa/Cocoa.h>\n\n'
               + types + body.rstrip() + '\n', encoding='utf-8')
out.replace(work.parent / out.name)
PY
