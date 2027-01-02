# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run an AMD64 Win32 probe with packaged Wine and a socket-only WSD."""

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
HELLO, PRESENT = 1, 11
EV_HELLO, EV_RELEASE = 101, 111
SESSION = r'''
umask 077
wine reg.exe add 'HKCU\Control Panel\Desktop' /v LogPixels /t REG_DWORD /d "$1" /f >&2
shift
if [ "$1" = --emulate-modeset ]; then
    wine reg.exe add 'HKCU\Software\Wine\X11 Driver' /v EmulateModeset /t REG_SZ /d Y /f >&2
    shift
fi
wineserver -w
wineserver -p0
rc=0
WINEDEBUG=-all,trace+obelisk wine "$@" || rc=$?
wineserver -w
exit "$rc"
'''


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


class Wire:
    def __init__(self, dpi, request, capabilities=0):
        self.capabilities = capabilities
        self.dpi = dpi
        self.request = request
        self.cases = {}
        self.errors = []
        self.clients = set()

    def hello(self, data, send):
        reply = (1, os.getpid(), 2560, 1600, 60, 1000 * self.dpi // 96, 0, 0, 2560, 1600, 2560, 1600)
        if self.capabilities and data[8:] == struct.pack('<I', 0x46574331):
            reply += (self.capabilities,)
        send(EV_HELLO, f'{len(reply)}I', *reply)

    async def client(self, reader, writer):
        # A slot belongs to just this connection and may be reused after DESTROY.
        self.clients.add(asyncio.current_task())
        slots = {}

        def send(event, fmt, *fields):
            body = struct.pack('<' + fmt, *fields)
            writer.write(struct.pack('<II', event, len(body)) + body)

        try:
            while True:
                try:
                    header = await reader.readexactly(8)
                except asyncio.IncompleteReadError as exc:
                    if exc.partial:
                        raise
                    break
                kind, length = struct.unpack('<II', header)
                require(length <= 4096, f'oversize WSD request {length}')
                data = await reader.readexactly(length)
                if kind == HELLO:
                    self.hello(data, send)
                else:
                    # A probe returning True for PRESENT owns the matching RELEASE.
                    held = self.request(self.cases, slots, kind, data, send)
                    if kind == PRESENT and not held:
                        buf, serial = struct.unpack_from('<IQ', data, 4)
                        send(EV_RELEASE, 'IIQ', buf, 0, serial)
                await writer.drain()
        except Exception as exc:
            self.errors.append(repr(exc))
        finally:
            writer.close()
            self.clients.discard(asyncio.current_task())


async def run(root, work, log, wire, guest):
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
        args.extend(['/bin/sh', '-ec', SESSION, 'wsd-probe', str(wire.dpi), *guest])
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
                        await asyncio.wait_for(proc.wait(), 5)
        if wire.clients:
            await asyncio.wait_for(asyncio.gather(*wire.clients), 5)
        log.with_suffix('.json').write_text(json.dumps(wire.cases, indent=2) + '\n')
        require(not code and not wire.errors, f'exit {code}, wire errors {wire.errors}; see {log}.stderr')
        return log.with_suffix('.stdout').read_text()


def main(script, description, executable, runs, request, verify, *, capabilities=None, libraries=(),
         emulate_modeset=False):
    source = Path(script).resolve()
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument('root', type=Path)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    work = args.work.absolute()
    # LKD remote memory sockets fall back to /tmp when TMPDIR exceeds 70 bytes.
    if work.resolve() != work or len(os.fsencode(work)) > 70 or ';' in str(work):
        parser.error('use a new, canonical work path of at most 70 bytes without semicolons')
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, signal.default_int_handler)
    os.umask(0o077)
    try:
        work.mkdir()
        (work / 'bin').mkdir()
        exe = work / 'bin' / executable
        subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-s', '-Wl,--no-insert-timestamp',
                        source.with_suffix('.c'), '-o', exe, '-luser32', *libraries], check=True, cwd=work, timeout=120,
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
            for dpi, *argv in runs:
                label = ('old' if baseline else 'candidate') + str(dpi)
                wire = Wire(dpi, request, (capabilities or {}).get(dpi, 0))
                try:
                    guest = [rf'Z:\opt\probe\{exe.name}', *argv]
                    if emulate_modeset:
                        guest.insert(0, '--emulate-modeset')
                    output = asyncio.run(run(root, work, work / label, wire, guest))
                    summary = verify(dpi, baseline, wire.cases, output)
                except (ValueError, asyncio.TimeoutError) as exc:
                    raise ValueError(f'{label}: {str(exc) or "timeout"}') from exc
                finally:
                    # LKD fork children can leave socket nodes after the family exits.
                    for sock in work.glob('lkdmm.*.sock'):
                        if sock.is_socket():
                            sock.unlink(missing_ok=True)
                print(f'{label}: {summary}', flush=True)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f'{source.stem}: FAIL: {error}')
    print(f'{source.stem}: PASS')
