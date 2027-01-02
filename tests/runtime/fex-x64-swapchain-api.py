# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the packaged FEX/Wine -> Neptune -> native DXMT path without a desktop.

python3 -IB tests/runtime/fex-x64-swapchain-api.py RUNNER --work NEW_SHORT_DIR
Optionally pass --neptune DIR (the three AMD64 DLLs) and --dxmt FILE to test
staged components. No runner prefix, GUI host, debug channel or frame trace.
"""

import argparse
import asyncio
import hashlib
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import subprocess
import tempfile


SOURCE = Path(__file__).resolve()
WSD = runpy.run_path(str(SOURCE.with_name('fex-x64-wsd.py')))
MODES = ('normal', 'redirected', 'fallback', 'probe')
SESSION = r'''
umask 077
wine wineboot.exe --init >&2
wineserver -w
for dll in d3d11 d3d12 dxgi; do
    cp "/opt/neptune/$dll.dll" "$WINEPREFIX/drive_c/windows/system32/"
done
export WINEDLLOVERRIDES="$WINEDLLOVERRIDES;d3d11,d3d12,dxgi=n,b"
wineserver -p0
rc=0
for mode in "$@"; do
    exe=api.exe
    if [ "$mode" = fallback ]; then exe='api =probe.exe'; fi
    wine "Z:\\opt\\probe\\$exe" "$mode" || rc=$?
done
wineserver -w
exit "$rc"
'''


def check(condition, why):
    if not condition:
        raise ValueError(why)


def verify(work):
    # Obtain PID and HWND independently from Win32, even when stderr is NUL.
    output = (work / 'api.stdout').read_text(errors='replace').splitlines()
    expected = []
    for mode in MODES:
        identities = [m.groups() for line in output if (m := re.fullmatch(
            rf'{mode} pid=(0x[0-9a-f]{{4,}}) hwnd=(0x[0-9a-f]+)', line))]
        check(len(identities) == 1 and output.count(f'{mode} errors=0') == 1, f'{mode}: see api.stdout')
        pid, hwnd = identities[0]
        if mode == 'probe':  # Device and queue succeeded, but no swapchain did.
            continue
        exe = 'api__probe.exe' if mode == 'fallback' else 'api.exe'
        owner = f'pid={pid} exe={exe} hwnd={hwnd}'
        expected.append(f'neptune: guest swapchain: created api=D3D11 {owner} size=128x80 fmt=28 buffers=1')
        if mode != 'fallback':  # D3D12 probing alone must not select it.
            expected.append(f'neptune: guest swapchain12: created api=D3D12 {owner} size=144x96 fmt=28 buffers=2')
    lines = (work / 'api.stderr').read_text(errors='replace').splitlines()
    actual = [line for line in lines if re.search(r'neptune: guest swapchain(?:12)?: created', line)]
    check(actual == expected, f'expected {expected}, got {actual}')
    print('\n'.join(actual))


async def stop(proc):
    if proc is None or proc.returncode is not None:
        return
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            pass
        try:
            await asyncio.wait_for(proc.wait(), 5)
            return
        except asyncio.TimeoutError:
            if sig == signal.SIGKILL:
                raise


async def run(root, neptune, dxmt, work, base):
    for name in ('home', 'tmp', 'shm', 'fam', 'wsd', 'cache'):
        (base / name).mkdir()
    sock = base / 'tmp/.virgl_test'
    check(len(os.fsencode(sock)) < 104, 'use a shorter --work path for Darwin Unix sockets')
    gfx = root / 'graphics'
    # A private cwd also keeps LKD memory sockets within its TMPDIR length limit.
    common = dict(PATH='/usr/bin:/bin', HOME=str(base / 'home'), TMPDIR='.')
    host = dict(common, NPT_BACKEND='dxmt', NPT_D3D11_LIBRARY_PATH=dxmt, NPT_D3D12_LIBRARY_PATH=dxmt,
                NPT_DXGI_LIBRARY_PATH=dxmt, RENDER_SERVER_EXEC_PATH=gfx / 'libexec/virgl_render_server',
                DXMT_SHADER_CACHE_PATH=base / 'cache', FW_DXMT_MAX_CONCURRENT_COMPILATION='1')
    binds = [f'/opt/wine={root}/opt/wine-devel:ro', f'/opt/probe={work}/bin:ro', f'/opt/neptune={neptune}:ro',
             f'/home/user={base}/home', f'/run/obelisk={base}/wsd:ro']
    env = dict(common, FEXDARWIN_LKD='1', FEXDARWIN_ROOT=root / 'sysroot', FEXDARWIN_ROOT_RO='1',
               FEXDARWIN_BIND=';'.join(binds), FEXDARWIN_SUPERVISOR_PID=str(os.getpid()),
               LKD_HOST_TMP=base / 'tmp', LKD_HOST_SHM=base / 'shm', LKD_FAMSVC_DIR=base / 'fam')
    args = [root / 'bin/fexdarwin-run', '--cwd', '/home/user']
    for item in ('HOME=/home/user', 'USER=user', 'LOGNAME=user', 'LANG=C.utf8', 'PATH=/opt/wine/bin:/usr/bin:/bin',
                 'WINEPREFIX=/home/user/prefix', 'WINEARCH=win64', 'WINEDEBUG=-all',
                 'WINEDLLOVERRIDES=winemenubuilder.exe=d;winedbg.exe=d;mscoree,mshtml=',
                 'VTEST_SOCKET_NAME=/tmp/.virgl_test', 'NPT_DEBUG=force_vtest'):
        args.extend(['--env', item])
    args.extend(['/bin/sh', '-ec', SESSION, 'swapchain-api', *MODES])
    wire = WSD['Wire'](96, lambda *_: None)
    server = proc = None
    async with await asyncio.start_unix_server(wire.client, base / 'wsd/wsd.sock'):
        with (work / 'api.stdout').open('xb') as out, (work / 'api.stderr').open('xb') as err, \
                (work / 'renderer.log').open('xb') as renderer:
            options = dict(cwd=base, stdin=subprocess.DEVNULL, start_new_session=True)
            try:
                server = await asyncio.create_subprocess_exec(
                    gfx / 'bin/virgl_test_server', '--no-virgl', '--no-fork', '--multi-clients', '--socket-path', sock,
                    env=host, stdout=renderer, stderr=renderer, **options)
                for _ in range(200):
                    if sock.is_socket():
                        break
                    check(server.returncode is None, 'renderer exited; see renderer.log')
                    await asyncio.sleep(0.05)
                else:
                    raise ValueError('renderer socket timeout')
                proc = await asyncio.create_subprocess_exec(*args, env=env, stdout=out, stderr=err, **options)
                code = await asyncio.wait_for(proc.wait(), 120)
                check(server.returncode is None, 'renderer exited; see renderer.log')
            finally:
                try:
                    await stop(proc)
                finally:
                    await stop(server)
    if wire.clients:
        await asyncio.wait_for(asyncio.gather(*wire.clients), 5)
    check(not wire.errors and not code, f'exit {code}, WSD errors {wire.errors}; see {work}/api.stdout and api.stderr')
    verify(work)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', type=Path, required=True)
    parser.add_argument('--neptune', type=Path)
    parser.add_argument('--dxmt', type=Path)
    parser.add_argument('--cc', default='x86_64-w64-mingw32-gcc')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    work = args.work.resolve()
    neptune = (args.neptune or root / 'windows').resolve(strict=True)
    dxmt = (args.dxmt or root / 'graphics/dxmt-native.framework/Versions/A/dxmt-native').resolve(strict=True)
    check(not any(';' in str(p) for p in (work, neptune, root)) and not os.path.lexists(root / 'bin/fexdarwin.env')
          and (root / 'sysroot').is_dir(), 'unsafe bind or invalid runtime')
    os.umask(0o077)
    work.mkdir()
    (work / 'bin').mkdir()
    exe = work / 'bin/api.exe'
    cc = shutil.which(args.cc)
    check(cc, f'compiler not found: {args.cc}')
    subprocess.run([Path(cc).absolute(), '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-s',
                    '-Wl,--no-insert-timestamp', SOURCE.with_suffix('.c'), '-o', exe, '-ld3d11', '-ld3d12',
                    '-ldxgi', '-ldxguid', '-luuid', '-luser32'], check=True, cwd=work, timeout=90,
                   env=dict(PATH=os.environ['PATH'], HOME=str(work), TMPDIR=str(work)))
    shutil.copyfile(exe, work / 'bin/api =probe.exe')
    for path in (exe, neptune / 'd3d11.dll', neptune / 'd3d12.dll', neptune / 'dxgi.dll', dxmt):
        print(f'{path.name} sha256={hashlib.sha256(path.read_bytes()).hexdigest()}', flush=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='') as session:
        asyncio.run(run(root, neptune, dxmt, work, Path(session)))
    print(f'{SOURCE.stem}: PASS')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError, asyncio.TimeoutError) as error:
        raise SystemExit(f'{SOURCE.stem}: FAIL: {error or "timeout"}')
