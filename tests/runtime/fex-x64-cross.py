#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Cross-process D3D11 presentation on Darwin FEX (host and small decoy windows).

  python3 -IB tests/runtime/fex-x64-cross.py ROOT [--work NEW_DIR]
  python3 -IB tests/runtime/fex-x64-cross.py ROOT --opaque --offset 0 0 --stationary

Compile one AMD64 probe and launch it via the packaged runner's run-file CLI.
The host and a presenter-local decoy both occupy slot 2. Only wsd can attest
to child-plane presentation; neither Present nor a base-plane frame suffices.
No screen capture, input injection or existing prefix is used.
"""

import argparse
import re
import runpy
import signal
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path
from typing import NamedTuple

HERE = Path(__file__).resolve().parent
RECT = rb'(\d+),(\d+) (\d+)x(\d+)'


def check_submission(stdout, rectangles):
    lines = stdout.splitlines()
    expected = [f'fex-x64-cross: phase={i} rect={x},{y} {w}x{h}'.encode()
                for i, (x, y, w, h) in enumerate(rectangles)]
    if not lines or lines[:-1] != expected:
        raise ValueError(f'Win32 child geometry: expected {expected}, got {stdout[:512]!r}')
    marker = re.fullmatch(rb'fex-x64-cross: SUBMITTED parent=([1-9]\d*) child=([1-9]\d*) hwnd=([1-9]\d*) '
                          rb'phases=(\d+) destroyed=1', lines[-1])
    if not marker or marker[1] == marker[2] or int(marker[3]) <= 16 or int(marker[4]) != len(rectangles):
        raise ValueError('missing cross-process submission and destruction record')
    return int(marker[3])


class Route(NamedTuple):
    slot: int
    owner: int
    presenter: int
    attached: int
    detached: int
    shown: int


def only(log, pattern, label):
    matches = list(re.finditer(pattern, log))
    if len(matches) != 1:
        raise ValueError(f'expected one {label}, got {len(matches)}')
    return matches[0]


def child_route(log, hwnd):
    # Reject failures of PRESENT_REGION (18), FW_WSD_EXPORT and FW_WSD_CHILD
    # even if some other frames were successfully shown.
    for error in re.finditer(rb'(?:wsd: client \d+: request |wsd rejected request )(\d+)(?: failed with |: )-?\d+', log):
        if int(error[1]) in (18, 0x46570001, 0x46570002):
            raise ValueError(f'presentation rejected: {error[0].decode()}')
    if re.search(rb'WSI init failed|no wsd window (?:for hwnd|supplied)', log):
        raise ValueError('presentation rejected: WSI initialization failed')

    # Only the HWND crosses the Win32 / wsd boundary. The macOS peer PIDs
    # must instead agree with the host window and the high-bit image buffers.
    attach = only(log, rb'wsd: window (\d+): child (\d+) attached, owner (\d+) presenter (\d+)\b', 'child attach')
    detach = only(log, rb'wsd: window (\d+): child (\d+) detached after (\d+) shown\b', 'child detach')
    wsi = only(log, rb'neptune unixlib wsi \(wsd\): initialized for wsd window (\d+) ', 'Neptune WSI binding')
    slot, child, owner, presenter = map(int, attach.groups())
    if (not 1 <= slot <= 16 or child <= 16 or child != hwnd or int(wsi[1]) != hwnd or
            detach.groups()[:2] != attach.groups()[:2]):
        raise ValueError('child HWND / WSI / attach / detach route mismatch')
    if not wsi.start() < attach.start() < detach.start() or not int(detach[3]):
        raise ValueError('invalid WSI / attach / detach order or zero shown frames')
    images = re.findall(rb'wsd: client (\d+): buffer (\d+) 240x140 stride \d+ fmt \d+ mapped ', log[:attach.start()])
    senders = {int(pid) for pid, buf in images if int(buf) & 0x80000000}
    if not owner or not presenter or owner == presenter or senders != {presenter}:
        raise ValueError(f'wrong presenting client: owner={owner} presenter={presenter} buffers={senders}')
    return Route(slot, owner, presenter, attach.start(), detach.start(), int(detach[3]))


def check_wsd(log, rectangles, hwnd):
    route = child_route(log, hwnd)
    # The first window on *each* connection must be a decoy. Do not allow
    # the two slot-2 windows to be inferred from a single unqualified ID.
    openings = [m for m in re.finditer(rb'wsd: client (\d+): window (\d+) (\d+x\d+) px style ', log)
                if int(m[2]) == route.slot or int(m[1]) in (route.owner, route.presenter)]
    windows = [(int(m[1]), int(m[2]), m[3]) for m in openings]
    if route.slot != 2 or windows != [(route.owner, 1, b'64x48'), (route.owner, 2, b'640x480'),
                                      (route.presenter, 1, b'80x48'), (route.presenter, 2, b'96x48')]:
        raise ValueError(f'missing or ambiguous same-slot collision: {windows!r}')
    host, decoy = openings[1].start(), openings[3].start()
    owner_exit = only(log, fr'wsd: client {route.owner} disconnected\b'.encode(), 'owner disconnect').start()
    presenter_exit = only(log, fr'wsd: client {route.presenter} disconnected\b'.encode(), 'presenter disconnect').start()
    if not host < decoy < route.attached < route.detached < presenter_exit < owner_exit:
        raise ValueError('child route outside live owner/presenter connections')
    plane = only(log, rb'wsd: window (\d+): overlay plane created\b', 'overlay plane creation')
    if int(plane[1]) != route.slot or not decoy < plane.start() < route.attached:
        raise ValueError('overlay created on wrong slot or before collision')

    # logState has no PID. Learn the host frame size in points before the
    # collision, then reject any overlay on the small window, even at 2x DPI.
    host_size = decoy_size = None
    host_shown = False
    layouts, samples, destroyed = [], [], []
    for event in re.finditer(rb'wsd: window (\d+):? ([^\r\n]*)', log):
        at, slot, detail = event.start(), int(event[1]), event[2]
        if rect := re.match(rb'overlay at px \(' + RECT + rb'\)', detail):
            if slot != route.slot or not plane.start() < at < route.detached:
                raise ValueError('overlay layout outside the target lifetime')
            layouts.append((at, tuple(map(int, rect.groups()))))
        if slot != route.slot:
            if re.search(rb'\boverlay_presented=[1-9]\d*\b', detail):
                raise ValueError('overlay on an unrelated window')
            continue
        if detail.startswith(b'shown by macOS') and host < at < decoy:
            host_shown = True
        if not (state := re.match(rb'\[(show|show\+1s|destroy)\]: ', detail)):
            continue
        frame = re.search(rb'\bframe=\(-?\d+,-?\d+ (\d+)x(\d+)\)', detail)
        fields = dict(re.findall(rb'\b(presented|overlay_presented)=(\d+)\b', detail))
        if not frame or len(fields) != 2:
            raise ValueError('incomplete wsd window snapshot')
        size = tuple(map(int, frame.groups()))
        count = int(fields[b'overlay_presented'])
        if state[1] == b'show' and host < at < decoy and not host_size:
            host_size = size
        if state[1] == b'show' and decoy < at < route.attached and size != host_size and not decoy_size:
            decoy_size = size
        if count and (size != host_size or not route.attached < at < route.detached):
            raise ValueError('overlay on a decoy or outside the attached lifetime')
        if state[1] == b'destroy':
            destroyed.append((at, size))
        elif size == host_size:
            samples.append((at, state[1], int(fields[b'presented']), count))

    if not host_shown or not host_size or not decoy_size or not all(a > b for a, b in zip(host_size, decoy_size)):
        raise ValueError('missing unambiguous shown host and same-slot decoy frames')
    if (len(destroyed) != 2 or destroyed[0][1] != decoy_size or destroyed[1][1] != host_size or
            not route.detached < destroyed[0][0] < presenter_exit < destroyed[1][0] < owner_exit):
        raise ValueError('expected child detach, decoy destruction, presenter exit, then host destruction')
    if not layouts or [rect for _, rect in layouts] != rectangles or layouts[0][0] >= route.attached:
        raise ValueError(f'wrong overlay geometry: {layouts!r}, expected {rectangles!r}')

    # overlayAt logs the first layout just before attach. On MoveWindow a
    # layout and the host re-show travel on different sockets. Require fresh
    # counter growth after BOTH, not just a large cumulative detach count.
    last = route.attached
    previous = 0
    for i, (at, rect) in enumerate(layouts):
        end = layouts[i + 1][0] if i + 1 < len(layouts) else route.detached
        if i:
            if at <= last:
                raise ValueError('move before the first presentation sample')
            baselines = [(t, n) for t, kind, _, n in samples if last < t < end and kind == b'show']
            if len(baselines) != 1 or baselines[0][1] < previous:
                raise ValueError('missing or regressed host counter at move')
            last, previous = baselines[0]
        evidence = [(t, n) for t, kind, base, n in samples if max(at, last) < t < end and kind == b'show+1s'
                    and base > 0 and n >= previous + 2]
        if not evidence:
            raise ValueError(f'missing two new overlay presentations at {rect}')
        last, previous = evidence[-1]
    counts = [n for t, _, _, n in samples if route.attached < t < route.detached]
    if counts != sorted(counts):
        raise ValueError('host overlay counter regressed while attached')
    if route.shown < max(counts):
        raise ValueError('detach count below observed overlay presentations')
    return route


def run(args, work, home):
    # Reuse the real CLI, private HOME, DWORD result checks and stop handling,
    # without running the unrelated smoke probes or registering an app key.
    smoke = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))['Smoke'](args.root.resolve(strict=True), work, home)
    exe = home / 'fex-x64-cross.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-s',
                    HERE / 'fex-x64-cross.c', '-o', exe, '-ld3d11', '-ldxguid', '-lgdi32', '-luser32'],
                   env=smoke.env, cwd=home, check=True)
    options = ['--offset', *map(str, args.offset)]
    rectangles = [(*args.offset, 240, 140)]
    if args.opaque:
        options.append('--opaque')
    if args.stationary:
        options.append('--stationary')
    else:
        options.extend(['--move-to', *map(str, args.move_to)])
        rectangles.append((*args.move_to, 320, 200))
    try:
        if smoke.query('hello').get('runner') != 'fex-darwin-x64':
            raise ValueError('expected the Darwin FEX runner')
        smoke.start('cross', 'run-file', 'A', '--file', exe, args=options)
        hwnd = check_submission(smoke.finish('cross'), rectangles)
        print('fex-x64-cross: child readback and Present succeeded; checking wsd', flush=True)
        route = check_wsd(smoke.log('cross', 'stderr').read_bytes(), rectangles, hwnd)
        print(f'wsd: owner={route.owner} presenter={route.presenter} slot={route.slot} '
              f'child={hwnd} detached after {route.shown} shown; host destroyed last')
    finally:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        clean = smoke.cleanup()
    if not clean:
        raise RuntimeError('runner cleanup failed')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('root', type=Path, help='packaged runtime containing runner.py')
    parser.add_argument('--work', type=Path, help='new directory to retain logs and result JSON')
    parser.add_argument('--opaque', action='store_true', help='ordinary host instead of a layered host')
    parser.add_argument('--offset', nargs=2, type=int, metavar=('X', 'Y'), default=(40, 60))
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--move-to', nargs=2, type=int, metavar=('X', 'Y'), default=(300, 260))
    group.add_argument('--stationary', action='store_true', help='skip the move and resize phase')
    args = parser.parse_args()
    if not (0 <= args.offset[0] <= 400 and 0 <= args.offset[1] <= 340 and
            0 <= args.move_to[0] <= 320 and 0 <= args.move_to[1] <= 280):
        parser.error('child must fit within the 640x480 host')
    if not (args.root / 'runner.py').is_file():
        parser.error('missing runner.py')
    with ExitStack() as stack:
        if args.work is None:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='fex-x64-cross-'))).resolve()
        else:
            work = args.work.resolve()
            if work.is_relative_to(args.root.resolve()):
                parser.error('--work must be outside the runtime')
            work.mkdir(mode=0o700, exist_ok=False)
            print(f'Logs: {work}', flush=True)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=work, prefix='home-')))
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        run(args, work, home)
    print('fex-x64-cross: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'fex-x64-cross: FAIL: {error}')
