#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Run after stage-progress.sh. Share its mac_label implementation. Only the
# NSAlert constructor from 0103 belongs here, never the native modal loop.
set -euo pipefail
unset CDPATH
[[ $# == 1 && -n $1 ]] || { echo 'usage: stage-alerts.sh DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
[[ -f "$wsd/wsd.m" && -f "$wsd/FineWineProgressPanel.inc" && -f "$wsd/finewine-progress.h" ]] || {
    echo 'stage-alerts: stage progress in the WSD export first' >&2; exit 1;
}
work=$(mktemp -d "$wsd/.alerts.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
python3 -IB - "$repo" "$wsd" "$work" <<'PY'
import hashlib
from pathlib import Path
import sys

repo, wsd, work = map(Path, sys.argv[1:])
patches = list((repo / 'patches/runtime').glob('0103-*.patch'))
if len(patches) != 1 or not patches[0].is_file() or patches[0].is_symlink():
    sys.exit('stage-alerts: expected one regular 0103 patch')
name = 'dlls/winemac.drv/cocoa_maclook.m'
parts = patches[0].read_text(encoding='utf-8').split(f'diff --git a/{name} b/{name}\n')
if len(parts) != 2 or not parts[1].startswith('new file mode '):
    sys.exit('stage-alerts: missing or ambiguous Cocoa source')
diff = parts[1].split('\ndiff --git ', 1)[0]
source = ''.join(line[1:] for line in diff.splitlines(keepends=True) if line.startswith('+'))


def section(start, end):
    if source.count(start) != 1 or source.count(end) != 1:
        sys.exit('stage-alerts: changed Cocoa boundary: ' + start)
    return source[source.index(start):source.index(end)]


label = section('static NSString* mac_label(', '@implementation WineAlert')
if not label or (wsd / 'FineWineProgressPanel.inc').read_text(encoding='utf-8').count(label) != 1:
    sys.exit('stage-alerts: staged mac_label does not match 0103')
body = section('    - (void) createAlert\n', '    /* As the file panels do:')
if hashlib.sha256(body.encode()).hexdigest() != '5d9a105a4cedaa5f025c4e47c7764b05be5fffb54e7ff4e08bdf63d203b64f60':
    sys.exit('stage-alerts: review changed 0103 alert renderer before staging')
(work / 'FineWineAlertRenderer.inc').write_text('// SPDX-License-Identifier: LGPL-2.1-or-later\n' + body,
                                              encoding='utf-8')
PY
cp "$repo/runtime-extras/mac-host/FineWineAlerts.h" "$repo/scripts/fex-x64/finewine-alert.h" "$work/"
for file in FineWineAlertRenderer.inc FineWineAlerts.h finewine-alert.h; do
    mv -f "$work/$file" "$wsd/$file"
done
