#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage 0109's shared accessory and font weights, not WinePicker's modal loop,
# driver calls or test-answer hooks. The signed WSD bundle supplies both labels.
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
source = patches[0].read_text(encoding='utf-8')


def section(start, end, digest):
    if source.count(start) != 1 or source.count(end) != 1:
        sys.exit('stage-pickers: unexpected 0109 renderer boundaries')
    body = source[source.index(start):source.index(end)]
    if sha256(body.encode()).hexdigest() != digest:
        sys.exit('stage-pickers: review changed 0109 renderer: ' + start.strip())
    return ''.join(line[1:] for line in body.splitlines(True))


body = section('+    - (NSView*) buttonsView\n', '+    - (void) run\n',
               'a69458da944e4c63b76fff27b94507124a1aa72c21853b0bb0a7668e2499c551')
body = body.replace('@"Cancel"', 'labels[@"FW_PICKER_CANCEL"]').replace('@"OK"', 'labels[@"FW_PICKER_OK"]')
body = body.replace('NSButton* ok = ', 'NSButton* ok = okButton = ')
# NSFontPanel supplies the width of a column, not the width of the window.
# Keep 0109's button factories, actions and keys, but not the RGB stack layout.
buttons = body[body.index('        NSButton* cancel = '):body.index('        stack = [NSStackView')]
buttons = buttons.replace('        NSStackView* stack;\n', '')
weights = section('+static unsigned int win_weight(NSFont* font)\n', '+@implementation WinePicker\n',
                  '68a9e67a9145719364085a225cdaebc7c9a915fcf10cda7562c05f6cfbdcd6c5')
# Use the same manager that owns the panel and delivered changeFont:.
weights = weights.replace('win_weight(', 'fw_font_weight(NSFontManager *manager, ')
weights = weights.replace('[NSFontManager sharedFontManager]', 'manager')
notice = '// SPDX-License-Identifier: LGPL-2.1-or-later\n'
with tempfile.TemporaryDirectory(dir=wsd, prefix='.pickers.') as tmp:
    out = Path(tmp)
    (out / 'FineWinePickerButtons.inc').write_text(notice + body)
    (out / 'FineWineFontButtons.inc').write_text(notice + buttons)
    (out / 'FineWineFontWeight.inc').write_text(notice + weights)
    for name in ('FineWinePickers.h', 'FineWineFontPicker.h'):
        shutil.copyfile(repo / 'runtime-extras/mac-host' / name, out / name)
    shutil.copyfile(repo / 'scripts/fex-x64/finewine-picker.h', out / 'finewine-picker.h')
    for path in out.iterdir():
        path.replace(wsd / path.name)
PY
