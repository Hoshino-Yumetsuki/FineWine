#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test an AMD64 parent starting an i686 child on a runner built with --wow64.

python3 -IB tests/runtime/fex-x64-wow64.py ROOT --work NEW_DIR
Only the AMD64 parent goes through run-file. Keep the logs, not the prefix.
"""

import argparse
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
TAG = 'wow64'


def exercise(smoke, home):
    hello = smoke.query('hello')
    smoke.require('hello', hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME'], repr(hello))
    check = smoke.query('check', 'A')
    smoke.require('A-check', check.get('ok') is True, repr(check))
    for arch, name in [('i686', 'wow64-child.exe'), ('x86_64', 'wow64-parent.exe')]:
        subprocess.run([f'{arch}-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-s',
                        HERE / 'fex-x64-wow64.c', '-o', name], cwd=home, env=smoke.env, check=True, timeout=60)

    smoke.start(TAG, 'run-file', 'A', '--file', home / 'wow64-parent.exe')
    lines = smoke.finish(TAG, 0x6400002A).splitlines()
    smoke.require(TAG, lines == [
        b'bits=64 process=0x0000 native=0x8664',
        b'bits=32 process=0x014c native=0x8664',
        b'child: TLS isolated',
        b'parent: child exit=0x32000025',
    ], f'unexpected parent/child machine, TLS or exit report: {lines!r}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('root', type=Path, help='packaged runtime containing runner.py')
    parser.add_argument('--work', required=True, type=Path, help='new directory outside the runtime for logs')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    if not (root / 'runner.py').is_file() or args.work.resolve().is_relative_to(root):
        parser.error('need a packaged runner and a separate work directory')
    args.work.mkdir(mode=0o700, exist_ok=False)
    work = args.work.resolve(strict=True)
    print(f'Logs: {work}', flush=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='home-') as directory:
        home = Path(directory)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print('fex-x64-wow64: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-wow64: FAIL: {error}')
