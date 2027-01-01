#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Measure anonymous guest mappings with and without Darwin LKD zero backing.

python3 -IB tests/runtime/fex-x64-zero-pages.py RUNNER --case anon --work NEW_DIRECTORY

One 4 MiB region per invocation, one small fork after the sampling pass. Use a local
Zig and ld.lld, the runner's glibc, and no Wine prefix. A successful run means
valid measurements; `limitations` records evidence against a direct port.
"""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import selectors
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[2]
LOCAL = ROOT / 'build/fex-darwin'
SOURCE = Path(__file__).with_suffix('.c').resolve()
SHARED, = (ROOT / 'patches/runtime').glob('0036-*.patch')
# Match FEX's diagnostic 8 TiB offset mode. Validate the known transitions
# below and reject fallback to a different window rather than guessing.
BASE = 8 << 40
STAGES = ('warm baseline mapped read write reset reset_read decommit recommit_read misaligned '
          'mixed_none mixed_ro whole_none whole_ro rw rx mixed_rx mixed_after_data').split()
FIELDS = 'footprint rss protection region_bytes share_mode dirty resident copied'.split()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def shared_helpers():
    # Test the actual mapping loop, not a second implementation. Scale the
    # backing file down so a 4 MiB test crosses three reuse boundaries.
    body = SHARED.read_text().split('@@ -', 2)[1]
    code = ''.join(line[1:] for line in body.splitlines(keepends=True) if line.startswith('+')).rstrip()
    start = 'static int zero_pages_fd = -1;'
    size = 'static const size_t zero_pages_size = 32 * 1024 * 1024;'
    if code.count(start) != 1 or code.count(size) != 1 or not code.endswith('#endif'):
        raise ValueError('review the new 0036 mapping helpers')
    return code[code.index(start):].removesuffix('#endif').replace(size, 'static const size_t zero_pages_size = chunk;')


def build(tmp, root, zig, ld):
    env = dict(PATH='/usr/bin:/bin', HOME=str(tmp), TMPDIR=str(tmp), ZIG_GLOBAL_CACHE_DIR=str(tmp / 'zig-global'),
               ZIG_LOCAL_CACHE_DIR=str(tmp / 'zig-local'), CLANG_MODULE_CACHE_PATH=str(tmp / 'modules'))
    (tmp / 'bin').mkdir()
    (tmp / 'shared-zero.h').write_text(shared_helpers())
    commands = [
        ['cc', '-dynamiclib', '-O2', '-Wall', '-Werror', SOURCE, '-o', 'sample.dylib'],
        [zig, 'cc', '-target', 'x86_64-linux-gnu.2.36', '-O2', '-Wall', '-Werror', '-I.', '-c', SOURCE, '-o', 'probe.o'],
        [ld, '--threads=1', '-z', 'max-page-size=16384', '-dynamic-linker', '/lib64/ld-linux-x86-64.so.2',
         'probe.o', root / 'sysroot/usr/lib/x86_64-linux-gnu/libc.so.6', '-o', 'bin/probe'],
    ]
    for cmd in commands:
        subprocess.run(cmd, env=env, cwd=tmp, stdin=subprocess.DEVNULL, check=True, timeout=40)
    sample = ctypes.CDLL(str(tmp / 'sample.dylib')).measure
    sample.argtypes = [ctypes.c_int, ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint64)]
    sample.restype = ctypes.c_int
    return sample


def collect(proc, sample, records, events, progress):
    # One byte releases each checkpoint, like mem-reset-pages.c. Sample the
    # macOS process that owns the mapping, not guest /proc estimates or VSS.
    until = time.monotonic() + 30
    pending = b''
    with selectors.DefaultSelector() as ready:
        ready.register(proc.stdout, selectors.EVENT_READ)
        while True:
            if not ready.select(max(0, until - time.monotonic())):
                raise TimeoutError('LKD probe stopped responding')
            block = os.read(proc.stdout.fileno(), 4096)
            if not block:
                if pending:
                    raise ValueError('truncated probe record')
                return
            pending += block
            while b'\n' in pending:
                raw, pending = pending.split(b'\n', 1)
                line = raw.decode('ascii')
                if not line.startswith('sample '):
                    events.append(line)
                    print(line, file=progress, flush=True)
                    continue
                _, stage, address = line.split()
                if len(records) >= len(STAGES) or stage != STAGES[len(records)]:
                    raise ValueError(f'unexpected checkpoint {stage}')
                values = (ctypes.c_uint64 * len(FIELDS))()
                status = sample(proc.pid, BASE + int(address, 16), values)
                if status:
                    raise RuntimeError(f'cannot measure child at {stage}: {status}')
                records[stage] = dict(zip(FIELDS, values))
                print(stage, values[0], values[2], file=progress, flush=True)
                proc.stdin.write(b'+')


def run(work, tmp, root, kind, sample):
    home = tmp / kind
    home.mkdir()
    for d in ('tmp', 'shm', 'family'):
        (home / d).mkdir()
    # LKD uses short Unix socket names. A private host cwd and explicit
    # family directory keep its temporary sockets and cleanup local.
    env = dict(HOME=str(home), TMPDIR='.', PATH='/usr/bin:/bin', LKD_FAMSVC_DIR='./family',
               FEXDARWIN_LKD='1', FEXDARWIN_ROOT=str(root / 'sysroot'), FEXDARWIN_ROOT_RO='1',
               FEXDARWIN_GUEST_BASE=hex(BASE), FEXDARWIN_BIND=f'/opt/probe={tmp / "bin"}:ro',
               LKD_HOST_TMP=str(home / 'tmp'), LKD_HOST_SHM=str(home / 'shm'), FEXDARWIN_SUPERVISOR_PID=str(os.getpid()))
    if kind == 'host':
        # Only LKD receives the host-side option and its private scratch root.
        env.update(LKD_FINEWINE_ZERO_PAGES='1', LKD_FINEWINE_ZERO_DIR=str(home))
    args = [root / 'bin/fexdarwin-run', '--cwd', '/tmp', '--env', 'HOME=/tmp', '--env', 'LANG=C',
            '--env', 'FINEWINE_ZERO_PAGES=' + ('1' if kind == 'file' else '0'), '/opt/probe/probe', 'anon' if kind == 'host' else kind]
    records, events = {}, []
    log = work / f'{kind}.stderr'
    # Avoid Popen.__exit__'s unbounded wait after an expired deadline.
    with log.open('xb') as err, (work / f'{kind}.progress').open('x') as progress:
        proc = subprocess.Popen(args, env=env, cwd=home, bufsize=0, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=err, start_new_session=True)
        try:
            collect(proc, sample, records, events, progress)
            code = proc.wait(timeout=5)
        finally:
            proc.stdin.close()
            proc.stdout.close()
            try:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=3)
            finally:
                report = dict(samples=records, events=events, exit=proc.returncode)
                (work / f'{kind}.json').write_text(json.dumps(report, indent=2) + '\n')
    if code or events[-1:] != ['done'] or list(records) != STAGES:
        raise RuntimeError(f'{kind} failed, exit={code}; see {log}')
    if b'guest window wanted' in log.read_bytes():
        raise RuntimeError('engine relocated the guest window')
    for stage, prot in [('mapped', 3), ('decommit', 0), ('whole_none', 0), ('whole_ro', 1), ('rw', 3), ('rx', 1)]:
        if records[stage]['protection'] != prot:
            raise ValueError(f'{kind}: wrong host protection at {stage}')
    if any(record['protection'] & 4 for record in records.values()):
        raise ValueError('host execute permission on guest data')
    fields = dict(re.findall(r'([a-z_]+)=(-?\d+)', ' '.join(events)))
    if fields.get('boundaries') != '32' or 'private_alias=PASS fork_cow=PASS' not in events:
        raise ValueError('incomplete mapping or fork checks')
    deltas = {stage: (v['footprint'] - records['baseline']['footprint']) // 1024 for stage, v in records.items()
              if stage in STAGES[1:STAGES.index('mixed_none')]}
    limitations = []
    for key in ('mixed_none', 'mixed_ro', 'mixed_rx_ro'):
        if fields.get(key) != '1':
            limitations.append(key + ': subpage did not fault')
    if fields.get('wipeonfork') != '0':
        limitations.append('MADV_WIPEONFORK unavailable')
    # Separate signal from sampling noise without declaring a product threshold.
    half_region = (4 << 20) // 2048  # half the measured region, in KiB
    if deltas['reset'] > deltas['write'] - half_region:
        limitations.append('reset did not release most of the private charge')
    if deltas['misaligned'] > 512:
        limitations.append('misaligned reservation charged before access')
    print(f'{kind}: footprint delta KiB {deltas}', flush=True)
    print(f'{kind}: {limitations}', flush=True)
    if kind == 'host' and (deltas['read'] > 1024 or deltas['write'] < 3072 or
                           deltas['reset_read'] > 1024 or deltas['recommit_read'] > 1024):
        raise ValueError('private-write or clean-read footprint did not match a shared zero backing')
    return dict(footprint_delta_KiB=deltas, limitations=limitations, events=events)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--case', choices=('anon', 'file', 'sealed', 'host'), required=True)
    parser.add_argument('--work', type=Path, required=True)
    parser.add_argument('--zig', type=Path, default=LOCAL / 'tool/zig/zig')
    parser.add_argument('--ld', type=Path, default=LOCAL / 'pe-lab/llvm-mingw/bin/ld.lld')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    work = args.work.absolute()
    if (platform.system() != 'Darwin' or platform.machine() != 'arm64' or os.sysconf('SC_PAGESIZE') != 16384 or
            not (root / 'bin/fexdarwin-run').is_file() or os.path.lexists(root / 'bin/fexdarwin.env') or
            not (root / 'sysroot').is_dir() or ';' in str(work.resolve()) or work.resolve().is_relative_to(root)):
        parser.error('need 16 KiB Apple Silicon, a packaged FEX runner and a new work directory outside the runner')
    work.mkdir(mode=0o700, exist_ok=False)
    work = work.resolve()
    report = dict(engine=digest(root / 'bin/fexdarwin-run'), shared=digest(SHARED), source=digest(SOURCE),
                  host_page=16384, guest_page=4096, sample_bytes=4 << 20, backing_bytes=(32 if args.case == 'host' else 1) << 20, cases={})
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        sample = build(Path(tmp), root, args.zig.absolute(), args.ld.absolute())
        report['cases'][args.case] = run(work, Path(tmp), root, args.case, sample)
        (work / 'summary.json').write_text(json.dumps(report, indent=2) + '\n')
    if report['engine'] != digest(root / 'bin/fexdarwin-run'):
        raise ValueError('engine changed during measurement')
    print('Measurements complete; inspect limitations before enabling any mapping change.')


if __name__ == '__main__':
    main()
