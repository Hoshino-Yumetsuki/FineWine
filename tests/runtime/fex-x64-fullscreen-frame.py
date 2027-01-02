#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check fullscreen exit geometry in packaged AMD64 Wine without Cocoa.

python3 -IB fex-x64-fullscreen-frame.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
ROOT is the packaged fex-darwin-x64 directory. The baseline must lose exactly
one changed SET_FRAME on fullscreen exit, with correct USER32 rectangles.
"""

from pathlib import Path
from runpy import run_path
import struct


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, SHOW, FULLSCREEN, SET_FRAME = 2, 3, 4, 5, 17
MOVE, SIZE = 1, 2
TITLED, MINIATURIZABLE, BORDERLESS = 1, 8, 16
ORIGINAL, SCREEN, TARGET = (80, 60, 400, 240), (0, 0, 2560, 1600), (239, 155, 607, 335)
DIRECT, SAME, CHANGED = 'FWFullscreen:direct', 'FWFullscreen:same', 'FWFullscreen:changed'
CASES = {DIRECT: (ORIGINAL, TARGET), SAME: (ORIGINAL, SCREEN, ORIGINAL), CHANGED: (ORIGINAL, SCREEN, TARGET)}
TITLES = {name.encode('ascii'): name for name in CASES}


def request(windows, slots, kind, data, _send):
    if kind not in (CREATE, DESTROY, SHOW, FULLSCREEN, SET_FRAME):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE:
        require(slot not in slots, f'reused live slot {slot}')
        name = TITLES.get(data[16:])
        if name is None:
            return
        require(name not in windows, f'duplicate CREATE for {name}')
        require(all(events and events[-1] == ('DESTROY',) for events in windows.values()),
                f'{name}: CREATE before previous DESTROY: {windows}')
        width, height, style = struct.unpack_from('<III', data, 4)
        require((width, height) == ORIGINAL[2:], f'{name}: CREATE size {width}x{height}')
        require(style & (TITLED | MINIATURIZABLE | BORDERLESS) == BORDERLESS, f'{name}: style {style:#x}')
        slots[slot] = windows[name] = []
    elif slot in slots:
        if kind == DESTROY:
            require(len(data) == 4, f'bad DESTROY size {len(data)}')
            slots.pop(slot).append(('DESTROY',))
        elif kind == SET_FRAME:
            _, flags, x, y, width, height = struct.unpack('<IIiiII', data)
            slots[slot].append(('SET_FRAME', flags, x, y, width, height))
        else:
            _, value = struct.unpack('<II', data)
            slots[slot].append(('SHOW' if kind == SHOW else 'FULLSCREEN', value))


def verify(_dpi, baseline, windows, output):
    expected = [f'{name} {x} {y} {w} {h}' for name, rects in CASES.items() for x, y, w, h in rects]
    require(output.splitlines() == expected, f'GetWindowRect: want {expected}, got {output!r}')
    require(list(windows) == list(CASES), f'CREATE: want {list(CASES)}, got {list(windows)}')
    for name, events in windows.items():
        # CREATE supplies the size. Only the origin needs an initial SET_FRAME.
        want = [('SET_FRAME', MOVE, *ORIGINAL), ('SHOW', 2)]
        if name != DIRECT:
            want.extend([('FULLSCREEN', 1), ('FULLSCREEN', 0)])
        # Returning to the cached rectangle needs no native move or resize.
        if name == DIRECT or (name == CHANGED and not baseline):
            want.append(('SET_FRAME', MOVE | SIZE, *TARGET))
        # DestroyWindow may hide the popup first.
        require(events in (want + [('DESTROY',)], want + [('SHOW', 0), ('DESTROY',)]),
                f'{name}: want {want} then teardown, got {events}')
    return f'GetWindowRect=ok direct=ok same=ok changed={windows[CHANGED]}'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'fullscreen-frame.exe', [(96, '96'), (192, '192')], request, verify)
