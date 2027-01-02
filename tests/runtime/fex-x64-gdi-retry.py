#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check GDI retries with both WSD buffers held, with and without a resize.

python3 -IB fex-x64-gdi-retry.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
The baseline must also present the unpainted replacement after a blocked draw.
"""

import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, ATTACH, DETACH, SET_TITLE, SET_FRAME = 2, 3, 9, 10, 12, 17
EV_CLOSE = 109
CASES = ('same', 'clean', 'stale', 'painted')


def request(windows, slots, kind, data, send):
    if kind == ATTACH:
        buf, width, height = struct.unpack_from('<III', data)
        require((ATTACH, buf) not in slots, f'duplicate live buffer {buf}')
        slots[ATTACH, buf] = width, height
        return
    if kind == DETACH:
        buf, = struct.unpack('<I', data)
        require((PRESENT, buf) not in slots, f'detached busy buffer {buf}')
        slots.pop((ATTACH, buf), None)
        return
    if kind not in (CREATE, DESTROY, SET_TITLE, SET_FRAME, PRESENT):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE:
        if not data[16:].startswith(b'FWRetry:'):
            return
        name = data[16:].decode('ascii').split(':', 1)[1]
        require(slot not in slots and name in CASES and name not in windows, f'unexpected CREATE {name}')
        slots[slot] = windows[name] = {'events': [], 'held': []}
        return
    if slot not in slots:
        return

    events, held = slots[slot]['events'], slots[slot]['held']
    if kind == PRESENT:
        buf, serial = struct.unpack_from('<IQ', data, 4)
        require((ATTACH, buf) in slots and (PRESENT, buf) not in slots, f'invalid PRESENT {buf}')
        events.append(('present', *slots[ATTACH, buf]))
        if 'ready' in events and 'drained' not in events:
            slots[PRESENT, buf] = serial
            held.append(buf)
            return True
    elif kind == SET_FRAME:
        events.append(('frame', *struct.unpack_from('<II', data, 16)))
    elif kind == SET_TITLE:
        title = data[4:].decode('ascii')
        events.append((title, len(held)) if title == 'release' else title)
        # Keep the second original and any retry busy through the idle drain.
        # The ack title reports receipt of the first close, not another request.
        if title in ('release', 'drained'):
            while held:
                buf = held.pop(0)
                send(wsd['EV_RELEASE'], 'IIQ', buf, 0, slots.pop((PRESENT, buf)))
                if title == 'release':
                    break
        if title != 'ack':
            send(EV_CLOSE, 'I', slot)
    else:
        events.append('destroy')
        slots.pop(slot)


def verify(dpi, baseline, windows, _output):
    # The DPI-unaware guest always draws at 96 DPI. WSD sees physical pixels.
    edge = 256 * dpi // 96
    old, new = (edge, edge), (2 * edge, edge)
    require(set(windows) == set(CASES), f'unexpected windows: {windows}')
    for name in CASES:
        events = windows[name]['events']
        require('ready' in events, f'{name}: missing ready: {events}')
        ready = events.index('ready')
        require(events[:1] == [('frame', *old)] and all(
            e == ('present', *old) for e in events[1:ready]), f'{name}: bad setup: {events}')
        size = old if name == 'same' else new
        want = ['ready', ('present', *old), 'one', ('present', *old), 'two']
        if name != 'clean':
            want.append('blocked')
        if name != 'same':
            want.extend([('frame', *new), 'resized'])
        want.append(('release', 2))
        if name in ('same', 'painted') or (baseline and name == 'stale'):
            want.append(('present', *size))
        want.extend(['ack', 'drained', 'fresh', ('present', *size), 'done', 'destroy'])
        require(events[ready:] == want, f'{name}: want {want}, got {events}')
    stale = 'presented (expected baseline flash)' if baseline else 'quiet'
    return f'same and painted retried before idle; unpainted replacement={stale}; all recovered'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'gdi-retry.exe', [(96,), (144,)], request, verify, libraries=('-lgdi32',))
