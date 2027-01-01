#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Headless sync selection test, with a fresh HOME and a single disposable FEX UUID.

python3 -IB tests/runtime/fex-x64-sync.py RUNNER --lkd-only
python3 -IB tests/runtime/fex-x64-sync.py RUNNER --work NEW_DIRECTORY
"""

import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
TRACE = '-all,+pid,trace+fexsync'
# The shared persistence spelling is not the name of the FEX implementation.
CASES = (('default', None, True), ('standard', 'standard', False), ('restored', 'msync', True))
BACKEND = re.compile(rb'^([0-9a-f]+):[0-9a-f]+:trace:fexsync:server_init_process_done backend=(ntsync|server)$')
PROBE = re.compile(rb'^fex-x64-sync: PASS parent=([0-9a-f]+) child=([0-9a-f]+)$')


def verify(stdout, stderr, expected):
    """Require evidence from both processes, not just cmd or a startup service."""
    passed = [m for line in stdout.splitlines() if (m := PROBE.fullmatch(line))]
    if len(passed) != 1:
        raise ValueError('expected one successful synchronization probe')
    parent, child = (int(pid, 16) for pid in passed[0].groups())
    if not parent or not child or parent == child:
        raise ValueError('missing distinct parent and child PIDs')
    seen = set()
    for line in stderr.splitlines():
        if b':fexsync:' not in line:
            continue
        match = BACKEND.fullmatch(line)
        if not match or match[2] != expected:
            raise ValueError('malformed trace or inconsistent synchronization backend')
        pid = int(match[1], 16)
        if not pid or pid in seen:
            raise ValueError('invalid or duplicate process handshake')
        seen.add(pid)
    if not {parent, child} <= seen:
        raise ValueError('missing parent or child synchronization handshake')
    return len(seen)


def lkd_only(root):
    """Check the packaged host switch without starting Wine, a prefix, or WSD."""
    # Private family directory avoids scanning for stale LKD instances. Keep
    # socket paths short and use only the runner's read-only guest sysroot.
    check = '''
        test -c /dev/null && test -z "${LKD_NTSYNC+x}" || exit 10
        if test -e /dev/ntsync; then
            test -c /dev/ntsync || exit 11
            exec 3</dev/ntsync
            echo opened
        else
            echo absent
        fi
    '''
    for tag, _, enabled in CASES:
        expected = b'opened' if enabled else b'absent'
        with tempfile.TemporaryDirectory(prefix='fw-sync-', dir='/private/tmp') as tmp:
            home = Path(tmp)
            for name in ('tmp', 'shm', 'family'):
                (home / name).mkdir(mode=0o700)
            env = dict(HOME=tmp, TMPDIR=str(home / 'tmp'), PATH='/usr/bin:/bin',
                       FEXDARWIN_LKD='1', FEXDARWIN_ROOT=str(root / 'sysroot'), FEXDARWIN_ROOT_RO='1',
                       LKD_HOST_TMP=str(home / 'tmp'), LKD_HOST_SHM=str(home / 'shm'),
                       LKD_FAMSVC_DIR=str(home / 'family'), FEXDARWIN_SUPERVISOR_PID=str(os.getpid()))
            if not enabled:
                env['LKD_NTSYNC'] = '0'
            proc = subprocess.run([root / 'bin/fexdarwin-run', '--cwd', '/tmp', '/bin/sh', '-ec', check],
                                  env=env, cwd=home, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  check=True, timeout=30)
            if proc.stdout.splitlines() != [expected]:
                raise ValueError(f'{tag}: expected /dev/ntsync {expected!r}, got {proc.stdout!r}')
            print(f'LKD {tag}: /dev/ntsync {expected.decode()}', flush=True)


def check_plans(smoke):
    # Check the production decoder before creating a Wine prefix. 1/0 and strings
    # are not valid JSON booleans even if they would be truthy in Python.
    root = smoke.runner.parent
    env = {k: smoke.env[k] for k in ('HOME', 'TMPDIR', 'LANG', 'LC_ALL') if k in smoke.env}
    plans = []
    for tag, stored, enabled in CASES:
        settings = {'debugChannels': TRACE}
        if stored is not None:
            settings['syncMode'] = stored
        output = subprocess.check_output([root / 'bin/FineWineRunnerPlan'], input=json.dumps(settings).encode(),
                                         cwd=root, env=env, timeout=10)
        if json.loads(output).get('ntSync') is not enabled:
            raise ValueError(f'{tag}: expected ntSync={enabled} from FineWineRunnerPlan')
        plans.append((tag, settings, enabled))
    return plans


def exercise(smoke, home):
    # cmd.exe is the runner's headless launch path. No graphical run-file session.
    plans = check_plans(smoke)
    metadata = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(metadata.read_bytes())
    exe = home / 'sync.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-municode', '-s',
                    HERE / 'fex-x64-sync.c', '-o', exe], env=smoke.env, cwd=home, check=True, timeout=30)
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    smoke.require('boot', b':fexsync:' not in smoke.log('boot', 'stderr').read_bytes(), 'unexpected default trace')
    drive = home / 'Library/Application Support/FineWine-FEX-Darwin' / data['id'] / 'home/prefix/drive_c'
    if drive.resolve(strict=True) != drive:
        raise ValueError('redirected test drive')
    with (drive / 'FineWineSync.exe').open('xb') as dest:
        dest.write(exe.read_bytes())

    # Opposite ambient values must never replace the runner's per-launch decision.
    for tag, settings, enabled in plans:
        expected = b'ntsync' if enabled else b'server'
        smoke.env['LKD_NTSYNC'] = '0' if enabled else '1'
        smoke.env['WINEMSYNC'] = '1'
        data['settings'] = settings
        metadata.write_text(json.dumps(data))
        smoke.start(tag, 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', r'C:\FineWineSync.exe'))
        out = smoke.finish(tag)
        count = verify(out, smoke.log(tag, 'stderr').read_bytes(), expected)
        print(f'{tag}: {count} handshakes, backend={expected.decode()}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--work', type=Path)
    group.add_argument('--lkd-only', action='store_true')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    if not (root / 'bin/fexdarwin-run').is_file() or not (root / 'sysroot').is_dir() or os.path.lexists(root / 'bin/fexdarwin.env'):
        parser.error('expected a packaged runner without development overrides')
    if args.lkd_only:
        lkd_only(root)
        print('fex-x64-sync (device only): PASS')
        return
    work = args.work.absolute()
    if work.resolve().is_relative_to(root):
        parser.error('choose a new work directory outside the runner')
    work.mkdir(mode=0o700, exist_ok=False)
    with tempfile.TemporaryDirectory(dir=work.resolve()) as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work.resolve(), home)
        del smoke.prefixes['B']
        try:
            exercise(smoke, home)
        finally:
            if not smoke.cleanup():
                raise RuntimeError('test prefix did not stop')
    print('fex-x64-sync: PASS')


if __name__ == '__main__':
    os.umask(0o077)
    main()
