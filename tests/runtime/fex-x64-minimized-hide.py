#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check how packaged AMD64 Wine hides minimized windows, without Cocoa.

python3 -IB fex-x64-minimized-hide.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
ROOT is the packaged fex-darwin-x64 directory. The baseline must send exactly
one extra restore before hiding the minimized popup. Both controls must pass.
"""

from pathlib import Path
from runpy import run_path
import struct


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, SHOW, MINIMIZE = 2, 3, 4, 26
TITLED, MINIATURIZABLE, BORDERLESS = 1, 8, 16
POPUP, RESTORE, DOCK = 'FWMinHide:popup', 'FWMinHide:restore', 'FWMinHide:dock'
STYLES = {POPUP: BORDERLESS, RESTORE: BORDERLESS, DOCK: TITLED | MINIATURIZABLE}
TITLES = {name.encode('ascii'): name for name in STYLES}


def request(windows, slots, kind, data, _send):
    if kind not in (CREATE, DESTROY, SHOW, MINIMIZE):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE:
        require(slot not in slots, f'reused live slot {slot}')
        name = TITLES.get(data[16:])
        if name is None:
            return
        require(name not in windows, f'duplicate CREATE for {name}')
        require(all(row['events'][-1:] == ['DESTROY'] for row in windows.values()),
                f'{name}: CREATE before previous DESTROY: {windows}')
        style, = struct.unpack_from('<I', data, 12)
        slots[slot] = windows[name] = {'style': style, 'events': []}
    elif slot in slots:
        if kind == DESTROY:
            require(len(data) == 4, f'bad DESTROY size {len(data)}')
            slots.pop(slot)['events'].append('DESTROY')
        else:
            _, value = struct.unpack('<II', data)
            op = 'SHOW' if kind == SHOW else 'MIN'
            slots[slot]['events'].append(f'{op}{value}')


def verify(_dpi, baseline, windows, output):
    expected = ''.join(f'{name} PASS\n' for name in STYLES)
    require(output == expected, f'guest: want {expected!r}, got {output!r}')
    require(list(windows) == list(STYLES), f'CREATE: want {list(STYLES)}, got {list(windows)}')
    popup = ['SHOW2', 'MIN1']
    if baseline:
        popup.append('MIN0')
    popup.extend(['SHOW0', 'SHOW2'])
    for name, row in windows.items():
        style = row['style']
        require(style & (TITLED | MINIATURIZABLE | BORDERLESS) == STYLES[name],
                f'{name}: want frame bits {STYLES[name]:#x}, got style {style:#x}')
        if name == POPUP:
            # Destroying a visible window may first hide it. Do not allow any
            # extra restore, including one deferred until the second show.
            allowed = (popup + ['DESTROY'], popup + ['SHOW0', 'DESTROY'])
        else:
            allowed = (['SHOW2', 'MIN1', 'MIN0', 'SHOW0', 'DESTROY'],)
        require(row['events'] in allowed, f'{name}: want {allowed}, got {row["events"]}')
    return ' '.join(f'{name}={",".join(row["events"])}' for name, row in windows.items())


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'fex-x64-minimized-hide.exe', [(96,)], request, verify)
