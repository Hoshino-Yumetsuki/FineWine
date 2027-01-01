#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Share 0077's actual Quartz selector and app-only mode holds. WSD is ARC
# and its per-display window inventory is different from winemac's.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 && ! -L $1 ]] || { echo 'usage: stage-display-policy.sh WSD_DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
from hashlib import sha256
from pathlib import Path
import shutil
import sys
import tempfile

repo, wsd = map(Path, sys.argv[1:])
headers = (repo / 'runtime-extras/mac-host/FineWineDisplayPolicy.h', repo / 'scripts/fex-x64/finewine-gamma.h')
patches = list((repo / 'patches/runtime').glob('0077-*.patch'))
if len(patches) != 1 or any(p.is_symlink() or not p.is_file() for p in (*patches, *headers, wsd / 'wsd.m')):
    sys.exit('stage-display-policy: expected staged WSD, display policy headers and one regular 0077 patch')
source = patches[0].read_bytes()
if sha256(source).hexdigest() != '24921ec9f24028fc4bfd18b2570b5e05116bd7eddd6b7c907de65d60bd4268ad':
    sys.exit('stage-display-policy: review changed native mode policy in 0077')
body = source.decode().split('+static BOOL finewine_native_display_mode(void)\n', 1)[1]
body = body.split('+/***********************************************************************\n', 1)[0]
if any(not line.startswith('+') for line in body.splitlines()):
    sys.exit('stage-display-policy: invalid native mode section')
body = 'static BOOL finewine_native_display_mode(void)\n' + ''.join(line[1:] for line in body.splitlines(True))
body = body.replace('(NSString*)kCGDisplayShowDuplicateLowResolutionModes',
                    '(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes')
body = body.replace('[(NSArray*)CGDisplayCopyAllDisplayModes(display, (CFDictionaryRef)options) autorelease]',
                    'CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options))')
body = body.replace('(CGDisplayModeRef)modeObject', '(__bridge CGDisplayModeRef)modeObject')
with tempfile.TemporaryDirectory(dir=wsd, prefix='.display-policy.') as tmp:
    out = Path(tmp)
    (out / 'FineWineDisplayModes.inc').write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n' + body)
    for path in headers:
        shutil.copyfile(path, out / path.name)
    for path in out.iterdir():
        path.replace(wsd / path.name)
PY
