#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline Darwin arm64 watch regressions and optional paired benchmark for shared mappings.

python3 -IB tests/runtime/mm-watch.py --pairs 15
Uses the pinned Git object (never the checkout's files) and two independent
Release builds. No Wine, FEX process, prefix, or window server is needed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
from statistics import median
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
LOCAL = ROOT / 'build/fex-darwin'
PIN = '44a589cadcc783cbbeb66e929f9bbbad3ad3adf0'
PATCHES = [ROOT / 'patches/fex-darwin/kernel' / name for name in (
    '0002-index-shared-watch-spans.patch', '0004-invalidate-shared-remap-growth.patch',
    '0005-watch-write-order.patch', '0006-publish-protected-watches.patch',
    '0007-inherit-shared-remap-watches.patch', '0009-rollback-unprotected-aliases.patch')]
SOURCE = Path(__file__).with_suffix('.c').resolve()
CASES = ('watch', 'shpart', 'vma', 'guard', 'map', 'shm', 'file', 'fork', 'window')


def run(directory, *cmd, log=None):
    result = subprocess.run(cmd, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, timeout=180)
    if log:
        (directory / log).write_text(result.stdout)
    if result.returncode:
        raise SystemExit(f'{cmd[0]} exited {result.returncode}:\n{result.stdout[-3000:]}')
    return result.stdout


def build(folder, archive, patched, cases):
    folder.mkdir()
    run(folder, '/usr/bin/bsdtar', '-xf', archive, '--no-same-owner')
    if patched:
        run(folder, '/usr/bin/git', 'init', '-q', '--template=')
        for patch in PATCHES:
            run(folder, '/usr/bin/git', 'apply', '--whitespace=error', '--include=lkd/**', '-p1', patch)
    run(folder, 'cmake', '-G', 'Ninja', '-S', 'lkd', '-B', 'build', '-DCMAKE_BUILD_TYPE=Release',
        '-DCMAKE_OSX_ARCHITECTURES=arm64', '-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0',
        '-DCMAKE_C_COMPILER=/usr/bin/clang', log='configure.log')
    run(folder, 'cmake', '--build', 'build', '--parallel', '4', '--target', 'lkd', 'lkdtest',
        *(f'test_mm_{case}' for case in cases), log='build.log')
    cc = ['/usr/bin/clang', '-arch', 'arm64', '-mmacosx-version-min=15.0', '-O3', '-DNDEBUG', '-std=gnu11',
          '-fno-omit-frame-pointer', '-D_DARWIN_C_SOURCE', '-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter',
          '-Ilkd/tests/support', '-Ilkd/tests', '-Ilkd/include', '-Ilkd/src/include', '-Ilkd/src/mm']
    support = 'build/lib/liblkdtest.a'
    library = 'build/lib/liblkd.a'
    run(folder, *cc, SOURCE, support, f'-Wl,-force_load,{library}', '-o', 'mm-watch')
    checks = [run(folder, './mm-watch', log='mm-watch.log').strip()]
    for case in cases:
        checks.append(case + ': ' + run(folder, f'./build/tests/test_mm_{case}', log=case + '.log').splitlines()[-1])
    if patched:
        checks.append(run(folder, './mm-watch', '--order', log='order.log').strip())
        # Interpose allocation and host protection only in the fault-test archive.
        run(folder, *cc, '-Drealloc=mm_watch_realloc', '-c', 'lkd/src/mm/vma.c', '-o', 'vma.c.o')
        run(folder, *cc, '-Dmm_host_protect=mm_watch_protect', '-c', 'lkd/src/mm/watch.c', '-o', 'watch.c.o')
        shutil.copyfile(folder / library, folder / 'fault.a')
        run(folder, '/usr/bin/ar', '-r', 'fault.a', 'vma.c.o', 'watch.c.o')
        run(folder, *cc, '-DMM_WATCH_FAULTS', SOURCE, support, '-Wl,-force_load,fault.a', '-o', 'fault-test')
        checks.append(run(folder, './fault-test', log='fault.log').strip())
    (folder / 'checks.log').write_text('\n'.join(checks) + '\n')
    print(f'{folder.name}: {checks[0]}, {len(cases)} upstream suites passed', flush=True)


def measure(work, pairs, controls):
    results = {}
    for i in range(pairs):
        for side in ('AB' if i % 2 == 0 else 'BA'):
            text = run(work / side, './mm-watch', '--controls' if controls else '--bench', log=f'pair-{i:02d}.log')
            for line in text.splitlines():
                name, mappings, iterations, sync, cycle = line.split()
                case = results.setdefault(name, dict(mappings=int(mappings), iterations=int(iterations), A=[], B=[]))
                case[side].append(dict(sync_ns=float(sync), cycle_ns=float(cycle)))
    rows = ['case VMAs iterations metric A_ns B_ns median_A/B B_faster_pairs']
    for name, case in results.items():
        for key in ('sync_ns', 'cycle_ns'):
            a, b = ([row[key] for row in case[side]] for side in 'AB')
            if not len(a) == len(b) == pairs:
                raise SystemExit(f'incomplete pair for {name}')
            wins = sum(x > y for x, y in zip(a, b))
            rows.append(f"{name} {case['mappings']} {case['iterations']} {key} {median(a):.1f} {median(b):.1f} "
                        f'{median(a) / median(b):.3f} {wins}/{pairs}')
    (work / 'measurements.json').write_text(json.dumps(results, indent=2) + '\n')
    (work / 'summary.txt').write_text('\n'.join(rows) + '\n')
    print(*rows, sep='\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=LOCAL / 'lkd', help='pinned voile-lkd checkout, read only')
    parser.add_argument('--pairs', type=int, default=0, help='alternating A/B pairs (default: correctness only)')
    parser.add_argument('--controls', action='store_true', help='time only the two small-tree controls, with 10x iterations')
    parser.add_argument('--with-rss', action='store_true', help='also run test_mm_misc (includes a process-wide RSS delta sensitive to host memory pressure)')
    args = parser.parse_args()
    if platform.system() != 'Darwin' or platform.machine() != 'arm64' or args.pairs < 0:
        parser.error('native arm64 macOS and a non-negative pair count required')
    parent = LOCAL / 'polish'
    parent.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=parent, prefix='mm-watch-'))
    print(work, flush=True)
    for d in ('home', 'tmp', 'shm'):
        (work / d).mkdir()
    path = os.environ['PATH']
    os.environ.clear()
    os.environ.update(PATH=path, HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'), LC_ALL='C',
                      CLANG_MODULE_CACHE_PATH=str(work / 'tmp/clang-cache'), LKD_HOST_TMP=str(work / 'tmp'),
                      LKD_HOST_SHM=str(work / 'shm'), GIT_ALLOW_PROTOCOL='', GIT_NO_LAZY_FETCH='1',
                      GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_OPTIONAL_LOCKS='0',
                      GIT_NO_REPLACE_OBJECTS='1')
    archive = work / 'source.tar'
    run(work, '/usr/bin/git', '-C', args.source.resolve(), 'archive', '--format=tar', f'--output={archive}', PIN, 'lkd')
    provenance = f'{PIN} voile-lkd\n' + ''.join(
        f'{hashlib.sha256(patch.read_bytes()).hexdigest()} {patch.name}\n' for patch in PATCHES)
    (work / 'inputs.txt').write_text(provenance)
    cases = CASES + ('misc',) if args.with_rss else CASES
    build(work / 'A', archive, False, cases)
    build(work / 'B', archive, True, cases)
    if args.pairs:
        measure(work, args.pairs, args.controls)


if __name__ == '__main__':
    main()
