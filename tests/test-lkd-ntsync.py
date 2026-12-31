#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline native LKD tests. Pass --runs 12 for alternating baseline/patched measurements.

FEX_DARWIN_SOURCE selects an existing pinned voile-lkd repository. Only its
archive is built. No FEX, Wine, prefix or GUI is needed.
"""

import argparse
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path(os.environ.get('FEX_DARWIN_SOURCE', ROOT / 'build/fex-darwin/lkd')).resolve()
PIN = '44a589cadcc783cbbeb66e929f9bbbad3ad3adf0'
PATCH = ROOT / 'patches/fex-darwin/kernel/0001-ntsync-poll-deadline.patch'
TEST = 'test_finewine_ntsync'


def build(work, variant, snapshot):
    tree = work / variant
    tree.mkdir()
    subprocess.run(['/usr/bin/tar', '-xf', '-'], input=snapshot, cwd=tree, check=True, timeout=30)
    if variant == 'patched':
        # No surrounding repository prefix: apply to the private export, not the worktree.
        subprocess.run(['/usr/bin/git', 'apply', '--whitespace=error', '-p1', PATCH], cwd=tree,
                       env={'PATH': '/usr/bin:/bin', 'GIT_CEILING_DIRECTORIES': str(work),
                            'GIT_CONFIG_GLOBAL': os.devnull}, check=True, timeout=10)
    shutil.copyfile(ROOT / 'tests/runtime/lkd-ntsync.c', tree / f'lkd/tests/{TEST}.c')
    configure = ['cmake', '-S', 'lkd', '-B', 'build', '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
                 '-DCMAKE_C_COMPILER=/usr/bin/clang', '-DCMAKE_OSX_ARCHITECTURES=arm64',
                 '-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0']
    compile_tests = ['cmake', '--build', 'build', '--parallel', '2', '--target', TEST, 'test_sig_ntsync']
    env = dict(PATH=os.environ['PATH'], TMPDIR=str(work), HOME=str(work), LC_ALL='C')
    for cmd in (configure, compile_tests):
        result = subprocess.run(cmd, env=env, cwd=tree, capture_output=True, text=True, timeout=240)
        if result.returncode:
            raise SystemExit(result.stdout + result.stderr)
    return tree / 'build/tests'


def run(binary, *args):
    work = binary.parents[3]
    with tempfile.TemporaryDirectory(prefix='f-', dir=work) as family:
        # LKD sockets must fit Darwin's sun_path; never use a real session or
        # let the family service sweep other instances' temporary directories.
        if len(os.fsencode(family)) + 14 > 104:
            raise SystemExit('LKD test path is too long for a Darwin socket')
        env = dict(PATH='/usr/bin:/bin', HOME=str(work), TMPDIR=str(work), LKD_FAMSVC_DIR=family)
        result = subprocess.run([binary, *args], cwd=work, env=env, text=True, capture_output=True, timeout=40)
        if result.returncode or 'SKIP' in result.stdout:
            raise SystemExit(f'{binary.name} failed: {result.stdout}{result.stderr}')
        return result.stdout


def compare(binaries, runs):
    samples = {v: {} for v in binaries}
    for i in range(runs):
        for variant in (list(binaries) if i % 2 == 0 else reversed(binaries)):
            output = run(binaries[variant] / TEST, '--bench')
            print(i + 1, variant, ', '.join(output.splitlines()), flush=True)
            for line in output.splitlines():
                name, value = line.split()
                samples[variant].setdefault(name, []).append(float(value))
    print('Median ns/ioctl (50,000 warm-up + 500,000 measured per case, no clock instrumentation)')
    for name in samples['base']:
        before, after = (statistics.median(samples[v][name]) for v in ('base', 'patched'))
        print(f'{name:20s} {before:7.2f} -> {after:7.2f}  {100 * (after / before - 1):+.1f}%')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runs', type=int, default=0, help='also measure this many A/B pairs')
    args = parser.parse_args()
    if args.runs < 0 or (platform.system(), platform.machine()) != ('Darwin', 'arm64'):
        parser.error('requires native Apple Silicon macOS and a nonnegative run count')
    env = dict(PATH='/usr/bin:/bin', GIT_ALLOW_PROTOCOL='', GIT_NO_LAZY_FETCH='1', GIT_NO_REPLACE_OBJECTS='1',
               GIT_CONFIG_GLOBAL=os.devnull, GIT_OPTIONAL_LOCKS='0')
    snapshot = subprocess.check_output(['/usr/bin/git', '-C', SOURCE, 'archive', '--format=tar', PIN, '--', 'lkd'],
                                       env=env, timeout=30)
    parent = ROOT / 'build/fex-darwin/polish'
    parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=parent, prefix='lkd-') as folder:
        work = Path(folder)
        binaries = {}
        for variant in (('base', 'patched') if args.runs else ('patched',)):
            print(f'Building {PIN[:7]} {variant}', flush=True)
            binaries[variant] = build(work, variant, snapshot)
            for target in ('test_sig_ntsync', TEST):
                print(run(binaries[variant] / target), end='', flush=True)
        if args.runs:
            compare(binaries, args.runs)
        # Only after timing: count actual calls from ntsync.c, not the harness
        # or unrelated clock users. No changes to production builds.
        tree = work / 'patched'
        with (tree / 'lkd/CMakeLists.txt').open('a') as out:
            out.write('\nset_source_files_properties(src/sig/ntsync.c PROPERTIES COMPILE_DEFINITIONS '
                      '"lkd_guest_clock_ns=counted_guest_ns;lkd_host_mono_ns=counted_host_ns")\n'
                      f'target_compile_definitions({TEST} PRIVATE COUNT_CLOCKS)\n')
        subprocess.run(['cmake', '--build', 'build', '--parallel', '2', '--target', TEST], cwd=tree,
                       env=dict(PATH=os.environ['PATH'], HOME=folder, TMPDIR=folder),
                       stdout=subprocess.DEVNULL, check=True, timeout=120)
        print(run(binaries['patched'] / TEST), end='')


if __name__ == '__main__':
    main()
