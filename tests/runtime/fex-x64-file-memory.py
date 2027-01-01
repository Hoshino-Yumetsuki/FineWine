#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check Win32 short names and Win32/NT memory reporting in one disposable FEX prefix.

python3 -IB tests/runtime/fex-x64-file-memory.py RT --work NEW_DIR
RT is a packaged Darwin FEX runner. Keep the logs, not the HOME or Wine state.
"""

import argparse
from collections import namedtuple
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import tempfile
import uuid


SHARED = runpy.run_path(str(Path(__file__).with_name('fex-x64-shared.py')))
SMOKE = SHARED['SMOKE']
NAME = 'fex-x64-file-memory'
FEATURE = 'fex.file-memory-options.v1'
SFN = 'WINE_DISABLE_SFN'
RAM = 'WINE_RAM_REPORTING_BIAS'
ARGS = ('/d', '/c', r'C:\FWTEST\probe.exe')
BOTH = {SFN: '1', RAM: '1024'}
# Re-launch the same prefix to exercise resets, not just fresh boot defaults.
# tag, prefix options, program overrides, expected alias, expected reduction (MiB)
CASES = (
    ('default', {}, None, 1, 0),
    ('sfn', {SFN: '1'}, None, 0, 0),
    ('memory', {RAM: '1024'}, None, 1, 1024),
    ('both', BOTH, None, 0, 1024),
    ('override', BOTH, {SFN: '0', RAM: '257'}, 1, 257),
    ('reset', BOTH, {SFN: '', RAM: ''}, 1, 0),
    ('zero', {SFN: '0', RAM: '0'}, None, 1, 0),
    ('program-only', {}, {SFN: '1', RAM: '1048576'}, 0, 1048576),
    ('removed', {}, None, 1, 0),
)
Sample = namedtuple('Sample', 'pid alias physical page pages pagefile available commit')


def samples(output):
    rows = [line.split() for line in output.decode('ascii').splitlines() if line.startswith('result ')]
    if (any(len(row) != len(Sample._fields) + 2 for row in rows) or
            [row[1] for row in rows] != ['parent', 'child']):
        raise ValueError('expected one parent and one child result')
    parent, child = (Sample(*map(int, row[2:])) for row in rows)
    if parent.pid == child.pid or min(parent.pid, child.pid) <= 0:
        raise ValueError('expected distinct parent and child processes')
    return parent, child


def launch(smoke, home, tag, program):
    # Only the fixed cmd.exe route is headless. Never use run-file for this probe.
    if program is None:
        smoke.start(tag, 'launch', 'A', '--path', SMOKE['CMD'], args=ARGS)
    else:
        policy = home / 'tmp' / f'finewine-fex-launch-{uuid.uuid4()}.json'
        request = dict(isCommand=True, arguments=ARGS, environment=[dict(name=k, value=v) for k, v in program.items()])
        with policy.open('x', encoding='utf-8') as f:
            json.dump(request, f)
        smoke.start(tag, 'launch', 'A', '--path', SMOKE['CMD'], '--launch-policy', policy)
    return samples(smoke.finish(tag))


def exercise(smoke, home):
    flags = ('-std=c11', '-Wall', '-Wextra', '-Werror', '-mconsole', '-ladvapi32', '-lntdll')
    SHARED['build'](smoke, home, {NAME: (flags, None)})
    # Ambient host values must never switch on options in this guest.
    smoke.env.update(BOTH)
    issues = []
    features = smoke.query('hello').get('features')
    if not isinstance(features, list) or FEATURE not in features:
        issues.append(f'runner does not advertise {FEATURE}')
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    prefix = smoke.prefixes['A']
    metadata = prefix / 'finewine.json'
    meta = json.loads(metadata.read_bytes())
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id']
    drive = state / 'home/prefix/drive_c'
    if drive.resolve(strict=True) != drive or (state / 'runner.owner').read_bytes() != os.fsencode(prefix):
        raise RuntimeError('unexpected disposable drive or owner')
    fixture = drive / 'FWTEST'
    fixture.mkdir(mode=0o700)
    (home / f'{NAME}.exe').rename(fixture / 'probe.exe')
    canary = fixture / 'Long ordinary file name for alias check.textfile'
    canary.write_bytes(b'original')
    baseline = None
    for tag, container, program, alias, reduction in CASES:
        rows = [dict(id=str(uuid.uuid4()), name=k, value=v) for k, v in container.items()]
        data = json.dumps(dict(meta, settings=dict(environment=rows))).encode()
        metadata.write_bytes(data)
        parent, child = launch(smoke, home, tag, program)
        smoke.require(tag, metadata.read_bytes() == data and canary.read_bytes() == b'original',
                      'runner changed saved settings or long-name fixture')
        if baseline is None:
            baseline = parent
        # A bias larger than physical RAM must leave one usable guest page, not wrap.
        expected = max(baseline.page, baseline.physical - (reduction << 20))
        for role, s in [('parent', parent), ('child', child)]:
            print(f'[{tag}] {role} pid={s.pid} alias={s.alias} physical={s.physical} bytes', flush=True)
            if (s.page != baseline.page or s.page <= 0 or s.pages <= 0 or s.page * s.pages != s.physical or
                    not 0 <= s.available <= s.pages or s.commit < s.pages or s.pagefile < s.physical):
                issues.append(f'{tag} {role}: inconsistent NT/Win32 sample: {s}')
            if (s.alias, s.physical) != (alias, expected):
                issues.append(f'{tag} {role}: got alias={s.alias} physical={s.physical}, expected {alias}/{expected}')
    if issues:
        raise RuntimeError('\n'.join(issues))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('root', type=Path, metavar='RT')
    parser.add_argument('--work', type=Path, required=True, help='new directory outside RT for logs')
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.absolute()
    if (work.resolve().is_relative_to(root) or not (root / 'runner.py').is_file() or
            not (root / 'bin/fexdarwin-run').is_file()):
        parser.error('expected a packaged Darwin FEX runner and separate work directory')
    work.mkdir(mode=0o700, exist_ok=False)
    work = work.resolve(strict=True)
    print(f'Logs: {work}', flush=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='home-') as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            if not smoke.cleanup():
                raise RuntimeError('disposable runner cleanup failed')
    print(f'{NAME}: PASS ({len(CASES)} AMD64 parent/child cases, short names and physical memory)')


if __name__ == '__main__':
    os.umask(0o077)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError) as error:
        sys.exit(f'{NAME}: FAIL: {error}')
