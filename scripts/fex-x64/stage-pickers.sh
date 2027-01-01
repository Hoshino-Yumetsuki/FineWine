#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage 0109's actual accessory, not WinePicker's modal loop, driver calls or
# test-answer hooks. The signed WSD bundle supplies both translated labels.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 ]] || { echo 'usage: stage-pickers.sh DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
from hashlib import sha256
from pathlib import Path
import shutil
import sys
import tempfile

repo, wsd = map(Path, sys.argv[1:])
if not (wsd / 'wsd.m').is_file() or not (wsd / 'FineWineFiles.h').is_file():
    sys.exit('stage-pickers: stage the file panel in a WSD export first')
patches = list((repo / 'patches/runtime').glob('0109-*.patch'))
if len(patches) != 1 or patches[0].is_symlink() or not patches[0].is_file():
    sys.exit('stage-pickers: expected a regular Wine patch 0109')
source = patches[0].read_text()
start, end = '+    - (NSView*) buttonsView\n', '+    - (void) run\n'
if source.count(start) != 1 or source.count(end) != 1:
    sys.exit('stage-pickers: unexpected 0109 renderer boundaries')
body = source[source.index(start):source.index(end)]
if sha256(body.encode()).hexdigest() != 'a69458da944e4c63b76fff27b94507124a1aa72c21853b0bb0a7668e2499c551':
    sys.exit('stage-pickers: review changed 0109 color accessory')
body = ''.join(line[1:] for line in body.splitlines(True))
body = body.replace('@"Cancel"', 'labels[@"FW_PICKER_CANCEL"]').replace('@"OK"', 'labels[@"FW_PICKER_OK"]')
body = body.replace('NSButton* ok = ', 'NSButton* ok = okButton = ')
with tempfile.TemporaryDirectory(dir=wsd, prefix='.pickers.') as tmp:
    out = Path(tmp)
    (out / 'FineWinePickerButtons.inc').write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n' + body)
    shutil.copyfile(repo / 'runtime-extras/mac-host/FineWinePickers.h', out / 'FineWinePickers.h')
    shutil.copyfile(repo / 'scripts/fex-x64/finewine-picker.h', out / 'finewine-picker.h')
    for path in out.iterdir():
        path.replace(wsd / path.name)
PY
