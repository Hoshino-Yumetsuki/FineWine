#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check that a new GDI target presents retained content before the next draw.

python3 -IB fex-x64-retained-frame.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
The baseline must omit only the no-redraw PRESENT. Both runs must present the
initial draw and the partial update, with no duplicates for unchanged targets.
"""

import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, SHOW, ATTACH, DETACH, SET_TITLE, SET_FRAME, SET_MODE = 2, 3, 4, 9, 10, 12, 17, 35
EV_CLOSE = 109
NAME = 'FWRetained'
OLD, NEW = (512, 256), (1024, 512)


def request(windows, slots, kind, data, send):
    if kind == SET_MODE and NAME in windows:
        raise ValueError('expected an emulated mode change, got a WSD display request')
    if kind == ATTACH:
        buf, width, height = struct.unpack_from('<III', data)
        require((ATTACH, buf) not in slots, f'duplicate live buffer {buf}')
        slots[ATTACH, buf] = (width, height)
        return
    if kind == DETACH:
        buf, = struct.unpack('<I', data)
        slots.pop((ATTACH, buf), None)
        return
    if kind not in (CREATE, DESTROY, SHOW, SET_TITLE, SET_FRAME, PRESENT):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE:
        require(slot not in slots, f'reused live slot {slot}')
        if data[16:] != NAME.encode():
            return
        require(NAME not in windows and struct.unpack_from('<II', data, 4) == OLD, 'unexpected CREATE')
        slots[slot] = windows[NAME] = []
    elif slot in slots:
        if kind == PRESENT:
            buf, = struct.unpack_from('<I', data, 4)
            require((ATTACH, buf) in slots, f'PRESENT without live buffer {buf}')
            slots[slot].append(('PRESENT', *slots[ATTACH, buf]))
        elif kind == SET_FRAME:
            slots[slot].append(('SET_FRAME', *struct.unpack_from('<IiiII', data, 4)))
        elif kind == SET_TITLE:
            slots[slot].append(data[4:].decode('ascii'))
            send(EV_CLOSE, 'I', slot)
        elif kind == SHOW:
            slots[slot].append(('SHOW', struct.unpack('<II', data)[1]))
        else:
            slots.pop(slot).append(('DESTROY',))


def verify(_dpi, baseline, windows, _output):
    events = windows.get(NAME, [])
    require(events[:2] == [('SET_FRAME', 1, 128, 128, *OLD), ('SHOW', 2)] and 'ready' in events,
            f'bad initial geometry or missing ready: {events}')
    ready = events.index('ready')
    require(all(event == ('PRESENT', *OLD) for event in events[2:ready]), f'unexpected setup: {events}')
    # Compare one ordered stream: a correct size before SET_FRAME or only
    # after the partial draw cannot count as the retained frame.
    want = [('PRESENT', *OLD), 'base', 'control', ('SET_FRAME', 3, 256, 256, *NEW)]
    if not baseline:
        want.append(('PRESENT', *NEW))
    want.extend(['untouched', 'repeat', ('PRESENT', *NEW), 'partial'])
    require(events[ready + 1:] in (want + [('DESTROY',)], want + [('SHOW', 0), ('DESTROY',)]),
            f'expected {want} then teardown, got {events}')
    retained = 'missing (expected baseline loss)' if baseline else '1024x512'
    return f'base=512x256 retained={retained} unchanged=quiet partial=1024x512'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'retained-frame.exe', [(192,)], request, verify,
                libraries=('-lgdi32', '-ladvapi32'), emulate_modeset=True)
