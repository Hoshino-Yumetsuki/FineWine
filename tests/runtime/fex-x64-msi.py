#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Isolated AMD64 Wine MSI test. No user packages, real prefixes or interactive tools.

python3 -IB tests/runtime/fex-x64-msi.py PACKAGED_RUNNER --work NEW_DIR [--fixture-only]
--fixture-only just builds and opens the inert MSI databases through Wine's API.
The full test uses run-file /qn; the only standard action evaluates a condition.
"""

import argparse
import json
import os
from pathlib import Path
import runpy
import signal
import stat
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
MSI = runpy.run_path(str(HERE.parents[1] / 'scripts/fex-x64/msi.py'))
BUILDER = r'C:\FineWineMsiTest\fixture.exe'


def read_private(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
            or info.st_size > 1 << 20 or path.resolve(strict=True) != path):
        raise RuntimeError('unexpected disposable test file')
    return path.read_bytes()


def refused(smoke, tag, path, *arguments):
    smoke.start(tag, 'run-file', 'A', '--file', path, args=arguments)
    output = smoke.wait(tag, SMOKE['QUERY_TIMEOUT'], 126)
    result = json.loads(smoke.log(tag, 'result.json').read_bytes())
    smoke.require(tag, not output and result.get('status') == 'failed' and result.get('failure') == 'refused'
                  and result.get('exitCode') is None, 'invalid package or option was not rejected before launch')


def exercise(smoke, home, fixture_only):
    hello = smoke.query('hello')
    smoke.require('hello', hello.get('runner') == SMOKE['RUNTIME'] and hello.get('protocol') == 1
                  and 'fex.darwin.v1' in hello.get('features', []), 'expected a Darwin FEX runner')
    if not fixture_only:
        smoke.require('hello', 'fex.msi.v1' in hello['features'], 'missing MSI package contract')
    prefix = smoke.prefixes['A']
    meta = json.loads(read_private(prefix / 'finewine.json'))
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / str(uuid.UUID(meta['id']))
    if (prefix != home / 'A' or smoke.env['HOME'] != str(home) or smoke.env['TMPDIR'] != str(home / 'tmp')
            or os.path.lexists(state)):
        raise RuntimeError('expected fresh disposable runner state')
    observer = home / 'fixture.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-std=c11', '-O2', '-municode', '-Wall', '-Wextra', '-Werror',
                    '-s', HERE / 'fex-x64-msi.c', '-o', observer, '-lmsi'], env=smoke.env, cwd=home, check=True, timeout=60)
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    drive = state / 'home/prefix/drive_c'
    if drive.resolve(strict=True) != drive or read_private(state / 'runner.owner') != os.fsencode(prefix):
        raise RuntimeError('unexpected disposable prefix location or owner')
    folder = drive / 'FineWineMsiTest'
    folder.mkdir(mode=0o700, exist_ok=False)
    with (folder / 'fixture.exe').open('xb') as dest:
        dest.write(read_private(observer))

    # Never let a user-selected path enter cmd.exe. Only our own fixed fixture is run.
    smoke.start('build', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', BUILDER, 'build'))
    smoke.require('build', b'msi-fixture: two databases ready' in smoke.finish('build').splitlines(),
                  'Wine did not create and verify both test databases')
    sources = home / 'local input'
    sources.mkdir(mode=0o700)
    cases = [('ok', '测试 inert package.MSI', 0), ('refuse', 'condition.msi', 1603)]
    for tag, name, _ in cases:
        raw = read_private(folder / f'{tag}.msi')
        with (sources / name).open('xb') as output:
            output.write(raw)
        with (sources / name).open('rb') as stream:
            MSI['verify_msi'](stream)
        (sources / name).chmod(0o400)
    if not fixture_only:
        good = sources / cases[0][1]
        for tag, raw in [('renamed-pe', read_private(observer)), ('truncated', read_private(good)[:512]),
                         ('magic-only', bytes.fromhex('d0cf11e0a1b11ae1') + bytes(4096 - 8))]:
            bad = sources / (tag + '.msi')
            with bad.open('xb') as output:
                output.write(raw)
            refused(smoke, tag, bad, '/qn')
        link = sources / 'link.msi'
        link.symlink_to(good)
        refused(smoke, 'link', link, '/qn')
        refused(smoke, 'second-package', good, '/qn', '/i', r'C:\other.msi')
        refused(smoke, 'property', good, '/qn', 'OTHER=value')
        for tag, name, status in cases:
            source = sources / name
            before = read_private(source)
            smoke.start(tag, 'run-file', 'A', '--file', source, args=('/qn',))
            smoke.finish(tag, status)
            smoke.require(tag, read_private(source) == before and not any(state.glob('request-*')),
                          'input changed or private request survived tree wait')
            smoke.require(tag, not os.path.lexists(drive / 'FineWineInput/input.msi'), 'unexpected C: staging')
    smoke.start('check', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', BUILDER, 'check'))
    smoke.require('check', b'msi-fixture: no registered product or C: staging' in smoke.finish('check').splitlines(),
                  'unexpected product state or staging file')
    smoke.require('A-running', smoke.query('running', 'A').get('running') == [], 'runner still active after tree wait')


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('root', type=Path, help='trusted packaged FEX runner')
    parser.add_argument('--work', type=Path, required=True, help='new directory for private logs')
    parser.add_argument('--fixture-only', action='store_true', help='do not launch msiexec')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    if not (root / 'runner.py').is_file() or args.work.resolve().is_relative_to(root):
        parser.error('choose a packaged runtime and a new, separate work directory')
    os.umask(0o077)
    args.work.mkdir(mode=0o700, exist_ok=False)
    work = args.work.resolve(strict=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='home-') as directory:
        home = Path(directory)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home, args.fixture_only)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            if not smoke.cleanup():
                raise RuntimeError('disposable prefix shutdown failed')
    print('fex-x64-msi: PASS' + (' (database creation only)' if args.fixture_only else ' (read-only staging, 0 and 1603)'))


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-msi: FAIL: {error}')
