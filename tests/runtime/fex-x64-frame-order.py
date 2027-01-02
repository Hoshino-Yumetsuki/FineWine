#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check ordering of native geometry vs a newer guest move or resize.

fex-x64-frame-order.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIRECTORY
Old peers never append a serial. The negative control must exhibit both stale
components while still accepting a subsequent real native placement.
"""
from pathlib import Path
from runpy import run_path
import struct


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, TITLE, SET_FRAME, EV_FRAME, ORDER = 2, 3, 12, 17, 114, 0x2000
MOVE, SIZE = 1, 2
CURRENT = (160, 120, 500, 300)
LATE = {'late-move': (94, 64, 400, 240), 'late-size': (80, 60, 420, 248)}


def request(cases, slots, kind, data, send):
    if kind not in (CREATE, DESTROY, TITLE, SET_FRAME):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE and data[16:] == b'FWOrder':
        slots[slot] = []
    elif kind == DESTROY:
        slots.pop(slot, None)
    elif slot in slots and kind == SET_FRAME:
        require(len(data) in (24, 32), 'unexpected frame payload')
        serial = int.from_bytes(data[24:], 'little') if len(data) == 32 else None
        slots[slot].append((struct.unpack_from('<I', data, 4)[0], serial))
    elif slot in slots and kind == TITLE:
        name = data[4:].decode('ascii')
        requests = slots[slot]
        require(name not in cases and len(requests) == 2, f'{name}: extra echo or missing request: {requests}')
        cases[name] = requests.copy()
        serial = requests[0 if name in LATE else 1][1]
        send(EV_FRAME, 'IIiiII' + ('Q' if serial is not None else ''), slot, MOVE | SIZE,
             *LATE.get(name, CURRENT), *([serial] if serial is not None else []))


def verify(dpi, baseline, cases, output):
    want = {'late-move': (94, 64, 606, 334), 'new-after-size': CURRENT,
            'late-size': (234, 152, 420, 248), 'new-after-move': CURRENT}
    if baseline:
        want.update(LATE)
    require(list(cases) == list(want), f'missing frame observations: {cases!r}')
    previous = 0
    for tag in LATE:
        messages = cases[tag]
        require([f for f, _ in messages] == [MOVE, SIZE if tag == 'late-move' else MOVE], tag)
        for _, serial in messages:
            if baseline:
                require(serial is None, 'old baseline already negotiated serials')
            else:
                require(serial is not None and serial > previous, f'{tag}: missing or reused serial')
                previous = serial
    require(output.splitlines() == [f'{tag} {x} {y} {w} {h}' for tag, (x, y, w, h) in want.items()], output)
    return f'dpi={dpi} stale-components={2 if baseline else 0} fresh=2 echoes=0'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'order.exe', [(96, '96'), (192, '192')], request, verify,
                capabilities={96: ORDER, 192: ORDER})
