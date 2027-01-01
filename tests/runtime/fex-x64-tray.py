#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Visible, disposable AMD64 tray check: fex-x64-tray.py RUNNER --work NEW_DIRECTORY.

No clicks or screenshots. Win32 checks Explorer and the ordinary window; WSD
must independently show that window and the native status item transitions.
"""
import argparse
from pathlib import Path
import re
import runpy
import signal
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
PHASES = (b'control', b'add-a', b'version-a', b'modify-a', b'hide-a', b'hidden-tip-a', b'show-a',
          b'add-b', b'version-b', b'delete-a', b'modify-b', b'destroy-b')
# Hiding keeps the NSStatusItem, unlike explicit deletion or owner cleanup.
TRANSITIONS = [(b'add-a', b'shown'), (b'show-a', b'shown'), (b'add-b', b'shown'),
               (b'delete-a', b'removed'), (b'destroy-b', b'removed')]


def verify(output, log):
    lines = output.splitlines()
    header = re.fullmatch(rb'tray: shell=([1-9]\d*) control=([1-9]\d*) slot=([1-9]\d*) '
                          rb'a=([1-9]\d*)/([1-9]\d*) b=([1-9]\d*)/([1-9]\d*)', lines[0]) if lines else None
    if not header or len(set(header.group(1, 2, 4, 6))) != 4 or header[5] != header[7]:
        raise ValueError('expected Explorer, control and two different HWNDs using the same icon ID')
    expected = [b'tray: ' + phase + b' shell-hidden=1 control-visible=1' for phase in PHASES]
    if lines[1:] != expected + [b'fex-x64-tray: PASS (Win32 only)']:
        raise ValueError('incomplete Win32 calls or missing hidden Shell_TrayWnd / visible control evidence')

    # run-file forwards both writers to stderr. Never accept an eventual removal
    # during process teardown as evidence of NIM_DELETE or DestroyWindow.
    blocks = re.split(rb'(?m)^fex-x64-tray: phase=([a-z-]+)\r?$', log)
    if blocks[1::2] != [*PHASES, b'close']:
        raise ValueError('missing or reordered tray phase boundaries')
    stages = dict(zip(blocks[1::2], blocks[2::2]))
    receipts = re.compile(rb'(?m)^wsd: client ([1-9]\d*): native tray (shown|removed)\b')
    events = [(phase, pid, event) for phase, block in stages.items() for pid, event in receipts.findall(block)]
    if receipts.search(blocks[0]) or [(phase, event) for phase, _, event in events] != TRANSITIONS:
        raise ValueError(f'wrong WSD tray transitions: {[(phase, event) for phase, _, event in events]}')
    clients = {pid for _, pid, _ in events}
    if len(clients) != 1:
        raise ValueError('tray receipts span multiple WSD connections')
    tray = clients.pop()
    live = b''.join(stages[name] for name in PHASES)
    if re.search(rb'wsd: client ' + tray + rb' disconnected\b', live):
        raise ValueError('tray client disconnected before owner cleanup was verified')

    # WSD slots are connection-local. Scope the observation to this control's
    # lifetime and reject collisions, rather than guessing from a title or size.
    slot = header[3]
    created = re.compile(rb'(?m)^wsd: client ([1-9]\d*): window ' + slot + rb' \d+x\d+ px style ')
    owners = created.findall(live)
    if len(owners) != 1 or owners[0] == tray or not created.search(stages[b'control']):
        raise ValueError('missing or ambiguous ordinary control window')
    window = rb'(?m)^wsd: window ' + slot + rb' '
    if not re.search(window + rb'shown by macOS\r?$', live) or not re.search(window + rb'\[show\+1s\]: visible=1\b', live):
        raise ValueError('macOS did not confirm visibility of the Win32 control window')
    destroyed = re.compile(window + rb'\[destroy\]:')
    if destroyed.search(live) or not destroyed.search(stages[b'close']):
        raise ValueError('control did not survive until after both tray removals')


def exercise(smoke, home):
    smoke.require('hello', 'fex.native-tray.v1' in smoke.query('hello').get('features', []),
                  'missing native tray capability')
    exe = home / 'FineWineTray.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-municode',
                    HERE / 'fex-x64-tray.c', '-o', exe, '-lshell32', '-luser32'],
                   check=True, env=smoke.env, cwd=home, timeout=60)
    smoke.start('tray', 'run-file', 'A', '--file', exe)
    output = smoke.finish('tray')
    verify(output, smoke.log('tray', 'stderr').read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if not (root / 'runner.py').is_file() or work.is_relative_to(root):
        parser.error('need a packaged runner and a new work directory outside it')
    work.mkdir(mode=0o700, exist_ok=False)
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
                raise RuntimeError('failed to stop the disposable prefix')
    print('fex-x64-tray: PASS (3 native shows, explicit and owner removals, hidden Shell_TrayWnd, visible control)')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-tray: FAIL: {error}')
