#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Verify SCM dispatcher startup with a real, test-only AMD64 Windows service.

python3 -IB tests/runtime/fex-x64-scm.py RUNTIME --work NEW_LOG_DIR
Only the disposable runtime clone and private HOME are used for changes.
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
DRIVERS = runpy.run_path(str(HERE / 'fex-x64-drivers.py'))
SMOKE = DRIVERS['SMOKE']
API = runpy.run_path(str(HERE / 'service-api-check.py'))
KEY = r'HKLM\System\CurrentControlSet\Control'
DEBUG = '-all,+timestamp,+pid,trace+scmstart,trace+serviceapi'


def prepare(root, home):
    clone = home / 'runtime'
    session = DRIVERS['clone_runtime'](root, clone)
    # Keep the normal bootstrap, runner, launcher, input staging and wait tree.
    # Explicit test consent exists only in this fresh private clone.
    body = session.read_text()
    if not body.startswith('#!/bin/sh\n'):
        raise ValueError('unexpected runner session')
    body = body.replace('#!/bin/sh\n', '#!/bin/sh\nexport FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX"\n', 1)
    session.write_text(body)
    return clone


def configure(prefix):
    path = prefix / 'finewine.json'
    meta = json.loads(path.read_bytes())
    meta['settings'] = {'debugChannels': DEBUG}
    path.write_text(json.dumps(meta))


def registry(smoke, tag, kind, value):
    # A distinct Wine session is essential: services.exe reads this key once.
    smoke.start(tag, 'launch', 'A', '--path', SMOKE['CMD'], args=(
        '/d', '/c', 'reg.exe', 'add', KEY, '/v', 'ServicesPipeTimeout', '/t', kind, '/d', value, '/f'))
    smoke.finish(tag)


def controller_trace(lines, controller, thread, code):
    # Boot services can use the same APIs. Only the probe's own controller
    # thread can supply the ordered evidence, including the final query.
    events = [m['event'] for line in lines if (m := API['RECORD'].fullmatch(line)) and
              (m['pid'], m['tid']) == (controller, thread)]
    if events.count(API['DEMAND']) != 1:
        return False
    remaining = iter(events[events.index(API['DEMAND']) + 1:])
    event = next(remaining, None)
    while event == b'StartServiceW win32=1055':  # ERROR_SERVICE_DATABASE_LOCKED
        event = next(remaining, None)
    if event != f'StartServiceW win32={code}'.encode():
        return False

    def query(state):
        return f'QueryServiceStatusEx type=16 state={state} win32=0'.encode()

    event = next(remaining, None)
    while event == query(2):  # START_PENDING
        event = next(remaining, None)
    if not code:
        if event != query(4):  # RUNNING before STOP
            return False
        stop = re.fullmatch(rb'ControlService control=1 type=16 state=([134]) win32=0', next(remaining, b''))
        if not stop:
            return False
        event = next(remaining, None)
        if stop[1] == b'1' and event != query(1):
            return False
        while stop[1] == b'4' and event == query(4):
            event = next(remaining, None)
    while event == query(3):  # STOP_PENDING
        event = next(remaining, None)
    return event == query(1) and next(remaining, None) is None


def verify(smoke, tag, mode, delay, limit):
    result = smoke.finish(tag)
    summary = result.decode('ascii').splitlines()
    smoke.require(tag, len(summary) == 2 and summary[-1] == 'fex-x64-scm: PASS', f'bad service result {result[-512:]!r}')
    fields = dict(item.split('=', 1) for item in summary[0].split()[1:])
    pid, code = int(fields['pid']), 0 if mode == 'success' else 1053
    smoke.require(tag, pid > 0 and fields['observed'] == '1' and fields['guest_machine'] == '0x8664' and
                  fields['mode'] == mode and
                  int(fields['error']) == code and int(fields['delay_ms']) == delay and
                  int(fields['running']) == (mode == 'success') and fields['stopped'] == fields['deleted'] == '1' and
                  (mode != 'success' or fields['exit'] == '0') and
                  (mode != 'exit' or fields['exit'] == '89'), f'unexpected service evidence: {summary[0]}')
    lines = smoke.log(tag, 'stderr').read_bytes().splitlines(keepends=True)
    API['check'](lines, format_only=True)
    setting = f'connect_ms={limit} control_ms={10000 if limit == 30000 else limit}'.encode()
    smoke.require(tag, any(line.rstrip().endswith(b':trace:scmstart:load_registry_parameters ' + setting)
                           for line in lines), 'SCM timeout selection did not match')
    outcome = {'success': 'connected', 'exit': 'exited', 'timeout': 'timeout'}[mode]
    pattern = re.compile(rb':trace:scmstart:process_send_start_message pid=([0-9a-f]+) stage=connect result=' +
                         outcome.encode() + rb' elapsed=([0-9]+) limit=' + str(limit).encode() + rb' error=([0-9]+)$')
    # Correlate the controller's observed process with services.exe. A
    # successful connection from a boot service is not evidence for this one.
    matches = [m for line in lines if (m := pattern.search(line.rstrip())) and int(m[1], 16) == pid]
    smoke.require(tag, len(matches) == 1, f'no unique SCM {outcome} trace for service {pid}')
    elapsed = int(matches[0][2])
    if mode == 'exit':
        valid = elapsed < 5000
    elif mode == 'timeout':
        valid = limit - 100 <= elapsed < delay
    else:
        valid = elapsed + 100 >= delay and int(matches[0][3]) == 0
    smoke.require(tag, valid, f'unexpected {outcome} after {elapsed} ms')
    smoke.require(tag, controller_trace(lines, fields['controller'].encode(), fields['thread'].encode(), code),
                  'missing or invalid controller service lifecycle through STOPPED')
    print(f'[{tag}] {summary[0]}', flush=True)


def exercise(smoke, home):
    program = home / 'scm.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-municode', '-s',
                    HERE / 'fex-x64-scm.c', '-o', program, '-ladvapi32'], cwd=home, env=smoke.env, check=True, timeout=60)
    DRIVERS['image'](program)
    for prefix in smoke.prefixes.values():
        configure(prefix)
    # A short limit on A must not shorten B's slow, cold dispatcher startup.
    registry(smoke, 'set-dword', 'REG_DWORD', '2000')
    smoke.start('slow', 'run-file', 'B', '--file', program, args=('12000', 'success'))
    smoke.start('timeout', 'run-file', 'A', '--file', program, args=('5000', 'timeout'))
    verify(smoke, 'timeout', 'timeout', 5000, 2000)
    verify(smoke, 'slow', 'success', 12000, 30000)
    for tag, kind, value, delay, mode, limit in (
        ('string', 'REG_SZ', '1800', 4500, 'timeout', 1800),
        ('negative', 'REG_SZ', '-1', 0, 'exit', 30000),
        ('overflow', 'REG_SZ', '42949672960', 0, 'exit', 30000),
        ('infinite', 'REG_DWORD', '4294967295', 0, 'exit', 30000),
        ('zero', 'REG_DWORD', '0', 350, 'success', 30000),
    ):
        registry(smoke, 'set-' + tag, kind, value)
        smoke.start(tag, 'run-file', 'A', '--file', program, args=(str(delay), mode))
        verify(smoke, tag, mode, delay, limit)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', type=Path, required=True)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if work.is_relative_to(root):
        parser.error('--work must be outside the runtime')
    args.work.mkdir(mode=0o700, exist_ok=False)
    with tempfile.TemporaryDirectory(dir=work, prefix='private-') as directory:
        home = Path(directory)
        smoke = SMOKE['Smoke'](prepare(root, home), work, home)
        try:
            exercise(smoke, home)
        finally:
            for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(sig, signal.SIG_IGN)
            if not smoke.cleanup():
                raise RuntimeError('runner cleanup failed')
    print('fex-x64-scm: PASS')


if __name__ == '__main__':
    os.umask(0o077)
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, signal.default_int_handler)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-scm: FAIL: {error}')
