#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check fullscreen GDI buffers and exit geometry in packaged AMD64 Wine without Cocoa.

python3 -IB fex-x64-fullscreen-frame.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
ROOT is the packaged fex-darwin-x64 directory. The baseline must lose exactly
one changed SET_FRAME on fullscreen exit, with correct USER32 rectangles.
"""

from pathlib import Path
from runpy import run_path
import struct


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, SHOW, FULLSCREEN, ATTACH, DETACH, SET_TITLE, SET_FRAME = 2, 3, 4, 5, 9, 10, 12, 17
MOVE, SIZE = 1, 2
TITLED, MINIATURIZABLE, BORDERLESS = 1, 8, 16
ORIGINAL, SCREEN, TARGET = (80, 60, 400, 240), (0, 0, 2560, 1600), (239, 155, 607, 335)
DIRECT, SAME, CHANGED = 'FWFullscreen:direct', 'FWFullscreen:same', 'FWFullscreen:changed'
CASES = {DIRECT: (ORIGINAL, TARGET), SAME: (ORIGINAL, SCREEN, ORIGINAL), CHANGED: (ORIGINAL, SCREEN, TARGET)}
DRAW, DONE = ('TITLE', 'FWFullscreen:draw'), ('TITLE', 'FWFullscreen:done')
TITLES = {name.encode('ascii'): name for name in CASES}


def request(windows, slots, kind, data, _send):
    # Buffer IDs and window slots have independent lifetimes on a connection.
    if kind == ATTACH:
        buf, width, height = struct.unpack_from('<III', data)
        require((ATTACH, buf) not in slots, f'duplicate live buffer {buf}')
        slots[ATTACH, buf] = (width, height)
        return
    if kind == DETACH:
        buf, = struct.unpack('<I', data)
        slots.pop((ATTACH, buf), None)
        return
    if kind not in (CREATE, DESTROY, SHOW, FULLSCREEN, SET_FRAME, PRESENT, SET_TITLE):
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
        if kind == PRESENT:
            buf, = struct.unpack_from('<I', data, 4)
            require((ATTACH, buf) in slots, f'PRESENT without live buffer {buf}')
            slots[slot].append(('PRESENT', *slots[ATTACH, buf]))
        elif kind == SET_TITLE:
            slots[slot].append(('TITLE', data[4:].decode('utf-8')))
        elif kind == DESTROY:
            require(len(data) == 4, f'bad DESTROY size {len(data)}')
            slots.pop(slot).append(('DESTROY',))
        elif kind == SET_FRAME:
            _, flags, x, y, width, height = struct.unpack('<IIiiII', data)
            slots[slot].append(('SET_FRAME', flags, x, y, width, height))
        else:
            _, value = struct.unpack('<II', data)
            slots[slot].append(('SHOW' if kind == SHOW else 'FULLSCREEN', value))


def check_presents(name, events, baseline):
    size = ORIGINAL[2:]
    presented = False
    for event in events:
        if event[0] == 'FULLSCREEN':
            size = SCREEN[2:] if event[1] and not baseline else ORIGINAL[2:]
        elif event[0] == 'SET_FRAME':
            size = event[-2:]
        elif event == DRAW:
            presented = False
        elif event == DONE:
            require(presented, f'{name}: no PRESENT for draw at {size}')
        elif event[0] == 'PRESENT':
            require(event[1:] == size, f'{name}: want PRESENT {size}, got {event[1:]}')
            presented = True


def verify(_dpi, baseline, windows, output):
    expected = [f'{name} {x} {y} {w} {h}' for name, rects in CASES.items() for x, y, w, h in rects]
    require(output.splitlines() == expected, f'GetWindowRect: want {expected}, got {output!r}')
    require(list(windows) == list(CASES), f'CREATE: want {list(CASES)}, got {list(windows)}')
    for name, events in windows.items():
        # CREATE supplies the size. Only the origin needs an initial SET_FRAME.
        want = [('SET_FRAME', MOVE, *ORIGINAL), ('SHOW', 2), DRAW, DONE]
        if name != DIRECT:
            want.extend([('FULLSCREEN', 1), DRAW, DONE, ('FULLSCREEN', 0)])
        # Returning to the cached rectangle needs no native move or resize.
        if name == DIRECT or (name == CHANGED and not baseline):
            want.append(('SET_FRAME', MOVE | SIZE, *TARGET))
        want.extend([DRAW, DONE])
        # DestroyWindow may hide the popup first.
        controls = [event for event in events if event[0] != 'PRESENT']
        require(controls in (want + [('DESTROY',)], want + [('SHOW', 0), ('DESTROY',)]),
                f'{name}: want {want} then teardown, got {events}')
        check_presents(name, events, baseline)
    return f'GetWindowRect=ok direct=ok same=ok changed={windows[CHANGED]}'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'fullscreen-frame.exe', [(96, '96'), (192, '192')], request, verify,
                libraries=('-lgdi32',))
