#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise native progress and menu bars on a packaged x64 FEX runtime.

Usage: python3 -IB tests/runtime/fex-x64-native-ui.py ROOT [--fonts] [--work NEW_DIR]
Shows transient windows, without input automation. Only logs and JSON results
survive with --work; the two first boots use Smoke's disposable HOME.
"""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[1] / 'build'
SFNS = Path('/System/Library/Fonts/SFNS.ttf')
Smoke = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))['Smoke']
PROGRESS = re.compile(rb'wsd: client ([1-9][0-9]*): native progress (?:shown flags=([0-9]+)|ended)')


def compiler():
    for directory in (BUILD / 'llvm-mingw', BUILD / 'fex-darwin/pe-lab/llvm-mingw'):
        cc = directory / 'bin/x86_64-w64-mingw32-clang'
        if cc.is_file() and os.access(cc, os.X_OK):
            return cc  # Preserve the target name of the llvm-mingw wrapper symlink.
    raise RuntimeError('missing repository llvm-mingw x86_64-w64-mingw32-clang')


def check_progress(log, enabled):
    # The WSD log identifies the originating client, not the guest HWND.
    # Boot finishes before IProgressDialog is started by the probe.
    events = PROGRESS.findall(log)
    if not enabled:
        if b'native progress' in log:
            raise RuntimeError(f'progress-off: unexpected WSD progress events: {events!r}')
        return
    if len(events) == 4:
        boot, app = events[0][0], events[2][0]
        if events == [(boot, b'5'), (boot, b''), (app, b'3'), (app, b'')]:
            return
    raise RuntimeError(f'progress: expected paired boot (5) and app (3) events, got {events!r}')


def require_sfns():
    # Match run-fex's public-font filter. An unavailable font is not a
    # successful opt-out comparison, even if the two fallback faces match.
    try:
        info = SFNS.lstat()
        if stat.S_ISREG(info.st_mode) and not (info.st_mode & 0o022):
            with SFNS.open('rb') as font:
                if font.read(4) in (b'\x00\x01\x00\x00', b'OTTO', b'ttcf', b'true'):
                    return
    except OSError as exc:
        raise RuntimeError(f'--fonts: cannot verify 0137: {SFNS} unavailable: {exc}') from exc
    raise RuntimeError(f'--fonts: cannot verify 0137: {SFNS} is not a usable public font')


def check_fonts(smoke, exe):
    results = {}
    for key, suffix in [('A', ''), ('B', '-off')]:
        for mode in ('ownfont', 'winefont'):
            tag = mode + suffix
            smoke.start(tag, 'run-file', key, '--file', exe, args=(mode,))
            results[tag] = smoke.finish(tag).rstrip(b'\r\n')

    # Compare the entire application dialog report, including the selected
    # DC face and MapDialogRect units, without assuming one particular DPI.
    own = results['ownfont']
    smoke.require('ownfont', re.fullmatch(rb'face MS Shell Dlg height -?[1-9]\d* selected MS Shell Dlg '
                                          rb'units [1-9]\d*x[1-9]\d*', own), f'invalid ownfont: {own!r}')
    smoke.require('ownfont-off', results['ownfont-off'] == own,
                  f'own dialog changed: {own!r} vs {results["ownfont-off"]!r}')
    smoke.require('winefont', results['winefont'] == b'face System Font',
                  f'cannot verify SFNS.ttf substitution: {results["winefont"]!r}')
    smoke.require('winefont-off', results['winefont-off'] == b'face MS Shell Dlg',
                  f'expected original Wine dialog face with macSystemFont=false: {results["winefont-off"]!r}')
    print(f'[fonts] unchanged: {own.decode()}; Wine dialog: System Font -> MS Shell Dlg', flush=True)


def run(smoke, home, *, fonts=False):
    cc = compiler()
    for name, libs in [('native-wine-ui', ['-lole32', '-luuid', '-lshell32', '-lgdi32']), ('native-menus', [])]:
        subprocess.run([cc, '-O1', '-municode', '-o', home / (name + '.exe'), HERE / (name + '.c'),
                        *libs, '-luser32'], check=True, env=smoke.env, cwd=home)

    for key, tag, expected in [('A', 'progress', b'panel'), ('B', 'progress-off', b'dialog')]:
        config = smoke.prefixes[key] / 'finewine.json'
        meta = json.loads(config.read_bytes())
        if key == 'B':
            meta['settings'] = {'nativeMacUIVersion': 1, 'macProgressPanels': False}
            if fonts:
                meta['settings']['macSystemFont'] = False
            config.write_text(json.dumps(meta), encoding='utf-8')
        prefix = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id'] / 'home/prefix'
        if prefix.exists():
            raise RuntimeError(f'{tag}: expected an uninitialized prefix')
        smoke.start(tag, 'run-file', key, '--file', home / 'native-wine-ui.exe', args=('progress',))
        output = smoke.finish(tag).splitlines()
        log = smoke.log(tag, 'stderr').read_bytes()
        smoke.require(tag, (prefix / '.finewine-ready').is_file() and b'wsd: listening on ' in log,
                      'missing first graphical bootstrap')
        smoke.require(tag, output == [expected], f'expected {expected!r}, got {output!r}')
        check_progress(log, key == 'A')
        print(f'[{tag}] fresh graphical prefix {key}: {expected.decode()}, progress events verified', flush=True)

    smoke.start('menubar', 'run-file', 'A', '--file', home / 'native-menus.exe', args=('menubar',))
    output = smoke.finish('menubar').splitlines()
    smoke.require('menubar', output == [b'native-menus menubar: ok'], f'unexpected stdout: {output!r}')
    log = smoke.log('menubar', 'stderr').read_bytes()
    smoke.require('menubar', b'wsd: native menu type=0 items=2' in log.splitlines(),
                  'WSD did not publish the two-item native menu bar')
    if fonts:
        check_fonts(smoke, home / 'native-wine-ui.exe')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime_root', type=Path)
    parser.add_argument('--fonts', action='store_true',
                        help='also verify 0137 dialog font isolation and opt-out; requires SFNS.ttf')
    parser.add_argument('--work', type=Path, help='new directory for logs and JSON results')
    args = parser.parse_args()
    root = args.runtime_root.resolve(strict=True)
    if not (root / 'runner.py').is_file() or json.loads((root / 'backend.json').read_bytes()).get('graphics') is not True:
        parser.error('expected a packaged graphical FEX runtime')
    if args.fonts:
        require_sfns()
    os.umask(0o077)
    with ExitStack() as stack:
        if args.work is None:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='fex-native-ui-'))).resolve()
        else:
            work = args.work.absolute()
            if work.resolve().is_relative_to(root):
                parser.error('--work must be outside the runtime')
            work.mkdir(mode=0o700, exist_ok=False)
            print(f'Logs: {work}', flush=True)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=work, prefix='home-')))
        smoke = Smoke(root, work, home)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            run(smoke, home, fonts=args.fonts)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print('fex-x64-native-ui: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        sys.exit(f'fex-x64-native-ui: FAIL: {error}')
