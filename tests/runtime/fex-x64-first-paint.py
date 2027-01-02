#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check that a color-key popup first presents on a draw, not on show or resize.

python3 -IB fex-x64-first-paint.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
"""

import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, SHOW, ATTACH, DETACH, SET_TITLE, SET_FRAME, EV_CLOSE = 2, 3, 4, 9, 10, 12, 17, 109
NAME = 'FWFirstPaint'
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
        if data[16:] == NAME.encode():
            require(NAME not in windows and struct.unpack_from('<II', data, 4) == OLD, 'unexpected CREATE')
            slots[slot] = windows[NAME] = []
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


def verify(_dpi, baseline, windows, _output):
    events = windows.get(NAME, [])
    want = [('frame', 1, 0, 0, *OLD), ('show', 2)]
    want.extend([('present', *OLD), 'ready', ('present', *OLD)] if baseline else ['ready'])
    want.extend([('frame', 2, 0, 0, *MIDDLE), 'resized'])
    if baseline:
        want.append(('present', *MIDDLE))
    want.append(('frame', 2, 0, 0, *NEW))
    if baseline:
        want.append(('present', *NEW))
    want.extend(['untouched', ('present', *NEW), 'white', ('present', *NEW), 'rekeyed'])
    require(events in (want + ['destroy'], want + [('show', 0), 'destroy']), f'want {want} then teardown, got {events}')
    early = 'four presents (expected baseline)' if baseline else 'quiet'
    return f'before first draw={early} white=768x256 rekeyed=768x256'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'first-paint.exe', [(96,)], request, verify, libraries=('-lgdi32',))
