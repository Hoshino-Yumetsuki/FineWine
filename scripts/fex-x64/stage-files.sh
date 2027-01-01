#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage the exact Wine 0056 ABI, filter functions and AppKit file-type popup.
# Use a confined NSPanel instead of the system-wide file browser: the latter
# may navigate outside the mounts before it calls a validation delegate.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 ]] || { echo 'usage: stage-files.sh DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
python3 -IB - "$repo" "$wsd" <<'PY'
import hashlib
import re
import shutil
import sys
import tempfile
from pathlib import Path

repo, wsd = map(Path, sys.argv[1:])
if not (wsd / 'wsd.m').is_file() or not (wsd / 'FineWineProgressPanel.inc').is_file():
    sys.exit('stage-files: expected WSD after staging progress')
patches = list((repo / 'patches/runtime').glob('0056-*.patch'))
if len(patches) != 1 or not patches[0].is_file() or patches[0].is_symlink():
    sys.exit('stage-files: expected a single regular 0056 patch')
diffs = re.split(r'(?m)(?=^diff --git )', patches[0].read_text(encoding='utf-8'))


def added(name):
    target = 'dlls/winemac.drv/' + name
    files = [d for d in diffs if d.startswith(f'diff --git a/{target} b/{target}\nnew file mode ')]
    if len(files) != 1:
        sys.exit('stage-files: ambiguous or missing ' + name)
    lines = files[0].splitlines(keepends=True)
    hunk = re.fullmatch(r'@@ -0,0 \+1,(\d+) @@\n', lines[5])
    if (not hunk or int(hunk[1]) != len(lines) - 6 or not all(s.startswith('+') for s in lines[6:])):
        sys.exit('stage-files: unexpected new file layout: ' + name)
    return ''.join(s[1:] for s in lines[6:])


header, cocoa = added('filepanel.h'), added('cocoa_filepanel.m')
if hashlib.sha256(header.encode()).hexdigest() != 'a6f804b78c60ca10ad451a77d73b971e31d4deaa9faee23b8cb111c84ee454fc':
    sys.exit('stage-files: review changed 0056 ABI')


def part(start, end):
    if cocoa.count(start) != 1:
        sys.exit('stage-files: ambiguous renderer boundary')
    i = cocoa.index(start)
    return cocoa[i:cocoa.index(end, i)]


filters = part('static NSArray<NSString*>* patterns_from_spec(', '@implementation WineFilePanel')
methods = (part('    - (NSArray<NSString*>*) currentPatterns\n', '    /* Save panel: the extensions')
           + part('    - (NSView*) accessoryView\n', '    - (void) createPanel\n'))
match = part('        name = [[[[url lastPathComponent]', '    }\n\n@end')
if hashlib.sha256((filters + methods + match).encode()).hexdigest() != '191f8b83d108e483f257f2888bdee2474bb222372f45990be0aeb91356d97774':
    sys.exit('stage-files: review changed 0056 Cocoa renderer')
# ARC owns the controls. Match a validated leaf without constructing an NSURL.
methods = methods.replace('[[[NS', '[[NS').replace(' autorelease]', '')
match = match.replace('[url lastPathComponent]', 'leaf').replace('if (!name) return YES;', 'if (!name) return NO;')
notice = '// SPDX-License-Identifier: LGPL-2.1-or-later\n'
with tempfile.TemporaryDirectory(dir=wsd, prefix='.files.') as folder:
    out = Path(folder)
    (out / 'filepanel.h').write_bytes(header.encode())
    (out / 'FineWineFileFilters.inc').write_text(notice + filters +
        'static BOOL fw_file_matches(NSString *leaf, NSArray<NSString *> *patterns)\n{\n'
        '    const char *name;\n    if (patterns_match_everything(patterns)) return YES;\n' + match + '}\n',
        encoding='utf-8')
    (out / 'FineWineFilePopup.inc').write_text(notice + methods, encoding='utf-8')
    shutil.copyfile(repo / 'scripts/fex-x64/finewine-file.h', out / 'finewine-file.h')
    shutil.copyfile(repo / 'runtime-extras/mac-host/FineWineFiles.h', out / 'FineWineFiles.h')
    for f in out.iterdir():
        f.replace(wsd / f.name)
PY
