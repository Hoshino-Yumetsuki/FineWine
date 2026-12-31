#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run the original no-argument Wine probes on a packaged Darwin FEX runner.

python3 -IB tests/runtime/fex-x64-shared.py ROOT --work NEW_DIR
Keep the build logs, runner output and protocol results, not the private HOME,
executables or Wine state. The real runner may open native windows.
"""

import argparse
from contextlib import suppress
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
BUILD_TIMEOUT = 60

# Link flags and the final stdout line after "<name>: ". None means that the
# original probe reports errors by exit code and has no success message.
PROBES = {
    'decommit': ((), rb'ok'),
    'heap-lfh': ((), None),
    'richedit-utf8': (('-luser32',), rb'ok'),
    'dualstack-sockopt': (('-lws2_32',), rb'ok'),
    'flush-buffers': ((), rb'ok \(concurrent flushes, OVERLAPPED across 16 bytes, far timers\)'),
    'msync': ((), rb'ok'),
    'threadpool-timers': ((), rb'ok \(relative rearm, absolute transitions, periodic expiry, cancellation, windows\)'),
    'job-terminate': (('-municode',), rb'ok'),
    'interface-nodes': (('-lcfgmgr32', '-lsetupapi', '-luuid'), None),
    'cred-enumerate': (('-ladvapi32',), rb'ok \(filter: 1 found, exact name: 1 found, no filter: found among [1-9]\d*\)'),
    'audio-endpoints': (('-lole32', '-luuid', '-lsetupapi'),
                        rb'ok [1-9]\d* endpoints, \d+ with a driver container, xaudio2 device choice '
                        rb'(?:checked|one endpoint|weak \(same channel counts\))'),
    'suspend-spin': ((), rb'ok 50'),
    'code-rewrite': ((), rb'ok 72000'),  # 5 runs x 8 threads x 3 rounds x 150 pages x 4 functions
}


# Render actual glyphs, not only the requested face or the primary font's cmap.
TEXT = {
    'richedit-utf8': PROBES['richedit-utf8'],
    'fex-x64-richtext': (('-lgdi32', '-luser32'), rb'failures=0'),
    'fex-x64-font-fallback': (('-lgdi32', '-ldwrite', '-luuid'), rb'ok \(suspect rows=0\)'),
    'fex-x64-gdiplus': (('-lgdiplus',), rb'tested=[1-9]\d* unavailable=\d+ default-suspect=0 errors=0 exit=0'),
}


# Extra native bridge checks are explicit, since RGB32 requires the shared
# DXMT build and WASAPI needs an available default render endpoint.
BRIDGES = {
    'fex-x64-adapters': (('-liphlpapi',), None),
    'fex-x64-audio': (('-lole32',), rb'ok wineobeliskaudio\.drv cycles=2 frames=[1-9]\d* events=[1-9]\d*,[1-9]\d* silent'),
    'fex-x64-rgb32': (('-ld3d11', '-ld3dcompiler_47'), rb'PASS'),
    'd3d11-input-layout': (('-ld3d11', '-ld3dcompiler_47'), rb'ok'),
    'd3d11-fence': (('-ld3d11', '-ldxguid'), rb'ok'),
}


# D3D12 presentation is checked separately by Smoke against native wsd
# events. These existing programs exercise GPU work, not just DLL loading.
D3D12 = {name: (('-ld3d12', '-ldxgi', '-ldxguid', '-luuid', '-ld3dcompiler_47'), rb'ok')
         for name in ('d3d12-caps', 'fex-x64-d3d12-levels', 'd3d12-dxil-draw', 'd3d12-execute-indirect',
                      'd3d12-timestamps')}
D3D12['d3d12-guards'] = (('-ld3d12', '-ldxgi', '-ldxguid', '-luuid'),
                        rb'ok \([1-9]\d* monitor\(s\); node 1 refused with 0x[0-9a-f]+; '
                        rb'1_0_CORE device; destruction callback ran once\)')


def build(smoke, home, probes):
    # Keep at most two GCC drivers alive. Each owns a group so a timeout or
    # interrupt can also stop its assembler/linker before HOME is removed.
    pending = list(probes)
    active = {}
    try:
        while pending or active:
            while pending and len(active) < 2:
                name = pending.pop(0)
                flags, _ = probes[name]
                argv = ['x86_64-w64-mingw32-gcc', '-O1', '-s', HERE / f'{name}.c', '-o', home / f'{name}.exe', *flags]
                with smoke.log(name, 'build.log').open('xb') as log:
                    child = subprocess.Popen(argv, cwd=home, env=smoke.env, stdin=subprocess.DEVNULL,
                                             stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
                    active[name] = child, time.monotonic() + BUILD_TIMEOUT
            for name, (child, deadline) in list(active.items()):
                status = child.poll()
                if status is None and time.monotonic() < deadline:
                    continue
                if status != 0:
                    reason = 'timed out' if status is None else f'exited {status}'
                    raise RuntimeError(f'{name}: compiler {reason}; see {name}.build.log')
                del active[name]
            if active:
                time.sleep(0.05)
    finally:
        for child, _ in active.values():
            if child.poll() is None:
                with suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)
        for child, _ in active.values():
            child.wait(timeout=5)


def exercise(smoke, home, probes):
    hello = smoke.query('hello')
    smoke.require('hello', hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME'], repr(hello))
    check = smoke.query('check', 'A')
    smoke.require('A-check', check.get('ok') is True, repr(check))
    build(smoke, home, probes)
    skipped = 0
    for name, (_, marker) in probes.items():
        # finish waits for the tree and checks both the CLI status and the
        # complete DWORD result. Only then may the next file use this prefix.
        args = ('--many',) if name == 'd3d12-timestamps' else ()
        smoke.start(name, 'run-file', 'A', '--file', home / f'{name}.exe', args=args)
        output = smoke.finish(name, 0)
        lines = output.rstrip(b'\r\n').splitlines()
        last = lines[-1] if lines else b''
        if name == 'audio-endpoints' and last == b'audio-endpoints: no output device':
            print(f'[{name}] SKIP: no output device', flush=True)
            skipped += 1
            continue
        # In particular, job-terminate and suspend-spin can print FAILED and
        # still return zero, so a successful process exit alone isn't enough.
        if marker is not None:
            smoke.require(name, re.fullmatch(re.escape(name.encode()) + rb': ' + marker, last),
                          f'missing success marker in stdout: {output[-512:]!r}')
        if name == 'd3d12-dxil-draw':
            for point in (b'draw, texture', b'draw, null', b'draw, constant', b'compute, int64'):
                smoke.require(name, any(line.startswith(point + b' (') and line.endswith(b': ok') for line in lines),
                              f'no successful SM6.0 result for {point!r}')
        if name == 'd3d12-timestamps':
            samples = [int(m[1]) for line in lines if (m := re.fullmatch(rb'entry [0-9]+: (\d+)', line))]
            smoke.require(name, b'created 40 of 40 timestamp heaps of 8192' in lines and
                          b'timestamp frequency: 1000000000' in lines and len(samples) == 3 and
                          0 < samples[0] < samples[1] < samples[2], 'missing or invalid native Metal GPU timestamps')
        print(f'[{name}] PASS', flush=True)
    return skipped


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('root', type=Path, help='packaged runtime containing runner.py')
    parser.add_argument('--work', type=Path, required=True, help='new directory outside the runtime for logs')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--bridges', action='store_true', help='also exercise network, WASAPI, DXMT RGB32, D3D11 layouts and fences')
    group.add_argument('--only-d3d12', action='store_true',
                       help='only D3D12 levels, SM6.0 draw/compute, indirect commands, timestamps and guards')
    group.add_argument('--only-text', action='store_true', help='check GDI, GDI+, DirectWrite and RichEdit fallback')
    group.add_argument('--only-bridges', action='store_true', help='exercise only the platform probes')
    args = parser.parse_args()
    probes = BRIDGES if args.only_bridges else ({**PROBES, **BRIDGES} if args.bridges else PROBES)
    if args.only_d3d12:
        probes = D3D12
    if args.only_text:
        probes = TEXT
    root = args.root.resolve(strict=True)
    if not (root / 'runner.py').is_file():
        parser.error('missing runner.py')
    if args.work.resolve().is_relative_to(root):
        parser.error('--work must be outside the runtime')
    args.work.mkdir(mode=0o700, exist_ok=False)
    work = args.work.resolve(strict=True)
    print(f'Logs: {work}', flush=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='home-') as directory:
        home = Path(directory)
        smoke = SMOKE['Smoke'](root, work, home)
        # Smoke also provisions B for its isolation test. Never launch or stop B here.
        del smoke.prefixes['B']
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            skipped = exercise(smoke, home, probes)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print(f'fex-x64-shared: PASS ({len(probes) - skipped} passed, {skipped} skipped)')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-shared: FAIL: {error}')
