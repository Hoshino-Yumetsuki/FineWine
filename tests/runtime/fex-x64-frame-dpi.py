#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run the AMD64 Wine frame probe against a socket-only WSD, never Cocoa.

python3 -IB fex-x64-frame-dpi.py ROOT [--baseline OLD_ROOT] --work NEW_SHORT_DIR
ROOT is the packaged fex-darwin-x64 directory. --baseline requires the exact old
2x failure, not a crash, an arbitrary nonzero exit, or a missing observation.
"""

import argparse
import asyncio
import hashlib
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import tempfile


# Voile wsd_protocol.h v1, little endian. No input, focus or clipboard events.
HELLO, CREATE, DESTROY, PRESENT, SET_TITLE, SET_FRAME = 1, 2, 3, 11, 12, 17
EV_HELLO, EV_RELEASE, EV_FRAME = 101, 111, 114
TAGS = [f'FWFrame:{window}{pump}:{op}' for window in 'USP' for pump in 'USP' for op in ('move', 'size')]
SESSION = r'''
umask 077
wine reg.exe add 'HKCU\Control Panel\Desktop' /v LogPixels /t REG_DWORD /d "$1" /f >&2
wineserver -w
wineserver -p0
rc=0
WINEDEBUG=-all,trace+obelisk wine 'Z:\opt\probe\frame.exe' "$1" || rc=$?
wineserver -w
exit "$rc"
'''


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def vector(tag):
    # The unaware window needs representable edges. Odd monitor pixels on
    # aware windows expose a lossy round trip via a 96-DPI pump, too.
    if tag.endswith(':move'):
        return [-40, 118, 400, 240]
    return [238, 154, 606, 334] if tag.startswith('FWFrame:U') else [239, 155, 607, 335]


class Wire:
    def __init__(self, dpi):
        self.dpi = dpi
        self.frames = {}
        self.errors = []
        self.clients = set()

    async def client(self, reader, writer):
        # A slot belongs to just this connection and may be reused after DESTROY.
        self.clients.add(asyncio.current_task())
        slots = {}

        def send(event, fmt, *fields):
            body = struct.pack('<' + fmt, *fields)
            writer.write(struct.pack('<II', event, len(body)) + body)

        try:
            while True:
                kind, length = struct.unpack('<II', await reader.readexactly(8))
                require(length <= 4096, f'oversize WSD request {length}')
                data = await reader.readexactly(length)
                if kind == HELLO:
                    send(EV_HELLO, '12I', 1, os.getpid(), 2560, 1600, 60, 1000 * self.dpi // 96,
                         0, 0, 2560, 1600, 2560, 1600)
                elif kind == PRESENT:
                    buf, serial = struct.unpack_from('<IQ', data, 4)
                    send(EV_RELEASE, 'IIQ', buf, 0, serial)
                elif kind in (CREATE, DESTROY, SET_TITLE, SET_FRAME):
                    slot, = struct.unpack_from('<I', data)
                    if kind == CREATE and data[16:] == b'FWFrameDpi':
                        require(struct.unpack_from('<II', data, 4) == (400, 240), 'unexpected starting size')
                        slots[slot] = None
                    elif kind == DESTROY:
                        slots.pop(slot, None)
                    elif slot in slots and kind == SET_TITLE:
                        tag = data[4:].decode('ascii')
                        require(tag in TAGS and tag not in self.frames, f'unexpected tag: {tag}')
                        slots[slot] = tag
                        self.frames[tag] = {'sent': vector(tag), 'echo': []}
                        send(EV_FRAME, 'IIiiII', slot, 3, *self.frames[tag]['sent'])
                    elif kind == SET_FRAME and slots.get(slot):
                        self.frames[slots[slot]]['echo'].append(list(struct.unpack_from('<IiiII', data, 4)))
                await writer.drain()
        except asyncio.IncompleteReadError as exc:
            if exc.partial:
                self.errors.append(str(exc))
        except Exception as exc:
            self.errors.append(repr(exc))
        finally:
            writer.close()
            self.clients.discard(asyncio.current_task())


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
    return doubles


async def run(root, work, dpi, baseline):
    label = ('old' if baseline else 'candidate') + str(dpi)
    log = work / label
    with tempfile.TemporaryDirectory(dir=work) as temp:
        base = Path(temp)
        for name in ('home', 'tmp', 'shm', 'fam', 'wsd'):
            (base / name).mkdir()
        # Like fex-x64-flat-builtin.sh, bind only a fresh HOME and read-only
        # software. No runner UUID, system Wine, application, or host renderer.
        binds = [f'/opt/wine={root}/opt/wine-devel:ro', f'/opt/probe={work}/bin:ro',
                 f'/home/user={base}/home', f'/run/obelisk={base}/wsd:ro']
        env = dict(PATH='/usr/bin:/bin', HOME=str(base / 'home'), TMPDIR=str(work),
                   FEXDARWIN_LKD='1', FEXDARWIN_ROOT=str(root / 'sysroot'), FEXDARWIN_ROOT_RO='1',
                   FEXDARWIN_BIND=';'.join(binds), FEXDARWIN_SUPERVISOR_PID=str(os.getpid()),
                   LKD_HOST_TMP=str(base / 'tmp'), LKD_HOST_SHM=str(base / 'shm'), LKD_FAMSVC_DIR=str(base / 'fam'))
        args = [root / 'bin/fexdarwin-run', '--cwd', '/home/user']
        for item in ('HOME=/home/user', 'USER=user', 'LOGNAME=user', 'LANG=C.utf8',
                     'PATH=/opt/wine/bin:/usr/bin:/bin', 'WINEPREFIX=/home/user/prefix',
                     'WINEARCH=win64', 'WINEDEBUG=-all',
                     'WINEDLLOVERRIDES=winemenubuilder.exe=d;winedbg.exe=d;mscoree,mshtml='):
            args.extend(['--env', item])
        args.extend(['/bin/sh', '-ec', SESSION, 'frame-dpi', str(dpi)])
        wire = Wire(dpi)
        async with await asyncio.start_unix_server(wire.client, base / 'wsd/wsd.sock'):
            with log.with_suffix('.stdout').open('xb') as out, log.with_suffix('.stderr').open('xb') as err:
                proc = await asyncio.create_subprocess_exec(*args, cwd=base, env=env, start_new_session=True,
                                                            stdin=subprocess.DEVNULL, stdout=out, stderr=err)
                try:
                    code = await asyncio.wait_for(proc.wait(), 120)
                finally:
                    if proc.returncode is None:
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        await proc.wait()
        if wire.clients:
            await asyncio.wait_for(asyncio.gather(*wire.clients), 5)
        log.with_suffix('.json').write_text(json.dumps(wire.frames, indent=2) + '\n')
        require(not code and not wire.errors, f'{label}: exit {code}, wire errors {wire.errors}; see {log}.stderr')
        try:
            doubles = verify(dpi, baseline, wire.frames, log.with_suffix('.stdout').read_text())
        except ValueError as exc:
            raise ValueError(f'{label}: {exc}') from exc
        print(f'{label}: cases={len(wire.frames)} correct={len(TAGS)-doubles} expected-2x={doubles} '
              f'echoes={sum(len(row["echo"]) for row in wire.frames.values())} contexts=ok', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    work = args.work.absolute()
    # LKD remote memory sockets fall back to /tmp when TMPDIR exceeds 70 bytes.
    if work.resolve() != work or len(os.fsencode(work)) > 70 or ';' in str(work):
        parser.error('use a new, canonical work path of at most 70 bytes without semicolons')
    os.umask(0o077)
    work.mkdir()
    (work / 'bin').mkdir()
    exe = work / 'bin/frame.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-s', '-Wl,--no-insert-timestamp',
                    Path(__file__).resolve().with_suffix('.c'), '-o', exe, '-luser32'], check=True, cwd=work,
                   env=dict(PATH=os.environ['PATH'], HOME=str(work), TMPDIR=str(work)))
    print(f'guest sha256={hashlib.sha256(exe.read_bytes()).hexdigest()}', flush=True)
    for baseline, path in ((True, args.baseline), (False, args.root)):
        if path is None:
            continue
        root = path.resolve(strict=True)
        driver = root / 'opt/wine-devel/lib/wine/x86_64-unix/wineobelisk.so'
        require(';' not in str(root) and not os.path.lexists(root / 'bin/fexdarwin.env')
                and (root / 'sysroot').is_dir() and driver.is_file(), f'bad FEX runtime: {root}')
        print(f'{root}: wineobelisk.so sha256={hashlib.sha256(driver.read_bytes()).hexdigest()}', flush=True)
        for dpi in (96, 192):
            try:
                asyncio.run(run(root, work, dpi, baseline))
            finally:
                # LKD fork children can leave socket nodes after the family exits.
                for sock in work.glob('lkdmm.*.sock'):
                    if sock.is_socket():
                        sock.unlink(missing_ok=True)
    print('fex-x64-frame-dpi: PASS')


if __name__ == '__main__':
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, signal.default_int_handler)
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError, asyncio.TimeoutError) as error:
        raise SystemExit(f'fex-x64-frame-dpi: FAIL: {error or "timeout"}')
