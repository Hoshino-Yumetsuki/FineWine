#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test FineWine's embedded WebView2 command line, not the V8 engine.

python3 -IB tests/runtime/fex-x64-webview-flags.py ROOT --work NEW_DIR
Only the test's private HOME and prefix receive the three AMD64 fixtures.
The runner's cmd.exe mode is headless. No WebView2 installation is needed.
"""

import argparse
import json
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
TAG = 'webview-flags'


def exercise(smoke, home):
    # Bootstrap first: never install a fixture into a supplied runtime or prefix.
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    meta = json.loads((smoke.prefixes['A'] / 'finewine.json').read_bytes())
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id']
    drive = state / 'home/prefix/drive_c'
    if drive.resolve(strict=True) != drive or (state / 'runner.owner').read_bytes() != os.fsencode(smoke.prefixes['A']):
        raise RuntimeError('unexpected disposable prefix location or owner')
    fixture = drive / 'FineWineFlagsTest'
    fixture.mkdir(mode=0o700, exist_ok=False)
    cc = ['x86_64-w64-mingw32-gcc', '-std=c11', '-O1', '-Wall', '-Wextra', '-Werror', '-s',
          HERE / 'fex-x64-webview-flags.c']
    for name, flags in [('msedge_elf.dll', ['-DENGINE_STUB', '-shared', '-Wl,--out-implib,engine.a']),
                        ('mock-browser.exe', ['-DIMPORT_ENGINE', 'engine.a']), ('controller.exe', [])]:
        subprocess.run([*cc, *flags, '-o', name], cwd=fixture, env=smoke.env, check=True, timeout=60)

    # Only fixed arguments reach cmd. The controller uses CreateProcess for the
    # individual cases so that cmd cannot strip quotes from the flags under test.
    smoke.start(TAG, 'launch', 'A', '--path', SMOKE['CMD'],
                args=('/d', '/c', r'C:\FineWineFlagsTest\controller.exe'))
    try:
        lines = smoke.finish(TAG).splitlines()
    finally:
        for line in smoke.log(TAG, 'stdout').read_bytes().splitlines():
            if b': FAIL' in line:
                print(line.decode('ascii', 'replace'), file=sys.stderr)
    summary = re.fullmatch(rb'fex-x64-webview-flags: PASS \(([1-9][0-9]*)/\1\)', lines[-1]) if lines else None
    smoke.require(TAG, summary and len(lines) == int(summary[1]) + 1 and
                  all(line.endswith(b': ok (0)') for line in lines[:-1]), 'missing or incomplete test matrix')
    return lines[-1].decode('ascii')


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
            result = exercise(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print(result)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-webview-flags: FAIL: {error}')
