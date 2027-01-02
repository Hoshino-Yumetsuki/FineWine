#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Compare Win32, both CRTs and monotonic clocks with the Mac in a disposable headless prefix.

python3 -IB tests/runtime/fex-x64-clock.py RT --work NEW_DIR
RT is a packaged Darwin FEX runner. Keep the logs, not the HOME or Wine state.
"""

import argparse
from collections import namedtuple
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import tempfile
import time
from zoneinfo import ZoneInfo


SHARED = runpy.run_path(str(Path(__file__).with_name('fex-x64-shared.py')))
SMOKE = SHARED['SMOKE']
NAME = 'fex-x64-clock'
ROLES = ('parent', 'child')
KEYS = [(role, str(i)) for role in ROLES for i in range(2)]
CRTS = ('ucrtbase.dll', 'msvcrt.dll')
EPOCH = 116444736000000000  # Unix epoch in FILETIME ticks
Sample = namedtuple('Sample', 'hz qpc tick unbiased precise filetime nt utc local converted epoch')


def capture(smoke, fixture):
    # Smoke uses a regular stdout file. After each ready line, release just that read
    # and bound it by the host clocks, excluding Wine startup, Sleep and teardown.
    proc, started = smoke.jobs['clock']
    spans = []
    with smoke.log('clock', 'stdout').open('rb') as out:
        pending = b''
        for role, i in KEYS:
            key = f'{role} {i}'.encode()
            start = None
            while True:
                pending += out.readline()
                if not pending.endswith(b'\n'):
                    smoke.require('clock', proc.poll() is None and time.monotonic() - started < 120,
                                  f'missing sample for {role} {i}')
                    time.sleep(0.001)
                    continue
                line, pending = pending.rstrip(b'\r\n'), b''
                if line.startswith(b'ready '):
                    smoke.require('clock', start is None and line == b'ready ' + key, 'unexpected ready line')
                    start = time.monotonic_ns(), time.time_ns(), time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
                    (fixture / f'{role}-{i}').touch(exist_ok=False)
                elif line.startswith(b'sample '):
                    boot = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
                    wall, mono = time.time_ns(), time.monotonic_ns()
                    smoke.require('clock', start and line.startswith(b'sample ' + key + b' '), 'unexpected sample')
                    spans.append(dict(mono_lo=start[0], wall_lo=start[1], wall_hi=wall, mono_hi=mono,
                                      boot_lo=start[2], boot_hi=boot))
                    break
    smoke.log('clock', 'host.json').write_text(json.dumps(spans, indent=2) + '\n')
    return spans


def verify(output, spans, zone):
    lines = output.decode('ascii').splitlines()

    def record(prefix):
        matches = [line[len(prefix):] for line in lines if line.startswith(prefix)]
        if len(matches) != 1:
            raise ValueError(f'expected one {prefix.strip()} record, got {len(matches)}')
        return matches[0]

    samples = [line.split() for line in lines if line.startswith('sample ')]
    if (len(spans) != len(KEYS) or [tuple(v[1:3]) for v in samples] != KEYS or
            any(len(v) != 3 + len(Sample._fields) for v in samples)):
        raise ValueError('incomplete or unordered parent/child samples')
    readings = [Sample(*map(int, v[3:])) for v in samples]
    issues = []
    pids = set()
    for role, first, span in zip(ROLES, readings[::2], spans[::2]):
        for source in ('Win32', *CRTS):
            tz, tzdir = record(f'env {role} {source} ').split()
            if tz != '0' or tzdir != '0':
                issues.append(f'{role} {source}: TZ present={tz}, TZDIR present={tzdir} (expected both absent)')
        pid, static, dynamic = map(int, record(f'zone {role} ').split())
        pids.add(pid)
        host = datetime.fromtimestamp(span['wall_lo'] / 1e9, zone)
        offset = host.utcoffset().total_seconds() / 60
        guest = datetime.fromtimestamp((first.precise - EPOCH) / 1e7, timezone.utc)
        print(f'{role} pid={pid}: host start={host.isoformat()} guest UTC={guest.isoformat()} '
              f'offset={static}/{dynamic} min')
        if not static == dynamic == offset:
            issues.append(f'{role}: Windows offsets {static}/{dynamic}, host {offset:g} min')
        for dll in CRTS:
            for epoch in (first.epoch, first.epoch + 182 * 86400):
                utc = datetime.fromtimestamp(epoch, timezone.utc)
                prefix = f'crt {role} {dll} {epoch} '
                actual = record(prefix)
                expected = f'{utc:%Y-%m-%dT%H:%M:%S} {utc.astimezone(zone):%Y-%m-%dT%H:%M:%S} {epoch}'
                if actual != expected:
                    issues.append(f'{prefix}got {actual}, expected {expected}')
    if len(pids) != 2 or min(pids) <= 0:
        issues.append('expected distinct parent and child processes')

    for (role, index), s, h in zip(KEYS, readings, spans):
        tag = f'{role} {index}'
        # Linux CLOCK_BOOTTIME is Darwin CLOCK_MONOTONIC_RAW, including system sleep.
        # Bound the absolute QPC read by the ready/file/sample handshake, in 100 ns ticks.
        if not h['boot_lo'] // 100 <= s.qpc <= h['boot_hi'] // 100:
            issues.append(f'{tag}: QPC outside host continuous clock window')
        lo, hi = h['wall_lo'], h['wall_hi']
        if not (0 <= hi - lo <= 50_000_000 and 0 < h['mono_hi'] - h['mono_lo'] <= 50_000_000):
            issues.append(f'{tag}: inconclusive host sample window')
        if not lo // 10**9 <= s.epoch <= hi // 10**9:
            issues.append(f'{tag}: CRT epoch outside host window')
        shift = int(datetime.fromtimestamp(s.epoch, zone).utcoffset().total_seconds()) * 10_000_000
        if s.converted != s.utc + shift:
            issues.append(f'{tag}: wrong UTC to local conversion')
        # Allow 5 ms for precise reads and one coarse timer interval for other APIs.
        for api, value in [('precise', s.precise), ('FILETIME', s.filetime), ('NT', s.nt),
                           ('UTC', s.utc), ('local', s.local - shift)]:
            ns = (value - EPOCH) * 100
            tolerance = 5_000_000 if api == 'precise' else 20_000_000
            if not lo - tolerance <= ns <= hi + tolerance:
                issues.append(f'{tag}: {api} outside host window')

    hz = readings[0].hz
    if hz != 10_000_000 or any(s.hz != hz for s in readings):
        raise ValueError('expected constant 10 MHz QueryPerformanceFrequency')
    # Also compare elapsed intervals, including the parent -> child handoff.
    for i, (a, b) in enumerate(zip(readings, readings[1:])):
        left, right = spans[i:i + 2]
        lo = (right['mono_lo'] - left['mono_hi']) / 1e6
        hi = (right['mono_hi'] - left['mono_lo']) / 1e6
        qpc = (b.qpc - a.qpc) * 1000 / hz
        tick, unbiased = b.tick - a.tick, (b.unbiased - a.unbiased) / 10000
        label = ('parent', 'handoff', 'child')[i]
        print(f'{label}: host=[{lo:.3f},{hi:.3f}] ms QPC={qpc:.3f} ms ({hz} Hz) '
              f'Tick64={tick} ms unbiased={unbiased:.3f} ms')
        if label != 'handoff' and qpc < 990:
            issues.append(f'{label}: Sleep(1000) returned early')
        for name, ms, slack in [('QPC', qpc, 5), ('Tick64', tick, 32), ('unbiased', unbiased, 32)]:
            if ms < 0 or not lo - slack <= ms <= hi + slack:
                issues.append(f'{label}: {name} disagrees with host monotonic clock')
    if issues:
        raise ValueError('; '.join(issues) + '; see clock.stdout and clock.host.json')


def exercise(smoke, home):
    flags = ('-Wall', '-Wextra', '-Werror', '-mconsole', '-ladvapi32', '-lntdll')
    SHARED['build'](smoke, home, {NAME: (flags, None)})
    # Only the fixed cmd.exe route is headless. Never use run-file for this probe.
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    prefix = smoke.prefixes['A']
    meta = json.loads((prefix / 'finewine.json').read_bytes())
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id']
    drive = state / 'home/prefix/drive_c'
    if drive.resolve(strict=True) != drive or (state / 'runner.owner').read_bytes() != os.fsencode(prefix):
        raise RuntimeError('unexpected disposable drive or owner')
    fixture = drive / 'FineWineClock'
    fixture.mkdir(mode=0o700)
    (home / f'{NAME}.exe').rename(fixture / 'clock.exe')
    # Read the system zone rules, not the shell's TZ or today's fixed offset.
    with open('/etc/localtime', 'rb') as f:
        zone = ZoneInfo.from_file(f)
    smoke.start('clock', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', r'C:\FineWineClock\clock.exe'))
    spans = capture(smoke, fixture)
    verify(smoke.finish('clock'), spans, zone)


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
    print(f'{NAME}: PASS (AMD64 parent/child, TZ and TZDIR absent, Win32, UCRT, MSVCRT, QPC)')


if __name__ == '__main__':
    os.umask(0o077)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, OverflowError) as error:
        sys.exit(f'{NAME}: FAIL: {error}')
