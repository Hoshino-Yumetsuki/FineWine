#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise AMD64 winebus, HIDClass and XInput through a synthetic native translator.

WINE_SRC_DIR=/path/to/wine python3 -IB tests/runtime/fex-x64-dualsense-bus.py ROOT --work NEW_DIRECTORY
No WSD, screen, real HID manager, user prefix, or game is launched.
"""
import argparse
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
from contextlib import ExitStack

HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parents[1] / 'scripts/fex-x64'


def build(folder, guest):
    (folder / 'wsd.m').write_text('    int ls = make_listener(dir, path, sizeof(path));\n')
    (folder / 'build.sh').write_text('clang "$S/wsd.m" "$S/FineWineMacHost.m"\n')
    subprocess.run(['/bin/bash', SCRIPTS / 'stage-controllers.sh', folder], check=True, timeout=40)
    subprocess.run(['/usr/bin/clang', '-O2', '-Wall', '-Werror', '-Wno-deprecated-declarations', '-I', folder,
                    HERE / 'fex-x64-dualsense.c', '-framework', 'CoreFoundation', '-framework', 'IOKit',
                    '-o', folder / 'synthetic'], check=True, timeout=40)
    subprocess.run(['x86_64-w64-mingw32-gcc', '-Wall', '-Werror', '-Os', '-s', Path(__file__).with_suffix('.c'),
                    '-lxinput1_3', '-o', guest / 'input.exe'], check=True, timeout=40)


def exercise(root, work):
    wine = root / 'opt/wine-devel'
    for path, marker in (('x86_64-windows/winebus.sys', 'PE'), ('x86_64-unix/winebus.so', 'Unix'),
                         ('x86_64-windows/hidclass.sys', 'HID'), ('x86_64-windows/xinput1_3.dll', 'XInput')):
        if f'FineWine.DualSense.{marker}.v1\0'.encode() not in (wine / 'lib/wine' / path).read_bytes():
            raise ValueError(f'unpaired guest component: {path}')
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='fw-ds-') as tmp, ExitStack() as stack:
        base = Path(tmp)
        for name in ('home', 'bin', 'tmp', 'shm', 'fam', 'wsd'):
            (base / name).mkdir()
        build(base, base / 'bin')
        listener = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
        listener.bind(str(base / 'wsd/ds.sock'))
        listener.listen(2)
        binds = [f'/opt/wine={wine}:ro', f'/opt/probe={base}/bin:ro', f'/home/user={base}/home',
                 f'/run/obelisk={base}/wsd:ro']
        env = dict(PATH='/usr/bin:/bin', HOME=str(base / 'home'), TMPDIR=tmp, FEXDARWIN_LKD='1',
                   FEXDARWIN_ROOT=str(root / 'sysroot'), FEXDARWIN_ROOT_RO='1', FEXDARWIN_BIND=';'.join(binds),
                   FEXDARWIN_SUPERVISOR_PID=str(os.getpid()), LKD_HOST_TMP=str(base / 'tmp'),
                   LKD_HOST_SHM=str(base / 'shm'), LKD_FAMSVC_DIR=str(base / 'fam'))
        args = [root / 'bin/fexdarwin-run', '--cwd', '/home/user']
        for item in ('HOME=/home/user', 'USER=user', 'LOGNAME=user', 'LANG=C.utf8', 'PATH=/opt/wine/bin:/usr/bin:/bin',
                     'WINEPREFIX=/home/user/prefix', 'WINEARCH=win64', 'WINEDEBUG=-all', 'FINEWINE_FEX_DUALSENSE=1',
                     'WINEDLLOVERRIDES=winemenubuilder.exe=d;winedbg.exe=d;mscoree,mshtml='):
            args.extend(['--env', item])
        args.extend(['/bin/sh', '-ec', 'rc=0; wine /opt/probe/input.exe || rc=$?; wineserver -w; exit "$rc"'])

        def launch(name, argv, environment, stdin):
            out = stack.enter_context((work / name).open('xb'))
            proc = subprocess.Popen(argv, cwd=base, env=environment, stdin=stdin, stdout=out,
                                    stderr=subprocess.STDOUT, start_new_session=True)

            def cleanup():
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=5)
            stack.callback(cleanup)
            return proc

        native = launch('native.log', [base / 'synthetic', 'guest'], dict(FINEWINE_DS_EDGE='dualsense',
                        FINEWINE_DS_BLUETOOTH='wired', FINEWINE_DS_XINPUT='pad'), listener)
        guest = launch('guest.log', args, env, subprocess.DEVNULL)
        if guest.wait(timeout=100) or native.wait(timeout=8):
            raise ValueError(f'failed controller client or server, see {work}')
        for name, marker in (('guest.log', 'PASS XInput sample'), ('native.log', 'PASS XInput vibration reached')):
            if marker not in (work / name).read_text(errors='replace'):
                raise ValueError(f'missing controller evidence: {name}')


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', type=Path, required=True)
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    work = args.work.resolve()
    if work.is_relative_to(root) or ';' in str(root):
        parser.error('use a new directory outside the runner and a bindable root')
    work.mkdir(mode=0o700)
    exercise(root, work)
    print('fex-x64-dualsense-bus: PASS (synthetic guest input and native motor output)')
