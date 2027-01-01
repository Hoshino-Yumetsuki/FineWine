#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Run after stage-tray and stage-dock in the private WSD export.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 && ! -L $1 ]] || { echo 'usage: stage-native-shell.sh WSD_DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
from pathlib import Path
import runpy
import shutil
import sys
import tempfile

repo, wsd = map(Path, sys.argv[1:])
script = repo / 'scripts/fex-x64'
host = repo / 'runtime-extras/mac-host'
headers = (script / 'finewine-shell.h', host / 'FineWineLiveControls.h', host / 'FineWineShell.h')
for item in (*headers, wsd / 'wsd.m', wsd / 'FineWineTray.h', wsd / 'FineWineDock.h', wsd / 'FineWineControlDrawing.inc'):
    if not item.is_file() or item.is_symlink():
        sys.exit(f'stage-native-shell: expected regular file {item}')
source, = (repo / 'patches/runtime').glob('0110-*.patch')
render = runpy.run_path(str(script / 'native-live-series.py'))['renderer']
with tempfile.TemporaryDirectory(dir=wsd, prefix='.native.') as tmp:
    out = Path(tmp)
    (out / 'FineWineLiveViews.inc').write_text(render(source), encoding='utf-8')
    for item in headers:
        shutil.copyfile(item, out / item.name)
    for item in out.iterdir():
        item.replace(wsd / item.name)
PY
