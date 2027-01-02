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
    'fex-x64-invalid-instruction': ((), rb'PASS \(ud2\+reserved\+callback\)'),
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
    'fex-x64-richchild': (('-lgdi32', '-luser32'), rb'ok phases=16 failures=0 calibrated-screen-samples=\d+'),
    'fex-x64-font-fallback': (('-lgdi32', '-ldwrite', '-luuid'), rb'ok \(suspect rows=0\)'),
    'fex-x64-gdiplus': (('-lgdiplus',), rb'tested=[1-9]\d* unavailable=\d+ default-suspect=0 errors=0 exit=0'),
}


# Layered and owned report on stderr; the other two probes report on stdout.
WINDOWS = {
    'fex-x64-layered': (('-lgdi32', '-luser32'), b'complete=1 API errors=0; displayed pixels NOT verified'),
    'fex-x64-owned': (('-lgdi32', '-luser32'), b'complete=1 errors=0; host presentation not verified'),
    'fex-x64-owner-process': (('-luser32',), b'ok child-exit=0'),
    'fex-x64-window-edges': (('-lgdi32', '-luser32'), b'PASS'),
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
         for name in ('d3d12-caps', 'fex-x64-d3d12-levels', 'd3d12-dxil-draw', 'd3d12-execute-indirect', 'd3d12-minmax',
                      'd3d12-timestamps')}
D3D12['d3d12-guards'] = (('-ld3d12', '-ldxgi', '-ldxguid', '-luuid'),
                        rb'ok \([1-9]\d* monitor\(s\); node 1 refused with 0x[0-9a-f]+; '
                        rb'1_0_CORE device; destruction callback ran once\)')
D3D12['fex-x64-d3d12-resize'] = (('-ld3d12', '-ldxgi', '-ldxguid', '-luuid', '-luser32'),
                                 rb'PASS chains=6 resizes=6 frames=42 samples=84 drains=48')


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


def check_owned(smoke, name, log):
    # IDs are client-local. Only this probe creates main, peer, independent
    # pin, mask and panel (in that order) on one connection.
    windows = {}
    for client, slot in re.findall(rb'wsd: client ([1-9]\d*): window (\d+) \d+x\d+ px style ', log):
        windows.setdefault(client, []).append(int(slot))
    clients = [client for client, slots in windows.items() if slots == [1, 2, 3, 4, 5]]
    smoke.require(name, len(clients) == 1, 'expected one WSD client with windows 1 through 5')
    client = clients[0]
    event = re.compile(rb'wsd: client ' + client + rb': popup (\d+) '
                       rb'(?:owner (\d+) client (\d+)|native parent (\d+))\b')

    # Each observation pumps messages before the next stage. Check settled
    # states, not event counts or the order of owner vs. native parent logs.
    stages = re.split(rb'fex-x64-owned [\d:.]+ \+\d+ms: (\d+) ', log)
    numbers = list(map(int, stages[1::2]))
    smoke.require(name, numbers == list(range(1, 17)), f'incomplete owned probe stages: {numbers}')
    owners = {4: 0, 5: 0}
    parents = owners.copy()
    expected = owners.copy()
    changes = {2: {4: 1}, 3: {5: 1}, 7: {5: 2}, 10: {5: 0}, 12: {5: 1}, 13: {5: 4}}
    for stage, block in zip(numbers, stages[2::2]):
        expected.update(changes.get(stage, {}))
        for m in event.finditer(block):
            popup = int(m[1])
            target = int(m[2] or m[4])
            if m[2] is not None:
                smoke.require(name, m[3] == (client if target else b'0'),
                              f'stage {stage}: popup {popup} owner on wrong client')
            # Reject even a temporary attachment of the ownerless pin (3).
            smoke.require(name, not target or target == expected.get(popup),
                          f'stage {stage}: unexpected WSD popup {popup} -> {target}')
            if popup in owners:
                relation = owners if m[2] is not None else parents
                relation[popup] = target
        # The peer is destroyed at 11 and the pin during cleanup. The nested
        # group must survive SC_MINIMIZE/SC_RESTORE and be destroyed at 16.
        destroyed = {int(slot) for slot in re.findall(rb'wsd: window ([145]) \[destroy\]:', block)}
        smoke.require(name, destroyed == ({1, 4, 5} if stage == 16 else set()),
                      f'stage {stage}: unexpected WSD group destruction: {sorted(destroyed)}')
        if stage == 16:  # destruction need not emit another owner event
            continue
        # Minimize detaches even indirect descendants, without changing GW_OWNER.
        hidden = {5: (4, 5), 8: (5,), 14: (4, 5)}.get(stage, ())
        native = {slot: 0 if slot in hidden else owner for slot, owner in expected.items()}
        smoke.require(name, owners == expected, f'stage {stage}: WSD owners {owners}, expected {expected}')
        smoke.require(name, parents == native, f'stage {stage}: WSD native parents {parents}, expected {native}')


def check_owner_process(smoke, name, lines):
    ids = re.fullmatch(rb'parent=([1-9]\d*) child=([1-9]\d*) slots=1/1', lines[0])
    smoke.require(name, ids and ids[1] != ids[2] and lines[1:-1] == [
        b'initial iconic=0 visible=1 hidden=0',
        b'minimized iconic=1 visible=0 hidden=0',
        b'restored iconic=0 visible=1 hidden=0',
    ], f'wrong cross-process popup states: {lines!r}')

    # WSD client IDs are not Win32 PIDs. Resolve both endpoints from the owner
    # records before interpreting slot 1, which exists on both connections.
    log = smoke.log(name, 'stderr').read_bytes()
    links = re.findall(rb'wsd: client (\d+): popup (\d+) owner (\d+) client (\d+)\b', log)
    smoke.require(name, len(links) == 2, f'expected two WSD popup owners: {links!r}')
    child, _, _, owner = links[0]
    smoke.require(name, child != owner and links == [(child, slot, b'1', owner) for slot in (b'1', b'2')],
                  f'wrong WSD owner connection: {links!r}')
    windows = [(client, slot) for client, slot in re.findall(
        rb'wsd: client ([1-9]\d*): window (\d+) \d+x\d+ px style ', log) if client in (owner, child)]
    smoke.require(name, windows == [(owner, b'1'), (child, b'1'), (child, b'2')],
                  f'missing same-slot WSD windows: {windows!r}')
    parents = {1: [], 2: []}
    for popup, target in re.findall(rb'wsd: client ' + child + rb': popup ([12]) native parent (\d+)\b', log):
        trace = parents[int(popup)]
        if not trace or trace[-1] != int(target):
            trace.append(int(target))
    smoke.require(name, parents == {1: [1, 0, 1], 2: [1, 0]}, f'wrong native popup restore: {parents}')


def check_window_edges(smoke, name, lines):
    base, shade, panel = b'Edge reference', b'Black shade', b'Keyed reference'
    expected = [(b'1 base', [base]), (b'2 shade', [base, shade]), (b'3 key', [base, shade, panel]),
                (b'4 key+alpha', [base, shade, panel]), (b'5 restored', [base])]
    stages = []
    for line in lines:
        stage = re.fullmatch(rb'fex-x64-window-edges: \+\d+ms (.+) hold=(\d+)ms', line)
        if stage:
            smoke.require(name, int(stage[2]) >= 500, f'short observation: {line!r}')
            stages.append((stage[1], []))
        elif b'paints=' in line:
            row = re.fullmatch(rb'  (.+) paints=[1-9]\d* solid-errors=0 checker-errors=0 ink=(\d+)/(\d+)', line)
            smoke.require(name, stages and row, f'bad window DC readback: {line!r}')
            ink = tuple(map(int, row.groups()[1:]))
            smoke.require(name, ink == (0, 0) if row[1] == shade else all(ink), f'bad ink counts: {line!r}')
            stages[-1][1].append(row[1])
    smoke.require(name, stages == expected, f'incomplete window DC checks: {stages!r}')


def check_windows(smoke, name, marker, lines):
    if name in ('fex-x64-owner-process', 'fex-x64-window-edges'):
        smoke.require(name, lines and lines[-1] == name.encode() + b': ' + marker,
                      f'missing stdout summary: {lines[-1:]!r}')
        if name == 'fex-x64-owner-process':
            return check_owner_process(smoke, name, lines)
        return check_window_edges(smoke, name, lines)

    log = smoke.log(name, 'stderr').read_bytes()
    prefix = name.encode() + b': '
    summaries = [line for line in log.splitlines() if line.startswith(prefix)]
    smoke.require(name, summaries == [prefix + marker], f'expected one successful stderr summary, got {summaries!r}')

    # WSD can write mid-line during a guest fprintf. Keep each slot's transitions
    # together, but never stitch two windows across destruction and slot reuse.
    active = {}
    traces = []
    for m in re.finditer(rb'wsd: window (\d+) (?:\[destroy\]:|composition: layered=([01]) alpha=(\d+) '
                         rb'source=([01]) key=([01])\b)', log):
        slot = m[1]
        if name == 'fex-x64-owned' and slot != b'4':  # only the mask can satisfy this check
            continue
        if m[2] is None:
            active.pop(slot, None)
            continue
        if slot not in active:
            active[slot] = []
            traces.append(active[slot])
        trace = active[slot]
        state = tuple(map(int, m.groups()[1:]))
        if not trace or state != trace[-1]:
            trace.append(state)

    # (layered, constant alpha, source alpha, color key), not a pixel oracle.
    mask = (1, 128, 0, 0)
    if name == 'fex-x64-owned':
        smoke.require(name, [mask] in traces, f'missing WSD mask composition: {traces!r}')
        check_owned(smoke, name, log)
    else:
        opaque = (0, 255, 0, 0)
        enabled = (1, 255, 0, 0)
        patch = [(1, 255, 1, 0), (1, 96, 0, 0), (1, 192, 0, 0), (1, 160, 1, 0),
                 opaque, enabled, (1, 255, 0, 1), opaque, enabled, mask]
        smoke.require(name, [mask, (1, 64, 0, 0)] in traces, f'wrong WSD dim transitions: {traces!r}')
        smoke.require(name, patch in traces, f'wrong WSD patch transitions: {traces!r}')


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
        if name == 'fex-x64-d3d12-resize':
            args = ('--fl11-1',)  # DXMT's actual maximum; no implied 12_0 support.
        if name == 'fex-x64-invalid-instruction':
            args = ('--all',)
        if name == 'fex-x64-window-edges':
            args = ('--background', '--hold-ms', '500')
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
        if name in WINDOWS:
            check_windows(smoke, name, marker, lines)
        elif marker is not None:
            smoke.require(name, re.fullmatch(re.escape(name.encode()) + rb': ' + marker, last),
                          f'missing success marker in stdout: {output[-512:]!r}')
        if name == 'fex-x64-d3d12-resize':
            # Success and GPU readback alone don't prove the display saw the chain.
            # Look only at Neptune (high buffer IDs), never the GDI base image.
            stderr = smoke.log(name, 'stderr').read_bytes()
            mapped = re.findall(rb'buffer (\d+) (128x96|256x144) stride \d+ fmt 2 mapped ', stderr)
            extents = {size for buffer, size in mapped if int(buffer) & 0x80000000}
            smoke.require(name, extents == {b'128x96', b'256x144'} and b': overlay plane created' in stderr,
                          'missing WSD D3D attachments before or after resize')
            frames = [line for line in lines if line.startswith(name.encode() + b': frame=')]
            smoke.require(name, len(frames) == 42, 'missing GPU samples')
            for i, line in enumerate(frames, 1):
                pixel = bytes((i * 37 % 256, (i * 73 + 17) % 256, (i * 109 + 41) % 256, 255)).hex()
                smoke.require(name, line.endswith(f'rgba={pixel} p0={pixel} p1={pixel}'.encode()), 'wrong frame color')
        if name == 'd3d12-dxil-draw':
            for point in (b'draw, texture', b'draw, null', b'draw, constant', b'compute, int64'):
                smoke.require(name, any(line.startswith(point + b' (') and line.endswith(b': ok') for line in lines),
                              f'no successful SM6.0 result for {point!r}')
        if name == 'd3d12-minmax':
            # Require the whole matrix: the probe can otherwise skip DXIL.
            for path, level in ((b'static, DXIL', b'levels 0-3'), (b'heap, DXBC', b'level 0'),
                                (b'static, DXBC', b'level 0')):
                for mode in (b'linear', b'MINIMUM', b'MAXIMUM'):
                    check = b', '.join((path, mode, level)) + b': ok ('
                    smoke.require(name, sum(line.startswith(check) for line in lines) == 1,
                                  f'missing or duplicate GPU sampler result: {check!r}')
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
                       help='only D3D12 levels, SM6.0 draw/compute, indirect commands, timestamps, swapchain resizing and guards')
    group.add_argument('--only-text', action='store_true', help='check font fallback and visible RichEdit child painting')
    group.add_argument('--only-windows', action='store_true', help='check Win32 popups, WSD composition and native parents')
    group.add_argument('--only-bridges', action='store_true', help='exercise only the platform probes')
    args = parser.parse_args()
    probes = BRIDGES if args.only_bridges else ({**PROBES, **BRIDGES} if args.bridges else PROBES)
    if args.only_d3d12:
        probes = D3D12
    if args.only_text:
        probes = TEXT
    if args.only_windows:
        probes = WINDOWS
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
