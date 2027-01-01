#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Visible Apple Silicon check: fex-x64-dock.py RUNNER --work NEW_DIRECTORY.

A COM HRESULT is insufficient. Compare every AMD64 update to the Unix driver
and require an independent WSD receipt. The offscreen AppKit tests cover the
actual renderer, animation and client arbitration.
"""
import argparse
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))


def exercise(smoke, home):
    smoke.require('hello', 'fex.native-dock-progress.v1' in smoke.query('hello')['features'],
                  'missing native Dock progress')
    exe = home / 'FineWineDock.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-municode',
                    HERE / 'fex-x64-dock.c', '-o', exe, '-lole32', '-luuid', '-luser32'],
                   check=True, env=smoke.env, timeout=60)
    meta = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(meta.read_bytes())
    data['settings'] = dict(debugChannels='-all,trace+obelisk,trace+explorerframe')
    meta.write_text(json.dumps(data))
    smoke.start('dock', 'run-file', 'A', '--file', exe)
    output = smoke.finish('dock')
    log = smoke.log('dock', 'stderr').read_bytes()
    pattern = rb'owner (0x[0-9a-f]+) state (\d+) value (\d+)'
    expected = re.findall(rb'dock: expect ' + pattern, output)
    sent = re.findall(rb'FineWine.Dock.Unix.v1 ' + pattern, log)
    smoke.require('dock', b'fex-x64-dock: PASS' in output and len(expected) == 9 and len({k[0] for k in expected}) == 2,
                  'missing two-window COM controls')
    smoke.require('dock', expected == sent, 'missing, reordered or unexpected Dock progress')
    smoke.require('dock', log.count(b'native Dock progress accepted') == 1, 'expected one WSD receipt')
    print(f'fex-x64-dock: PASS ({len(sent)} snapshots, one WSD receipt)')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if work.is_relative_to(root):
        parser.error('choose a new folder outside the runner')
    work.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        try:
            exercise(smoke, home)
        finally:
            if not smoke.cleanup():
                raise RuntimeError('failed to stop the test prefix')


if __name__ == '__main__':
    main()
