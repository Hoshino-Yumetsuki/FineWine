#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Forward the guest's HELLOs to a read-only Cocoa helper. No desktop or game.

fex-x64-modes.py OLD_ROOT NEW_ROOT --bin PROBES --work NEW_LOG_DIR
The probe directory contains before, after (fex-mode-hello.m) and modes.exe.
"""
import argparse
import asyncio
import hashlib
import os
from pathlib import Path
from runpy import run_path
import select
import signal
import struct
import subprocess
import tempfile

wsd = run_path(str(Path(__file__).with_name('fex-x64-wsd.py')))
require = wsd['require']
QUERY, MODES, CAP, SET_MODE = 0x46574331, 0x46574d31, 0x4000, 35


def read(pipe, size):
    result = bytearray()
    while len(result) < size:
        require(select.select([pipe], [], [], 5)[0], 'HELLO timeout')
        data = os.read(pipe.fileno(), size - len(result))
        require(data, 'early EOF from mode helper')
        result.extend(data)
    return bytes(result)


def observe(cases, slots, kind, data, send):
    require(kind != SET_MODE, 'CDS_TEST tried to send WSD_SET_DISPLAY_MODE')
    cases.setdefault('other', []).append(kind)


class Modes(wsd['Wire']):
    def __init__(self, dpi, helper, path, new_host, negotiated, empty):
        super().__init__(dpi, observe)
        self.helper = helper
        self.path = path
        self.new_host = new_host
        self.negotiated = negotiated
        self.empty = empty
        self.display = None
        self.caps = None
        self.catalogue = None
        self.first = set()
        self.second = set()

    def hello(self, data, send):
        version, pid, query = struct.unpack_from('<3I', data)
        require(version == 1 and query == QUERY and len(data) in (12, 16), 'bad capability request')
        extended = len(data) == 16
        if extended:
            require(self.negotiated and pid in self.first and data[12:] == struct.pack('<I', MODES), 'unnegotiated')
            self.second.add(pid)
        else:
            self.first.add(pid)
        self.helper.stdin.write(struct.pack('<II', 1, len(data)) + data)
        self.helper.stdin.flush()
        event, size = struct.unpack('<II', read(self.helper.stdout, 8))
        require(event == 101 and 52 <= size <= 4096, 'bad HELLO reply')
        body = read(self.helper.stdout, size)
        snapshot = struct.unpack_from('<12I', body)
        caps, = struct.unpack_from('<I', body, 48)
        require(bool(caps & CAP) == self.new_host and caps & 0x2000, 'lost frame ordering or wrong mode bit')
        require(self.display in (None, snapshot) and self.caps in (None, caps), 'screen or capabilities changed')
        self.display, self.caps = snapshot, caps
        if extended and not self.empty:
            tag, count = struct.unpack_from('<2I', body, 52)
            require(tag == MODES and count and len(body) == 60 + count*8, 'missing/partial mode list')
            entries = set(struct.iter_unpack('<4H', body[60:]))
            require(len(entries) == count and self.catalogue in (None, entries), 'duplicates or unstable snapshot')
            self.catalogue = entries
            require(all(640 <= w <= snapshot[10] and 480 <= h <= snapshot[11] and hz and flags <= 1
                        for w, h, hz, flags in entries), 'unreachable mode on the wire')
        else:
            require(len(body) == 52, 'unexpected tail')
        self.cases.setdefault('hello', []).append((pid, len(data), size, caps))
        self.path.with_suffix('.extended' if extended else '.ordinary').write_bytes(body)
        send(event, f'{size}s', body)


def run(args, name, modern_host, modern_guest, profile='space-1-100', emulate=False, empty=False):
    style, retina, percent = profile.split('-')
    path = args.work / name
    root = args.new if modern_guest else args.old
    cmd = [args.bin / ('after' if modern_host else 'before'), style, retina, percent, str(int(empty))]
    # LKD requires a short canonical socket path. No build or package is written here.
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='fw115-md-') as tmp, path.with_suffix('.host').open('xb') as log:
        work = Path(tmp)
        (work / 'bin').mkdir()
        (work / 'bin/modes.exe').write_bytes((args.bin / 'modes.exe').read_bytes())
        env = dict(HOME=tmp, CFFIXED_USER_HOME=tmp, TMPDIR=tmp, PATH='/usr/bin:/bin',
                   FINEWINE_NATIVE_DISPLAY_MODE='0', FINEWINE_GAME_INPUT_SOURCE='0')
        with subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log) as helper:
            wire = Modes(192 if int(retina) else 96, helper, path, modern_host, modern_host and modern_guest, empty)
            guest = (['--emulate-modeset'] if emulate else []) + [r'Z:\opt\probe\modes.exe']
            try:
                output = asyncio.run(wsd['run'](root, work, path, wire, guest))
            finally:
                helper.stdin.close()
                try:
                    helper.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    helper.kill()
                    raise
            require(not helper.returncode and wire.first, 'helper failed or no HELLO')
            require(wire.second == (wire.first if wire.negotiated else set()), 'wrong subscription count')
    entries = wire.catalogue or set()
    require(bool(entries) == (wire.negotiated and not empty), 'wrong catalogue presence')
    table = []
    tests = {}
    current = {}
    for line in output.splitlines():
        tag, *values = line.split()
        row = tuple(map(int, values))
        if tag == 'mode':
            require(row[-1] == 0, f'CDS_TEST failed for enumerated tuple: {row}')
            table.append(row[:-1])
        elif tag == 'test':
            tests[row[:2]] = row[2]
        else:
            current[tag] = row
    expected = (*wire.display[2:5], 32, wire.dpi)
    require(current == {'current': expected, 'after': expected}, f'desktop changed: {current}, expected {expected}')
    require(table and len(table) == len(set(table)), 'empty/duplicate guest modes')
    sizes = {m[:2] for m in table}
    require(len(tests) == 5 and tests.get((65535, 65535)) == -2 and
            all(rc == (0 if pair in sizes else -2) for pair, rc in tests.items()), f'CDS_TEST: {tests}')
    if emulate:
        # get_virtual_modes normalizes to the initial desktop orientation.
        vertical = expected[1] > expected[0]
        wanted = {tuple(sorted(e[:2], reverse=not vertical)) for e in entries}
        require({(w, h) for w, h in wanted if w <= expected[0] and h <= expected[1]} <= sizes,
                'missing emulated sizes')
    else:
        require({(w, h, hz, flags * 2) for w, h, hz, flags in entries} <= set(table), 'lost mode on way to Win32')
    print(name, 'desktop', expected, 'catalogue', len(entries), 'guest', len(table), 'sizes', len(sizes),
          'CDS_TEST', tests, 'no SET_DISPLAY_MODE', flush=True)
    return set(table), entries, wire.caps


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('old', type=Path)
    p.add_argument('new', type=Path)
    p.add_argument('--bin', type=Path, required=True)
    p.add_argument('--work', type=Path, required=True)
    args = p.parse_args()
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, signal.default_int_handler)
    os.umask(0o077)
    args.work.mkdir()
    for root in (args.old, args.new):
        so = root / 'opt/wine-devel/lib/wine/x86_64-unix/wineobelisk.so'
        require(root.is_absolute() and not os.path.lexists(root / 'bin/fexdarwin.env') and
                (root / 'sysroot').is_dir() and ';' not in str(root), 'not a disposable-test runtime')
        print(root, hashlib.sha256(so.read_bytes()).hexdigest(), flush=True)
    old, _, caps = run(args, 'baseline', False, False)
    new, entries, now = run(args, 'candidate', True, True)
    expected = old | {(w, h, hz, flags * 2) for w, h, hz, flags in entries}
    require(new == expected and now == (caps | CAP), 'lost legacy mode/capability or unexpected new mode')
    for name, host, guest in [('host-only', True, False), ('guest-only', False, True), ('no-modes', True, True)]:
        table, _, _ = run(args, name, host, guest, empty=name == 'no-modes')
        require(table == old, 'fallback differs from release baseline')
    virtual, _, _ = run(args, 'emulate-baseline', False, False, emulate=True)
    merged, _, _ = run(args, 'emulate', True, True, emulate=True)
    require(virtual <= merged and {m[2:] for m in virtual} == {m[2:] for m in merged},
            'lost a virtual mode or changed virtual refresh policy')
    for profile in ('space-0-100', 'space-1-75', 'borderless-1-100'):
        run(args, profile, True, True, profile=profile)
    print('PASS: negotiated mode catalogue, old peers, no modes, scaled desktop and EmulateModeset')


if __name__ == '__main__':
    main()
