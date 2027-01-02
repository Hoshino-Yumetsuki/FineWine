#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check that declining a host restore keeps iconic GDI draws off the display.

python3 -IB fex-x64-iconic-restore.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
Only the baseline must present the cropped buffer after the refusal. Neither
runtime may present the same draw without a host restore request.
"""

import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require, PRESENT = wsd['require'], wsd['PRESENT']
CREATE, DESTROY, SHOW, ATTACH, DETACH, SET_TITLE, MINIMIZE = 2, 3, 4, 9, 10, 12, 26
EV_CLOSE, EV_MINIMIZE = 109, 115
NAMES = ('FWIconicDeferred', 'FWIconicControl')
NORMAL = (520, 340)


def request(windows, slots, kind, data, send):
    if kind == ATTACH:
        buf, width, height = struct.unpack_from('<III', data)
        require((ATTACH, buf) not in slots, f'duplicate live buffer {buf}')
        slots[ATTACH, buf] = width, height
        return
    if kind == DETACH:
        buf, = struct.unpack('<I', data)
        slots.pop((ATTACH, buf), None)
        return
    if kind not in (CREATE, DESTROY, SHOW, MINIMIZE, SET_TITLE, PRESENT):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE:
        require(slot not in slots, f'reused live slot {slot}')
        name = data[16:].decode('ascii', 'replace')
        if name not in NAMES:
            return
        require(name not in windows and struct.unpack_from('<II', data, 4) == NORMAL, f'bad CREATE {name}')
        require(all(seq[-1:] == [('DESTROY',)] for seq in windows.values()), 'overlapping test windows')
        windows[name] = []
        slots[slot] = name
    elif slot in slots:
        name = slots[slot]
        events = windows[name]
        if kind == PRESENT:
            buf, = struct.unpack_from('<I', data, 4)
            require((ATTACH, buf) in slots, f'PRESENT without live buffer {buf}')
            events.append(('PRESENT', *slots[ATTACH, buf]))  # Wire sends the matching RELEASE.
        elif kind == SET_TITLE:
            title = data[4:].decode('ascii')
            events.append(title)
            if title == 'minimized' and name == NAMES[0]:
                send(EV_MINIMIZE, 'II', slot, 0)
            send(EV_CLOSE, 'I', slot)
        elif kind in (SHOW, MINIMIZE):
            events.append(('SHOW' if kind == SHOW else 'MINIMIZE', struct.unpack('<II', data)[1]))
        else:
            events.append(('DESTROY',))
            del slots[slot]


def verify(_dpi, baseline, windows, _output):
    require(tuple(windows) == NAMES, f'unexpected windows: {windows}')
    normal = ('PRESENT', *NORMAL)
    for name, events in windows.items():
        deferred = name == NAMES[0]
        want = [('SHOW', 2), normal, 'blue', ('MINIMIZE', 1), 'minimized', 'refused' if deferred else 'control']
        if baseline and deferred:
            want.append(('PRESENT', 256, 128))
        want.extend(['drawn', 'allow'])
        # The host request can already have cleared the driver's minimized flag.
        # The guest-only control must always send its own restore.
        if not deferred or ('MINIMIZE', 0) in events:
            want.append(('MINIMIZE', 0))
        want.extend(['restored', normal, 'green'])
        require(events in (want + [('DESTROY',)], want + [('SHOW', 0), ('DESTROY',)]),
                f'{name}: expected {want} then teardown, got {events}')
    early = '256x128 (expected baseline flash)' if baseline else 'quiet'
    return f'deferred={early} control=quiet both restored at 520x340'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'iconic-restore.exe', [(96,)], request, verify, libraries=('-lgdi32',))
