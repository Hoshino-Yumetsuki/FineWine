#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run the self-built AMD64 ExQueueWorkItem or SeQueryInformationToken pair.

python3 -IB tests/runtime/fex-x64-work-items.py [--token] ROOT --fixtures NEW_C_TREE --work NEW_LOG_DIR
Use driver-work-item-build.sh for the C: tree and a new log path on the same
APFS volume as ROOT. No installed prefix, driver path or command is accepted.
For the token-only fixture pass --token to both the builder and this harness.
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


DRIVERS = runpy.run_path(str(Path(__file__).with_name('fex-x64-drivers.py')))
SMOKE = DRIVERS['SMOKE']
require = DRIVERS['require']


class TokenSmoke(SMOKE['Smoke']):
    def failure(self, tag, reason):
        # The usual smoke diagnostic includes a raw tail of the runtime log.
        return RuntimeError(f'{tag}: token fixture failed; see private logs')


def verify(output, stderr):
    lines = output.decode('ascii').splitlines()
    require(len(lines) == 5 and lines[-1] == 'driver-work-item: PASS (stopped, host exited 0, service deleted)',
            f'unexpected work-item output: {lines[-5:]}')
    header = re.fullmatch(r'driver-work-item: host=([1-9]\d*) caller=([1-9]\d*) callbacks=3 freed=1 failure_line=0', lines[0])
    require(header, f'bad callback counts: {lines[0]}')
    host, caller = map(int, header.groups())
    pids = set()
    for i, line in enumerate(lines[1:4]):
        record = re.fullmatch(rf'worker\[{i}\] tid=([1-9]\d*) pid=([1-9]\d*) irql=0', line)
        require(record and int(record[1]) != caller, f'invalid worker: {line}')
        pids.add(int(record[2]))
    require(len(pids) == 1, 'workers disagree on the system process')

    # A crash or host shutdown is not a successful unload request. Match
    # the SCM lifecycle to the live host the controller opened and joined.
    trace = re.compile(rb'([0-9a-f]+):[0-9a-f]+:trace:driverinit:(?:init|unload)_driver '
                       rb'Service L"FineWineWorkItem": (.*)$')
    records = [(int(m[1], 16), m[2]) for line in stderr.splitlines() if (m := trace.search(line.rstrip()))]
    expected = [b'calling DriverEntry.', b'DriverEntry returned status 0.', b'calling DriverUnload (unload request).',
                b'DriverUnload returned.', b'unload cleanup status 0.']
    require(records == [(host, message) for message in expected], f'unexpected driver lifecycle: {records}')
    print('\n'.join(lines), flush=True)


def exercise(root, files, logs, home, controller, token):
    clone = home / 'runtime'
    session = DRIVERS['clone_runtime'](root, clone)
    session.write_text(DRIVERS['SESSION'])
    session.chmod(0o700)
    folder = session.parent / 'fixtures'
    folder.mkdir()
    (folder / DRIVERS['DRIVERS']).mkdir(parents=True)
    for name, data in files.items():
        (folder / name).write_bytes(data)

    tag = 'token' if token else 'work-items'
    smoke = (TokenSmoke if token else SMOKE['Smoke'])(clone, logs, home)
    del smoke.prefixes['B']
    smoke.env['PATH'] = '/usr/bin:/bin:/usr/sbin:/sbin'
    prefix = smoke.prefixes['A']
    config = prefix / 'finewine.json'
    meta = json.loads(config.read_bytes())
    meta['settings'] = {'debugChannels': '-all' if token else '-all,+pid,trace+driverinit'}
    config.write_text(json.dumps(meta))
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id']
    require(not os.path.lexists(state), 'expected a fresh runner UUID')
    try:
        hello = smoke.query('hello')
        require(hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME'], 'unexpected runner')
        require(smoke.query('check', 'A').get('ok') is True, 'runner check failed')
        smoke.start(tag, 'launch', 'A', '--path', SMOKE['CMD'], '--cwd', 'C:\\', args=('/d', '/c', 'C:\\' + controller))
        output = smoke.finish(tag)
        require(smoke.query('running', 'A').get('running') == [], 'runner still active after tree wait')
        require(DRIVERS['regular'](state / 'runner.owner') == os.fsencode(prefix), 'private state owner mismatch')
        if token:
            require(output.splitlines() == [b'driver-token: PASS (stopped, host exited 0, service deleted)'],
                    'missing or unexpected token fixture result')
        else:
            verify(output, smoke.log(tag, 'stderr').read_bytes())
    finally:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        if not smoke.cleanup():
            raise RuntimeError('runner cleanup failed')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument('root', type=Path, help='trusted packaged Wine 12 Darwin FEX runtime')
    parser.add_argument('--token', action='store_true', help='only the local primary-token query fixture')
    parser.add_argument('--fixtures', type=Path, required=True, help='output of driver-work-item-build.sh')
    parser.add_argument('--work', type=Path, required=True, help='new directory for logs')
    args = parser.parse_args()
    fixture = 'driver-token' if args.token else 'driver-work-item'
    controller = fixture + '.exe'
    files = DRIVERS['fixtures'](args.fixtures, (controller, DRIVERS['DRIVERS'] + fixture + '.sys'))
    root, logs = args.root.resolve(strict=True), args.work.resolve()
    DRIVERS['regular'](root / 'runner.py')
    DRIVERS['image'](root / 'probes/fex-x64-launch.exe')
    if logs.is_relative_to(root) or logs.is_relative_to(args.fixtures.resolve()):
        parser.error('--work must be outside both inputs')
    args.work.mkdir(mode=0o700, exist_ok=False)
    print(f'Logs: {logs}', flush=True)
    with tempfile.TemporaryDirectory(dir=logs, prefix='private-') as tmp:
        exercise(root, files, logs, Path(tmp), controller, args.token)
    print('driver-token: PASS' if args.token else 'fex-x64-work-items: PASS')


if __name__ == '__main__':
    os.umask(0o077)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.default_int_handler)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-work-items: FAIL: {error}')
