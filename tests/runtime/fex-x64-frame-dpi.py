#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run the AMD64 Wine frame probe against a socket-only WSD, never Cocoa.

python3 -IB fex-x64-frame-dpi.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
ROOT is the packaged fex-darwin-x64 directory. --baseline requires the exact old
2x failure, not a crash, an arbitrary nonzero exit, or a missing observation.
"""

from pathlib import Path
from runpy import run_path
import struct


wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, SET_TITLE, SET_FRAME = 2, 3, 12, 17
EV_FRAME = 114
TAGS = [f'FWFrame:{window}{pump}:{op}' for window in 'USP' for pump in 'USP' for op in ('move', 'size')]


def vector(tag):
    # The unaware window needs representable edges. Odd monitor pixels on
    # aware windows expose a lossy round trip via a 96-DPI pump, too.
    if tag.endswith(':move'):
        return [-40, 118, 400, 240]
    return [238, 154, 606, 334] if tag.startswith('FWFrame:U') else [239, 155, 607, 335]


def request(frames, slots, kind, data, send):
    if kind not in (CREATE, DESTROY, SET_TITLE, SET_FRAME):
        return
    slot, = struct.unpack_from('<I', data)
    if kind == CREATE and data[16:] == b'FWFrameDpi':
        require(struct.unpack_from('<II', data, 4) == (400, 240), 'unexpected starting size')
        slots[slot] = None
    elif kind == DESTROY:
        slots.pop(slot, None)
    elif slot in slots and kind == SET_TITLE:
        tag = data[4:].decode('ascii')
        require(tag in TAGS and tag not in frames, f'unexpected tag: {tag}')
        slots[slot] = tag
        frames[tag] = {'sent': vector(tag), 'echo': []}
        send(EV_FRAME, 'IIiiII', slot, 3, *frames[tag]['sent'])
    elif kind == SET_FRAME and slots.get(slot):
        frames[slots[slot]]['echo'].append(list(struct.unpack_from('<IiiII', data, 4)))


def verify(dpi, baseline, frames, output):
    lines = output.splitlines()
    require(list(frames) == TAGS and len(lines) == len(TAGS) + 1, 'missing, duplicate or unordered cases')
    require(lines[-1] == f'FWFrame AMD64 dpi={dpi} callback-context=ok pump-restored=ok', 'guest did not finish')
    doubles = 0
    for tag, line in zip(TAGS, lines):
        name, *fields = line.split()
        require(name == tag and len(fields) == 13, line)
        flags, *numbers = map(int, fields)
        before, after, physical = numbers[:4], numbers[4:8], numbers[8:]
        window, pump = tag.split(':')[1]
        move = tag.endswith(':move')
        expected = vector(tag)
        echo = []
        if baseline and dpi == 192 and pump == 'U':
            doubles += 1
            x, y, w, h = expected
            expected = [2 * x, 2 * y, w, h] if move else [2 * x, 2 * y, 2 * w, 2 * h]
            echo = [[1 if move else 3, *expected]]
        logical = [n * 96 // dpi for n in expected] if window == 'U' else expected
        required = 0x214  # SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER
        require((flags & (required | 3)) == (required | int(move)), f'{tag}: unexpected flags {flags:#x}')
        count = 2 if move else 4  # cx/cy are ignored with SWP_NOSIZE
        require(before[:count] == logical[:count] and after == logical and physical == expected
                and frames[tag]['echo'] == echo,
                f'{tag}: want callback {logical}, physical {expected}, echo {echo}; got {line}, {frames[tag]}')
    return (f'cases={len(frames)} correct={len(TAGS)-doubles} expected-2x={doubles} '
            f'echoes={sum(len(row["echo"]) for row in frames.values())} contexts=ok')


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'frame.exe', [(96, '96'), (192, '192')], request, verify)
