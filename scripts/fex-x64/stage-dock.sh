#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Extract the 0108 progress and badge painter and animation step. WSD owns the
# lifetime, timer and ordering. Do not stage notification or launch code.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 && ! -L $1 ]] || { echo 'usage: stage-dock.sh WSD_DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
from hashlib import sha256
from pathlib import Path
import shutil
import sys
import tempfile

repo, wsd = map(Path, sys.argv[1:])
headers = (repo / 'runtime-extras/mac-host/FineWineDock.h', repo / 'scripts/fex-x64/finewine-dock.h')
patches = list((repo / 'patches/runtime').glob('0108-*.patch'))
if len(patches) != 1 or any(p.is_symlink() or not p.is_file() for p in (*patches, *headers, wsd / 'wsd.m', wsd / 'finewine-surface.h')):
    sys.exit('stage-dock: expected a staged WSD, Dock headers and one regular 0108 patch')
source = patches[0].read_text(encoding='utf-8')


def section(start, end, digest):
    if source.count(start) != 1 or source.count(end) != 1:
        sys.exit('stage-dock: review changed 0108 boundaries')
    text = source[source.index(start):source.index(end)]
    if sha256(text.encode()).hexdigest() != digest:
        sys.exit('stage-dock: review changed 0108 progress renderer')
    return ''.join(line[1:] for line in text.splitlines(keepends=True))


flags = section('+#define MACDRV_DOCK_NOPROGRESS', '+struct macdrv_dock_progress_params\n',
                'f1854e2584756b34254a422081286d2de0db2a4864ff478c56d3cc1a8067613e')
tick = section('+    - (void) tick:(NSTimer*)t\n', '+    - (void) setState:(unsigned int)newState value:(double)newValue\n',
               '09e1ca37b3b687c4be5462626e845ba26ca4fe2fc881714dd7643a6b05f5c11a')
draw = section('+    - (void) drawRect:(NSRect)dirty\n', '+        if (overlay)\n',
               'fe3761571a44236c632dda314a29e9af762678f6df9926047a8bd8eb5bc1a23b')
start = source.index('+        if (overlay)\n')
end = source.index('+    }\n+', start)
render = source[start:end]
if sha256(render.encode()).hexdigest() != 'f216686cd365f7167743e6a1edc7138b59e5da67a73573479a4593074f78343c':
    sys.exit('stage-dock: review changed 0108 badge renderer')
draw += ''.join(line[1:] for line in render.splitlines(keepends=True)).replace('[[[NSShadow alloc] init] autorelease]', '[NSShadow new]')
with tempfile.TemporaryDirectory(dir=wsd, prefix='.dock.') as tmp:
    out = Path(tmp)
    (out / 'FineWineDockDrawing.inc').write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n' +
                                                flags + tick + draw.rstrip() + '\n    }\n', encoding='utf-8')
    for path in headers:
        shutil.copyfile(path, out / path.name)
    for path in out.iterdir():
        path.replace(wsd / path.name)
PY
