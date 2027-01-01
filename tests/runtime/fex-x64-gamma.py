#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check a real AMD64 display DC against legacy and gamma-aware socket sinks. No host display."""
import runpy
import struct
from pathlib import Path


wsd = runpy.run_path(str(Path(__file__).with_name('fex-x64-wsd.py')))
require = wsd['require']
GAMMA = 0x465700d0
CAP_GAMMA = 0x1000


def request(cases, slots, kind, data, _send):
    if kind != GAMMA:
        return
    require(len(data) == 1536, f'invalid gamma payload: {len(data)}')
    samples = struct.unpack('<768H', data)
    expected = (250, 249, 248) if not cases else (257, 257, 257)
    require(samples == tuple(i * step for step in expected for i in range(256)), 'invalid gamma sample')
    require(len(cases) < 2, 'unexpected duplicate gamma message')
    cases[str(len(cases))] = expected


def verify(dpi, baseline, cases, output):
    require(output == 'Win32 gamma: PASS\n', f'guest: {output!r}')
    expected = 2 if dpi == 192 and not baseline else 0
    require(len(cases) == expected, f'expected {expected} ramp messages, got {len(cases)}')
    return f'valid and identity ramps={len(cases)}, rejected flat ramp, readback OK'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'fex-x64-gamma.exe', [(96, '--socket-sink-only'), (192, '--socket-sink-only')],
                request, verify, capabilities={192: CAP_GAMMA}, libraries=('-lgdi32',))
