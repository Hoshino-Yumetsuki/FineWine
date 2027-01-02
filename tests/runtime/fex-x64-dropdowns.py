#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test AMD64 USER32 and comctl32 v6 dropdowns against a socket-only WSD.

python3 -IB fex-x64-dropdowns.py ROOT --work NEW_SHORT_DIR
The guest switches FINEWINE_MAC_DROPDOWNS itself, not via the launcher.
No host renderer, focus events, input or real prefix.
"""
import struct
from pathlib import Path
from runpy import run_path

wsd = run_path(str(Path(__file__).resolve().with_name('fex-x64-wsd.py')))
require = wsd['require']
CREATE, DESTROY, SET_TITLE = 2, 3, 12
CAP_MENU, EXPORT = 1, 0x46570001
POPUP, END, DONE, READY = 0x46570012, 0x46570013, 0x46570018, 0x46570019
PART = struct.Struct('<Q8I6i')  # fw_menu_part, finewine-menu.h
COMBO_FLAGS = 0x100 | 0x80  # TPM_RETURNCMD | TPM_NONOTIFY
TAGS = [f'FWDropdown:{dll}:{value}' for dll in ('user32', 'comctl32_v6') for value in ('1', '0', 'unset')]


def item(text, flags=0):
    # finewine-menu.h: leaf with no shortcut or icon, padded to four bytes.
    label = text.encode('utf-16-le')
    return struct.pack('<6I', flags, 0, len(label) // 2, 0, 0, 0) + label + bytes(-len(label) % 4)


MENU = item('First', 4) + item('Second') + item('Third')  # First is checked.


def request(cases, slots, kind, data, send):
    if kind == CREATE and data[16:] == b'FWDropdown':
        slot, = struct.unpack_from('<I', data)
        slots[slot] = {}
    elif kind == DESTROY:
        slot, = struct.unpack('<I', data)
        slots.pop(slot, None)
    elif kind == EXPORT:
        cookie, hwnd, slot = struct.unpack('<QII', data)
        if slot in slots:
            slots[slot]['owner'] = (cookie, hwnd)
    elif kind == SET_TITLE:
        slot, = struct.unpack_from('<I', data)
        if slot in slots:
            tag = data[4:].decode('ascii')
            require(tag in TAGS and tag not in cases, f'unexpected tag: {tag}')
            slots[slot]['tag'] = tag
            cases[tag] = {}
    elif kind == POPUP:
        (cookie, hwnd, slot, serial, offset, size, count, dpi, flags,
         x, y, left, top, right, bottom) = PART.unpack_from(data)
        target = slots.get(slot, {})
        require(cookie and hwnd and serial and target.get('owner') == (cookie, hwnd), 'wrong popup owner')
        tag = target.get('tag')
        require(tag in cases and not cases[tag], f'unexpected popup: {tag}')
        require((offset, size, count) == (0, len(MENU), 3) and data[PART.size:] == MENU, f'{tag}: wrong combo items')
        require(flags & COMBO_FLAGS == COMBO_FLAGS and (x, y) == (left, bottom) and left < right and top < bottom,
                f'{tag}: missing TPM_RETURNCMD | TPM_NONOTIFY or invalid combo rectangle')
        cases[tag].update(dpi=dpi, serial=serial, rect=[left, top, right, bottom])
        send(READY, 'QIIII', cookie, hwnd, slot, serial, 0)
        send(DONE, 'QIIII', cookie, hwnd, slot, serial, 3)  # one-based ordinal, not a command ID
    elif kind == END:
        cookie, hwnd, slot, serial, index = struct.unpack('<QIIII', data)
        target = slots.get(slot, {})
        row = cases.get(target.get('tag'), {})
        require(target.get('owner') == (cookie, hwnd) and row.get('serial') == serial and 'end' not in row,
                'unmatched popup end')
        row['end'] = index


def verify(dpi, _baseline, cases, output):
    lines = output.splitlines()
    require(list(cases) == TAGS and len(lines) == len(TAGS), f'missing or unordered cases: {cases}, {lines}')
    for tag, line in zip(TAGS, lines):
        row = cases[tag]
        if tag.endswith(':0'):
            require(not row, f'{tag}: disabled combo published a native menu: {row}')
            expected = 'dropped=1 visible=1 selected=0 changes=0'
        else:
            require(row.get('dpi') == dpi and row.get('end') == 3, f'{tag}: missing or wrong native popup: {row}')
            expected = 'dropped=0 visible=0 selected=2 changes=1'
        require(line == f'{tag} dpi={dpi} {expected}', f'{tag}: expected {expected}, got {line!r}')
    return 'USER32 + comctl32_v6: 1=native 0=visible Wine list unset=native (guest environment)'


if __name__ == '__main__':
    wsd['main'](__file__, __doc__, 'dropdowns.exe', [(96, '--socket-sink-only'), (192, '--socket-sink-only')],
                request, verify, capabilities={96: CAP_MENU, 192: CAP_MENU})
