#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check that showing, resizing and moving untouched content do not present it.

python3 -IB fex-x64-first-paint.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
"""

import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, SHOW, ATTACH, DETACH, SET_TITLE, SET_FRAME, EV_CLOSE = 2, 3, 4, 9, 10, 12, 17, 109
NAME = 'FWFirstPaint'
MOVE = 'FWChildMove'
OLD, MIDDLE, NEW = (256, 256), (512, 256), (768, 256)


def request(windows, slots, kind, data, send):
    if kind not in (CREATE, DESTROY, SHOW, ATTACH, DETACH, SET_TITLE, SET_FRAME, PRESENT):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == ATTACH:
        require((ATTACH, slot) not in slots, f'duplicate live buffer {slot}')
        slots[ATTACH, slot] = struct.unpack_from('<II', data, 4)
    elif kind == DETACH:
        slots.pop((ATTACH, slot), None)
    elif kind == CREATE:
        name = data[16:].decode('ascii', 'replace')
        if name in (NAME, MOVE):
            require(name not in windows and struct.unpack_from('<II', data, 4) == OLD, f'unexpected CREATE {name}')
            slots[slot] = windows[name] = []
    elif slot in slots:
        if kind == PRESENT:
            buf, = struct.unpack_from('<I', data, 4)
            require((ATTACH, buf) in slots, f'PRESENT without live buffer {buf}')
            slots[slot].append(('present', *slots[ATTACH, buf]))
        elif kind == SET_FRAME:
            slots[slot].append(('frame', *struct.unpack_from('<IiiII', data, 4)))
        elif kind == SHOW:
            slots[slot].append(('show', struct.unpack('<II', data)[1]))
        elif kind == SET_TITLE:
            slots[slot].append(data[4:].decode('ascii'))
            send(EV_CLOSE, 'I', slot)
        else:
            slots.pop(slot).append('destroy')


def expect(windows, name, want):
    events = windows.get(name, [])
    require(events in (want + ['destroy'], want + [('show', 0), 'destroy']),
            f'{name}: want {want} then teardown, got {events}')


def verify(_dpi, baseline, windows, _output):
    opened = [('frame', 1, 0, 0, *OLD), ('show', 2)]
    want = opened.copy()
    want.extend([('present', *OLD), 'ready', ('present', *OLD)] if baseline else ['ready'])
    want.extend([('frame', 2, 0, 0, *MIDDLE), 'resized'])
    if baseline:
        want.append(('present', *MIDDLE))
    want.append(('frame', 2, 0, 0, *NEW))
    if baseline:
        want.append(('present', *NEW))
    want.extend(['untouched', ('present', *NEW), 'white', ('present', *NEW), 'rekeyed'])
    expect(windows, NAME, want)

    present = ('present', *OLD)
    want = opened + ['move-ready']
    if baseline:
        want.append(present)
    want.extend(['untouched-move', present, 'painted', present, 'painted-move'])
    expect(windows, MOVE, want)

    early = 'four presents (expected baseline)' if baseline else 'quiet'
    move = 'one present (expected baseline)' if baseline else 'quiet'
    return f'before first draw={early} white=768x256 rekeyed=768x256 untouched-move={move} painted-move=green'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'first-paint.exe', [(96,)], request, verify, libraries=('-lgdi32',))
