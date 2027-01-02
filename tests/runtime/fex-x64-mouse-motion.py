#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check standalone WM_INPUT and WM_MOUSEMOVE against a private WSD, not the host cursor.

python3 -IB fex-x64-mouse-motion.py ROOT [--baseline PRE_0039_ROOT] --work NEW_SHORT_DIR
"""

from pathlib import Path
from runpy import run_path
import struct
import time


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, SHOW, RELATIVE_MOUSE, TITLE = 2, 3, 4, 8, 12
EV_BUTTON, EV_MOTION, EV_RELATIVE, EV_FOCUS, EV_CLOSE = 103, 104, 105, 107, 109
PHASES = ['free', 'down', 'held', 'up', 'released', 'fraction', 'absolute']
DELTAS = {'free': [(7, -3), (2, 1), (-1, 6)], 'held': [(4, 6), (-2, 1)],
          'released': [(9, -2)], 'fraction': [(0.25, 0.5)] * 4}


def request(cases, slots, kind, data, send):
    if kind not in (CREATE, DESTROY, SHOW, RELATIVE_MOUSE, TITLE):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE and data[16:] == b'FWMotion':
        slots[slot] = True
        cases.update(sequence=[], capture=[])
    elif slot not in slots:
        return
    elif kind == DESTROY:
        del slots[slot]
    elif kind == SHOW and data[4]:
        send(EV_FOCUS, 'II', slot, 1)
    elif kind == RELATIVE_MOUSE:
        cases['capture'].append(data[4])
    elif kind == TITLE:
        phase = data[4:].decode('ascii')
        cases['sequence'].append(phase)
        require(cases['sequence'] == PHASES[:len(cases['sequence'])], f'unexpected phase: {phase}')
        if phase in ('down', 'up'):
            send(EV_BUTTON, 'IIIIffQ', slot, 0, int(phase == 'down'), 0, 304., 224., time.monotonic_ns())
        elif phase == 'absolute':
            # A post-warp sample in window pixels, not a stale warp echo.
            send(EV_MOTION, 'IIffQ', slot, 0, 340., 250., time.monotonic_ns())
        else:
            for dx, dy in DELTAS[phase]:
                send(EV_RELATIVE, 'IIffQ', slot, 0, dx, dy, time.monotonic_ns())
        # A non-mouse marker does not flush win32u's pending mouse motion.
        send(EV_CLOSE, 'I', slot)


def verify(dpi, baseline, cases, output):
    require(cases == {'sequence': PHASES, 'capture': [1, 0]}, f'capture or ordering mismatch: {cases!r}')
    rows = [tuple(map(int, line.split())) for line in output.splitlines()]
    require(len(rows) == len(PHASES) and all(len(r) == 9 and r[0] == i for i, r in enumerate(rows)), output)
    raw = [r[2:5] for r in rows[:-1]]  # Nonzero WM_INPUT count and signed totals before the next phase.
    none = (0, 0, 0)
    if baseline:
        require(raw == [none, (1, 8, 4), none, (1, 2, 7), none, none], f'old deferral not reproduced: {raw}')
    else:
        # Four quarter/half-pixel samples produce (0,1) then (1,1), without losing fractions.
        require(raw == [(3, 8, 4), none, (2, 2, 7), none, (1, 9, -2), (2, 1, 2)], f'lost or deferred: {raw}')
        # The probe is DPI unaware. The window origin is logical; WSD offsets are physical.
        require(rows[-1][-2:] == (96 + 340 * 96 // dpi, 96 + 250 * 96 // dpi), f'absolute move: {rows[-1]}')
        if dpi == 96:
            require(all(rows[i][1] for i in (0, 2, 4, 5, 6)), f'missing WM_MOUSEMOVE: {rows}')
            require([r[5:7] for r in rows] == [(int(i == 1), int(i == 3)) for i in range(7)], 'button order')
        else:
            require(all(r[1] == r[5] == r[6] == 0 for r in rows), f'RIDEV_NOLEGACY: {rows}')
    return f'nonzero WM_INPUT per phase: {[r[0] for r in raw]}'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'motion.exe', [(96,), (192, 'no-legacy')], request, verify)
