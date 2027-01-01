#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise real AMD64 paint, badge and progress messages against a headless peer.

python3 -IB fex-x64-native-shell.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
Does not start AppKit. Pair with tests/winemac/fex-native-shell.sh and fex-dock.sh.
"""
from pathlib import Path
from runpy import run_path
import struct

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
STATIC, SHELL, DOCK, LIVE = 0x80, 0x200, 0x20, 0x400
DRAW, PIXELS = 0x46570080, 0x46570081
UPDATE, REPLY = 0x465700b0, 0x465700b1
BADGE, CLEAR, PROGRESS, EXPORT = 0x465700a0, 0x465700a1, 0x46570060, 0x46570001


def request(cases, slots, kind, data, send):
    if kind == DRAW:
        token, = struct.unpack_from('<Q', data)
        send(PIXELS, 'QII', token, 0, 0)  # no static renderer; let Wine fall back
    elif kind == 2 and data[16:] == b'Shell109':
        slot, = struct.unpack_from('<I', data)
        slots[slot] = None
    elif kind == EXPORT:
        cookie, hwnd, slot = struct.unpack('<QII', data)
        if slot in slots:
            slots[slot] = (cookie, hwnd)
    elif kind == UPDATE:
        require(len(data) == 328, 'malformed control')
        serial, cookie, owner, slot, x, y, w, h, hwnd, control, state, value = struct.unpack_from('<QQIIiiiiIIIi', data)
        accepted = slots.get(slot) == (cookie, owner)
        if accepted:
            title = data[68:324].decode('utf-16-le').split('\0')[0]
            cases.setdefault('live', []).append([control, title, state, value, x, y, w, h, hwnd])
        if serial:
            send(REPLY, 'QQ', serial, int(accepted))
    elif kind in (BADGE, CLEAR):
        cookie, owner, slot, w, h = struct.unpack('<QIIII', data)
        require(slots.get(slot) == (cookie, owner), 'wrong badge root')
        require((w and h) if kind == BADGE else not (w or h), 'wrong badge dimensions')
        cases.setdefault('badge', []).append('set' if kind == BADGE else 'clear')
    elif kind == PROGRESS:
        owner, state, value = struct.unpack('<III', data)
        if any(root and root[1] == owner for root in slots.values()):
            cases.setdefault('progress', []).append([state, value])
    elif kind == 3:
        slot, = struct.unpack('<I', data)
        slots.pop(slot, None)


def verify(dpi, baseline, cases, output):
    require(output.strip() == 'native-shell guest PASS', 'guest failed')
    active = dpi == 96
    require(cases.get('progress', []) == ([[2, 2500], [0, 0]] if active else []), 'progress gate failed')
    enabled = active and not baseline
    require(cases.get('badge', []) == (['set', 'clear'] if enabled else []), 'badge gate failed')
    changes = cases.get('live', [])
    if not enabled:
        require(not changes, 'legacy/disabled guest sent live operations')
        return 'legacy or disabled: normal paint path'
    kinds = {e[0] for e in changes}
    require(kinds == set(range(6)), f'expected five control types and teardown, got {kinds}')
    require(any(e[0] == 1 and e[1] == '&Open && 中' for e in changes), 'missing original title')
    require(any(e[0] == 1 and e[1] == 'Changed' and e[4:6] == [35, 12] for e in changes), 'button relayout failed')
    require(any(e[0] == 2 and e[2] & 0x10 for e in changes), 'missing checked state')
    for control, value in ((4, 41), (5, 67)):
        require(any(e[0] == control and e[3] == value for e in changes), f'missing update {control}:{value}')
    require({e[8] for e in changes if not e[0]} == {e[8] for e in changes if e[0]}, 'leaked control')
    return 'five live controls, state, Unicode, relayout, teardown, badge and progress'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'native-shell.exe', [(96, '1'), (144, '0'), (192, '1')], request, verify,
                capabilities={96: STATIC | SHELL | DOCK | LIVE, 144: STATIC | LIVE, 192: STATIC},
                libraries=('-lcomctl32', '-lole32', '-luuid'))
