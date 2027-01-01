#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Reuse 0017's NSStatusBarButton binding, event filter and icon size. Leave
# ownership, the ARC lifetime and the connection-specific transport to WSD.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 && ! -L $1 ]] || { echo 'usage: stage-tray.sh WSD_DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
from hashlib import sha256
from pathlib import Path
import shutil
import sys
import tempfile

repo, wsd = map(Path, sys.argv[1:])
headers = (repo / 'runtime-extras/mac-host/FineWineTray.h', repo / 'scripts/fex-x64/finewine-tray.h')
patches = list((repo / 'patches/runtime').glob('0017-*.patch'))
if len(patches) != 1 or any(p.is_symlink() or not p.is_file() for p in (*patches, *headers, wsd / 'wsd.m')):
    sys.exit('stage-tray: expected a staged WSD, tray headers and one regular 0017 patch')
source = patches[0].read_text()


def extract(start, end, digest):
    if source.count(start) != 1:
        sys.exit('stage-tray: review changed 0017 boundaries')
    a = source.index(start)
    body = source[a:source.index(end, a)]
    if sha256(body.encode()).hexdigest() != digest:
        sys.exit('stage-tray: review changed 0017 status button')
    return ''.join(line[1:] for line in body.splitlines(True))


binding = extract('+                NSStatusBarButton* button = [item button];\n', '+            }\n',
                  '29df48854a2a18537fea29c858780271a5b1c00b3c70fd6f3f72afd0275f6988')
action = extract('+    - (void) statusButtonEvent:(id)sender\n', '     - (void) postMouseButtonEvent:(NSEvent*)nsevent;',
                 '37d6876da1ad70651093c865507c8aeb7e7d716642ed2f971fe0a9dbb9c8e310')
limit = extract('+            CGFloat maxSize = ', '             BOOL changed = FALSE;',
                '9d072b8565314cb7bcb7b53d3e0ebe08967dede71fccf6cce322c146fc07c48d')
with tempfile.TemporaryDirectory(dir=wsd, prefix='.tray.') as tmp:
    out = Path(tmp)
    (out / 'FineWineTrayButton.inc').write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n' + action +
        '- (void)bindButton:(NSStatusItem *)item\n{\n' + binding + '}\n' +
        '+ (CGFloat)imageLimit\n{\n' + limit + '    return maxSize;\n}\n')
    for path in headers:
        shutil.copyfile(path, out / path.name)
    for path in out.iterdir():
        path.replace(wsd / path.name)
PY
