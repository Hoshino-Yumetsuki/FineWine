#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
r"""Compare the same AMD64 Windows EXEs on ARM Wine and Darwin FEX.

  python3 -IB tests/runtime/fex-x64-bench.py --arm Runtime --fex BASE --candidate NEW \
      --tasks cost d3d11 d3d12 frames --frames 240 --hitch --overlay off --work NEW_DIR

Each round runs one task, one process tree at a time, forward then backward
(ABBA or ABCCBA). Each runtime reuses its own disposable HOME and prefix.
Times are inside the probe, not launch time. Graphics include GPU readback,
not Present, display pacing or game FPS. No system caches are cleared. Keep
the ARM app's live shader switch off: older winemac checks it even on CLI.
"""

import argparse
from contextlib import ExitStack
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import runpy
import shutil
import signal
from statistics import fmean, median
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
IMAGES = runpy.run_path(str(HERE.parents[1] / 'scripts/fex-x64/verify-images.py'))
TASKS = ('cost', 'd3d11', 'd3d12', 'frames')
CPU = ('integer (sieve)', 'integer (hash loop)', 'floating point (matrix multiply)', 'indirect calls')
API = ('QPC (1M)', 'event poll (50k)', 'event pair (50k)', 'mutex pair (50k)', 'semaphore pair (50k)',
       'SwitchToThread (50k)', 'VirtualAlloc 64k (4096)', 'Create/close (10k)')
SETTINGS = dict(debugChannels='-all', retinaMode=True, fullScreenMode='exclusive', metalHUD=False)


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def checked_draw_source(task):
    # The fixed-constants pass repeats only the first triangle, so the original
    # centre sample is clear. Use bench-frames.c's first-triangle pixel there.
    # Keep the original readback cadence: D3D11 maps every frame;
    # D3D12 fences every frame and maps the last copy of each pass. No edits on disk.
    # The optional descriptor microbenchmark has its own success return.
    # Instrument only the draw entry point, leaving every helper untouched.
    original = (HERE / f'bench-{task}.c').read_text()
    marker = '\nint main('
    require(original.count(marker) == 1, f'{task}: expected one benchmark entry point')
    helpers, _, source = original.partition(marker)
    for old, new in (
        ('SIZE / 2, SIZE / 2, 0, SIZE / 2 + 1, SIZE / 2 + 1, 1',
         'mode ? 5 : SIZE / 2, mode ? SIZE - 2 : SIZE / 2, 0, mode ? 6 : SIZE / 2 + 1, mode ? SIZE - 1 : SIZE / 2 + 1, 1'),
        ('if (mode == 0 && !', '++reads[mode]; if (!'),
        ('if (f >= 5) {', 'if (f >= 5) { ++measured[mode];'),
        ('    return 0;\n}', '    printf("frames %u %u readbacks %u %u\\n", measured[0], measured[1], reads[0], reads[1]);\n'
                           '    return 0;\n}'),
    ):
        require(source.count(old) == 1, f'{task}: review changed benchmark source at {old!r}')
        source = source.replace(old, new)
    return ('static unsigned reads[2], measured[2];\n' + helpers + marker + source).encode()


def build(tasks, tmp, logs):
    cc = shutil.which('x86_64-w64-mingw32-gcc')
    require(cc, 'install MinGW-w64 (x86_64-w64-mingw32-gcc)')
    if sys.platform == 'darwin':
        IMAGES['macho'](Path(cc).read_bytes())
    env = dict(HOME=str(tmp), TMPDIR=str(tmp), PATH=f'{Path(cc).parent}:/usr/bin:/bin', LC_ALL='C')
    hashes = {}
    for task in tasks:
        exe = tmp / f'{task}.exe'
        command = [cc, '-O2', '-s', '-Wl,--no-insert-timestamp', '-o', exe]
        source = None
        if task.startswith('d3d'):
            source = checked_draw_source(task)
            command += ['-x', 'c', '-']
        else:
            command += [HERE / ('bench-frames.c' if task == 'frames' else 'fex-x64-cost.c')]
        if task != 'cost':
            command += ['-ld3d12' if task == 'd3d12' else '-ld3d11', '-ld3dcompiler_47', '-ldxguid', '-luuid']
        result = subprocess.run(command, cwd=tmp, env=env, input=source, capture_output=True, timeout=90)
        (logs / f'{task}.build.log').write_bytes(result.stdout + result.stderr)
        require(result.returncode == 0, f'{task}: {result.stderr.decode(errors="replace")[-2000:]}')
        image = exe.read_bytes()
        IMAGES['pe'](image)
        hashes[task] = hashlib.sha256(image).hexdigest()
        print(f'{task}.exe AMD64 sha256 {hashes[task]}', flush=True)
    return hashes


def ms(value):
    t = float(value)
    require(math.isfinite(t) and t > 0, f'invalid time {value!r}')
    return t


def parse(task, output, frames=240, hitch=False):
    lines = output.decode('ascii').splitlines()
    values = {}
    if task == 'cost':
        expected = CPU + API * 3
        require(len(lines) == len(expected), 'missing or extra cost rows')
        for name, row in zip(expected, lines):
            label, value, unit = row.rsplit(None, 2)
            require(label == name and unit == 'ms', f'expected {name}, got {row!r}')
            values.setdefault(name, []).append(ms(value))
        return {name: median(samples) for name, samples in values.items()}
    if task.startswith('d3d'):
        reads = '35 35' if task == 'd3d11' else '1 1'
        require(len(lines) == 3 and lines[2] == f'frames 30 30 readbacks {reads}', 'bad draw count or readback')
        record = r'; ([\d.]+) recording' if task == 'd3d12' else ''
        for label, row in zip(('new constants', 'nothing changes'), lines):
            match = re.fullmatch(task.upper() + ' 10k draws, ' + label + r' +([\d.]+) ms per frame '
                                 r'\(worst ([\d.]+)' + record + r'\), [1-9]\d* draws per ms', row)
            require(match, f'invalid draw result: {row!r}')
            avg, worst, *recorded = map(ms, match.groups())
            require(worst >= avg and (not recorded or recorded[0] <= avg), 'inconsistent draw times')
            values[label], values[label + ' worst'] = avg, worst
            if recorded:
                values[label + ' recording'] = recorded[0]
        return values

    # dxmt is GetModuleHandle("winemetal.dll") in the guest. Neptune's 0
    # does not identify the native renderer. Each frame_ms follows a good pixel.
    require(len(lines) == frames + 6 and lines[0] in ('dxmt 0', 'dxmt 1') and lines[1] == 'mode offscreen',
            f'expected {frames} offscreen frames with complete headers and trailer')
    for key, row in zip(('compile_ms', 'create_ms', 'first_use_ms'), lines[2:5]):
        name, value, *count = row.split()
        require(name == key and count == (['32'] if key == 'compile_ms' else []), f'invalid {key}')
        values[key] = ms(value)
    samples = []
    for row in lines[5:-1]:
        key, value = row.split()
        require(key == 'frame_ms', f'invalid frame: {row!r}')
        samples.append(ms(value))
    key, value = lines[-1].split()
    require(key == 'hitch_max_ms' and float(value) == (max(samples[20:171:10]) if hitch else 0),
            'missing or inconsistent hitch result')
    if hitch:
        values[key] = float(value)
    ordered = sorted(samples[5:])  # same five warmup frames and p99 as bench-frames.sh
    values.update(mean=fmean(ordered), p50=median(ordered), p99=ordered[int(.99 * (len(ordered) - 1))], max=ordered[-1])
    return values


def environment(home, overlay):
    # Deliberately no inherited FINEWINE_SHADER_NOTIFY, Wine settings or DYLD paths.
    return dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home / 'tmp') + '/',
                PATH='/usr/bin:/bin:/usr/sbin:/sbin', LANG='en_US.UTF-8',
                FINEWINE_SHADER_OVERLAY=overlay, FINEWINE_METAL_HUD='0', MTL_HUD_ENABLED='0')


def arm_runner(root, home, logs, env):
    wine, server = root / 'bin/wine', root / 'bin/wineserver'
    for tool in (wine, server):
        IMAGES['macho'](tool.read_bytes())
    require((root / 'lib/wine/aarch64-windows/xtajit64.dll').is_file(), f'{root}: no ARM Wine x64 translator')
    (home / 'tmp').mkdir()
    (home / 'cache').mkdir()
    env = dict(env, WINEPREFIX=str(home / 'prefix'), WINEDEBUG='-all', WINEMSYNC='1',
               WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d',
               WINEDLLPATH=str(root / 'lib/dxmt'), DXMT_SHADER_CACHE_PATH=str(home / 'cache'))

    def run(tag, exe, args):
        print(f'[{tag}] ARM Wine', flush=True)
        out = logs / f'{tag}.stdout'
        with out.open('xb') as stdout, (logs / f'{tag}.stderr').open('xb') as stderr:
            opts = dict(env=env, cwd=home, stdin=subprocess.DEVNULL, stderr=stderr)
            try:
                subprocess.run([wine, exe, *args], stdout=stdout, timeout=SMOKE['RUN_TIMEOUT'], check=True, **opts)
                subprocess.run([server, '-w'], stdout=stderr, timeout=60, check=True, **opts)
            except BaseException:
                if (home / 'prefix').is_dir():
                    subprocess.run([server, '-k'], stdout=stderr, timeout=15, **opts)
                    subprocess.run([server, '-w'], stdout=stderr, timeout=30, **opts)
                raise
        return out.read_bytes()

    return run


def fex_runner(root, home, logs, env, stack, tasks):
    # Smoke owns the private UUID, --wait tree, full DWORD result and stop protocol.
    for tool in ('fexdarwin-run', 'wsd', 'FineWineRunnerPlan'):
        IMAGES['macho']((root / 'bin' / tool).read_bytes())
    smoke = SMOKE['Smoke'](root, logs, home)
    smoke.env = env
    smoke.prefixes.pop('B')
    path = smoke.prefixes['A'] / 'finewine.json'
    path.write_text(json.dumps(dict(json.loads(path.read_bytes()), programs=[], settings=SETTINGS)))

    def cleanup():
        require(smoke.cleanup(), f'cleanup failed for {root}')

    stack.callback(cleanup)
    hello = smoke.query('hello')
    needed = {'fex.darwin.v1', 'fex.display.v1'}
    if 'd3d12' in tasks:
        needed.add('fex.d3d12.v1')
    require(hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME'] and
            needed.issubset(hello.get('features', [])), f'{root}: missing runner capabilities: {hello}')

    def run(tag, exe, args):
        smoke.start(tag, 'run-file', 'A', '--file', exe, args=args)
        return smoke.finish(tag)

    return run


def schedule(names, tasks, rounds):
    order = list(names)
    for task in tasks:
        for i in range(rounds):
            for j, name in enumerate(order + order[::-1]):
                yield task, name, f'{task}-{i+1:02d}-{j+1}-{name}'


def compare(args, roots, tmp, logs, hashes):
    results = []
    frame_args = [str(args.frames)] + (['--hitch'] if args.hitch else [])
    print(f'Overlay: {args.overlay}; guest dxmt flag is not renderer identification', flush=True)
    with ExitStack() as stack:
        runners = {}
        for name, root in roots.items():
            home, folder = tmp / name, logs / name
            home.mkdir()
            folder.mkdir()
            env = environment(home, args.overlay)
            runners[name] = (arm_runner(root, home, folder, env) if name == 'arm' else
                             fex_runner(root, home, folder, env, stack, args.tasks))
        if 'arm' in runners:
            runners['arm']('init', 'wineboot', ['--init'])
        for task, name, tag in schedule(roots, args.tasks, args.rounds):
            exe = tmp / f'{task}.exe'
            require(hashlib.sha256(exe.read_bytes()).hexdigest() == hashes[task], f'{tag}: EXE changed')
            output = runners[name](tag, exe, frame_args if task == 'frames' else [])
            try:
                times = parse(task, output, args.frames, args.hitch)
            except ValueError as e:
                raise ValueError(f'{tag}: {e}; stdout tail: {output[-300:]!r}') from e
            results.append(dict(task=task, lane=name, tag=tag, ms=times))

    print('\nMedian ms per probe (lower is better); offscreen readback, NOT game FPS')
    baseline, last = list(roots)[-2:]
    medians = {}
    print(f'{"workload":43}' + ''.join(f'{name:>12}' for name in roots) + f'  {last} vs {baseline}')
    for task in args.tasks:
        rows = [r for r in results if r['task'] == task]
        for key in rows[0]['ms']:
            cols = [median(r['ms'][key] for r in rows if r['lane'] == name) for name in roots]
            label = f'{task}: {key}'
            medians[label] = dict(zip(roots, cols))
            print(f'{label:43}' + ''.join(f'{v:12.3f}' for v in cols) + f'  {cols[-1]/cols[-2]-1:+.1%}')
    summary = dict(roots={k: str(v) for k, v in roots.items()}, sha256=hashes, overlay=args.overlay, settings=SETTINGS,
                   frames=args.frames, hitch=args.hitch, rounds=args.rounds, offscreen=True, medians_ms=medians, runs=results)
    (logs / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')


def offline():
    def order(names):
        return ''.join(name for _, name, _ in schedule(names, ['cost'], 1))

    require(order('AB') == 'ABBA' and order('ABC') == 'ABCCBA', 'bad launch order')
    cost = ''.join(f'{s}  1.0 ms\r\n' for s in CPU + API * 3).encode()
    require(len(parse('cost', cost)) == 12, 'bad cost groups')
    frames = (b'dxmt 0\r\nmode offscreen\r\ncompile_ms 56 32\ncreate_ms 0.2\nfirst_use_ms 200\n'
              + b'frame_ms 2.0\n' * 100 + b'hitch_max_ms 2.0\n')
    require(parse('frames', frames, 100, True)['p99'] == 2, 'bad offscreen frames')
    bad = [('cost', cost[:-16]), ('frames', frames.replace(b'offscreen', b'present')),
           ('frames', frames.replace(b'frame_ms 2.0\n', b'', 1)), ('frames', frames.replace(b'2.0', b'nan', 1))]
    for task, recording, reads in [('d3d11', '', 35), ('d3d12', '; 1.2 recording', 1)]:
        generated = checked_draw_source(task)
        require(generated.count(b'printf("frames %u %u readbacks') == 1 and
                generated.index(b'int main(') < generated.index(b'printf("frames %u %u readbacks'),
                f'{task}: missing or misplaced draw counters')
        rows = ''.join(f'{task.upper()} 10k draws, {m}   5.00 ms per frame (worst 8.00{recording}), 2000 draws per ms\n'
                       for m in ('new constants', 'nothing changes'))
        data = (rows + f'frames 30 30 readbacks {reads} {reads}\n').encode()
        require(parse(task, data)['new constants'] == 5, 'bad draw report')
        bad.extend([(task, data.replace(b'30 30', b'29 30')), (task, data.replace(b'readbacks ', b'readbacks 0 '))])
    for task, data in bad:
        try:
            parse(task, data, 100, True)
        except ValueError:
            continue
        raise AssertionError(f'{task}: accepted invalid result')
    print('fex-x64-bench: offline checks passed')


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--arm', type=Path, help='ARM Wine runtime root (bin/wine)')
    p.add_argument('--fex', type=Path, help='baseline Darwin FEX runner root (runner.py)')
    p.add_argument('--candidate', type=Path, help='optional second Darwin FEX runner root')
    p.add_argument('--tasks', nargs='+', choices=TASKS, default=TASKS, help='default: all four, in order')
    p.add_argument('--rounds', type=int, default=1, help='mirrored blocks per task, two samples per runtime per block')
    p.add_argument('--frames', type=int, default=240, help='offscreen bench-frames count, minimum 100')
    p.add_argument('--hitch', action='store_true', help='defer 16 shader variants in bench-frames')
    p.add_argument('--overlay', choices=['off'], default='off', help='FINEWINE_SHADER_OVERLAY=off; no FEX live channel')
    p.add_argument('--work', type=Path, help='new directory to keep logs and JSON only')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--offline', action='store_true', help='test schedule and parsers only')
    mode.add_argument('--compile-only', action='store_true', help='compile and validate AMD64 PE images only')
    args = p.parse_args()
    if args.offline:
        return offline()
    require(args.rounds > 0 and 100 <= args.frames <= 2**31 - 1, 'expected positive rounds and at least 100 frames')
    require(len(args.tasks) == len(set(args.tasks)), 'duplicate task; use --rounds')
    roots = {name: path.resolve(strict=True) for name in ('arm', 'fex', 'candidate') if (path := getattr(args, name))}
    if not args.compile_only:
        require(sys.platform == 'darwin' and platform.machine() == 'arm64', 'native arm64 macOS required (no Rosetta)')
        require(args.fex and (args.arm or args.candidate), 'use --fex with --arm and/or --candidate')
        require(len(set(roots.values())) == len(roots), 'use distinct runtime roots')
    os.umask(0o077)
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, signal.default_int_handler)
    with tempfile.TemporaryDirectory(prefix='fw-bench-', dir='/private/tmp' if sys.platform == 'darwin' else None) as scratch:
        tmp = Path(scratch).resolve()
        logs = args.work.parent.resolve(strict=True) / args.work.name if args.work else tmp / 'logs'
        require(not any(logs.is_relative_to(root) or tmp.is_relative_to(root) for root in roots.values()),
                'work must be outside all runtimes')
        if args.work:
            require(not any((parent / marker).exists() for parent in logs.parents
                            for marker in ('finewine.json', 'system.reg', 'runtime.json')),
                    '--work must not be inside a prefix or packaged runtime')
        logs.mkdir(mode=0o700, exist_ok=False)
        if args.work:
            print(f'Logs: {logs}', flush=True)
        hashes = build(args.tasks, tmp, logs)
        if not args.compile_only:
            compare(args, roots, tmp, logs, hashes)


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-bench: FAIL: {error}')
