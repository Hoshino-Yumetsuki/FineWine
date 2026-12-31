#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise Darwin FEX display settings on a single disposable prefix.

  python3 -IB tests/runtime/fex-x64-display.py ROOT [--work NEW_DIR]
  python3 -IB tests/runtime/fex-x64-display.py --offline

ROOT is the packaged runner. Keep the primary display, menu bar and Dock
unchanged during the round trip. --offline uses no display or runtime.
"""

import argparse
import json
import math
import re
import runpy
import signal
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

HERE = Path(__file__).resolve().parent
CASES = (
    ('default', {}),
    ('points', {'retinaMode': False, 'automaticDPI': True, 'dpi': 144}),
    ('manual', {'retinaMode': True, 'automaticDPI': False, 'dpi': 144}),
    # The Darwin FEX backend has fixed render size but no automatic MetalFX.
    ('scaled', {'retinaMode': True, 'automaticDPI': True, 'dpi': 144, 'renderSizeEnabled': True,
                'renderScale': 75, 'metalFXUpscaling': True}),
    # Not the default 75: detect a backend that reads only the enable bit.
    ('rescaled', {'retinaMode': True, 'automaticDPI': True, 'renderSizeEnabled': True, 'renderScale': 85}),
    ('scaled-points', {'retinaMode': False, 'automaticDPI': True, 'renderSizeEnabled': True, 'renderScale': 75}),
    ('exclusive', {'fullScreenMode': 'exclusive'}),
    ('borderless', {'fullScreenMode': 'borderless', 'retinaMode': False}),
    ('scaled-exclusive', {'fullScreenMode': 'exclusive', 'renderSizeEnabled': True, 'renderScale': 75}),
    ('restore', {'retinaMode': True, 'automaticDPI': True, 'dpi': 144, 'renderSizeEnabled': False, 'renderScale': 75}),
)

DISPLAY = re.compile(rb'wsd: FineWine display: points=(\d+)x(\d+) backing=(\d+\.\d+) retina=([01]) '
                     rb'render=(\d+) desktop=(\d+)x(\d+) work=(-?\d+),(-?\d+) (\d+)x(\d+) '
                     rb'inset=(\d+) hz=(\d+)\b')
RENDER = re.compile(rb"wsd: render percent: requested (none|\d+), applied (\d+); the screen's scale "
                    rb'(\d+\.\d+) reaches the clients as (\d+\.\d+) \(desktop (\d+)x(\d+) px\)')


def rounded(value):
    # Positive lround, not Python's ties-to-even (e.g. 949 * 1.5).
    return math.floor(value + 0.5)


def expected(screen, settings):
    width, height = screen['points']
    backing, housing = screen['backing'], screen['housing']
    if width <= 0 or height <= 0 or backing <= 0:
        raise ValueError(f'invalid Cocoa primary display: {screen}')
    # 0181: the full-screen Space starts one point below the camera housing,
    # not necessarily at the desktop menu bar's lower edge.
    inset = math.ceil(housing + 1) if housing > 0 else 0
    if settings.get('fullScreenMode', 'space') != 'space' or inset >= height / 2:
        inset = 0
    retina = settings.get('retinaMode', True)
    native = backing if retina else 1
    dpi = rounded(96 * min(4, max(1, native))) if settings.get('automaticDPI', True) else settings['dpi']
    percent = settings['renderScale'] if settings.get('renderSizeEnabled') else 100
    scale = native
    if percent < 100:
        floor = max(640 / width, 480 / (height - inset))
        scale = min(native, max(native * percent / 100, floor))
    desktop = [rounded(width * scale), rounded((height - inset) * scale)]

    # Cocoa reference coordinates are already relative to the full screen's
    # top left. Intersect in points, then round origin and extent separately.
    x, y, w, h = screen['visible']
    left, top = max(0, x), max(inset, y)
    right, bottom = min(width, x + w), min(height, y + h)
    if right <= left or bottom <= top:
        raise ValueError(f'invalid Cocoa visible frame: {screen}')
    work = [rounded(v * scale) for v in (left, top - inset, right - left, bottom - top)]
    x, y, w, h = work
    area = [x, y, min(desktop[0], x + w), min(desktop[1], y + h)]
    wsd = {'points': [round(width), round(height)], 'backing': backing, 'retina': int(retina), 'render': percent,
           'desktop': desktop, 'work': work, 'inset': inset, 'hz': screen['hz']}
    windows = {'mode': desktop, 'bpp': 32, 'hz': screen['hz'] or 60, 'dpi': dpi, 'monitor': [0, 0, *desktop],
               'work': area, 'spi': area}
    return wsd, windows, scale


def single(pattern, stderr, label):
    matches = pattern.findall(stderr)
    if len(matches) != 1:
        raise ValueError(f'expected one {label} record, found {len(matches)}')
    return matches[0]


def verify(screen, settings, stdout, stderr):
    want, windows, scale = expected(screen, settings)
    fields = single(DISPLAY, stderr, 'wsd FineWine display')
    pw, ph, retina, percent, width, height, x, y, w, h, inset, hz = map(int, fields[:2] + fields[3:])
    observed = {'points': [pw, ph], 'backing': float(fields[2]), 'retina': retina, 'render': percent,
                'desktop': [width, height], 'work': [x, y, w, h], 'inset': inset, 'hz': hz}
    if not math.isclose(observed['backing'], want['backing'], abs_tol=0.000501):
        raise ValueError(f"wsd backing={observed['backing']} != Cocoa {want['backing']}")
    for key in want.keys() - {'backing'}:
        if observed[key] != want[key]:
            raise ValueError(f'wsd {key}: got {observed[key]}, expected {want[key]}')
    requested, applied, physical, effective, rw, rh = single(RENDER, stderr, 'wsd render percent')
    if ((100 if requested == b'none' else int(requested)) != percent or int(applied) != percent or
            float(physical) != observed['backing'] or not math.isclose(float(effective), scale, abs_tol=0.000501) or
            [int(rw), int(rh)] != want['desktop']):
        raise ValueError(f'inconsistent wsd render percent: {requested!r}, {applied!r}, {physical!r}, '
                         f'{effective!r}, {rw!r}x{rh!r}; expected {percent}% at {scale:g}')
    actual = json.loads(stdout)
    if actual != windows:
        raise ValueError(f'Windows display: got {actual}, expected {windows}')
    return actual


def offline():
    # Independent fixtures, not generated by expected(). The 34-point menu
    # bar is one point deeper than the 33-point full-screen camera inset.
    screen = {'points': [1512, 982], 'backing': 2, 'housing': 32, 'visible': [0, 34, 1512, 915], 'hz': 120}
    settings = dict(CASES)
    cases = {
        'default': (1, 100, 2, 3024, 1898, 2, 1830, 192),
        'points': (0, 100, 1, 1512, 949, 1, 915, 96),
        'manual': (1, 100, 2, 3024, 1898, 2, 1830, 144),
        'scaled': (1, 75, 1.5, 2268, 1424, 2, 1373, 192),
        'rescaled': (1, 85, 1.7, 2570, 1613, 2, 1556, 192),
        'scaled-points': (0, 75, 0.75, 1134, 712, 1, 686, 96),
        'exclusive': (1, 100, 2, 3024, 1964, 68, 1830, 192),
        'borderless': (0, 100, 1, 1512, 982, 34, 915, 96),
        'scaled-exclusive': (1, 75, 1.5, 2268, 1473, 51, 1373, 192),
        'restore': (1, 100, 2, 3024, 1898, 2, 1830, 192),
    }
    if list(cases) != list(settings):
        raise AssertionError('missing offline fixture for a display policy')
    for name, (retina, percent, scale, w, h, y, wh, dpi) in cases.items():
        inset = 0 if name in ('exclusive', 'borderless', 'scaled-exclusive') else 33
        area = [0, y, w, y + wh]
        result = {'mode': [w, h], 'bpp': 32, 'hz': 120, 'dpi': dpi, 'monitor': [0, 0, w, h], 'work': area, 'spi': area}
        requested = 'none' if name == 'default' else str(percent)
        logs = (f"wsd: render percent: requested {requested}, applied {percent}; the screen's scale 2.000 "
                f'reaches the clients as {scale:.3f} (desktop {w}x{h} px)\r\n'
                f'wsd: FineWine display: points=1512x982 backing=2.000 retina={retina} render={percent} '
                f'desktop={w}x{h} work=0,{y} {w}x{wh} inset={inset} hz=120\n').encode()
        verify(screen, settings[name], json.dumps(result), logs)
        for bad, stderr in ((dict(result, dpi=dpi + 1), logs), (dict(result, work=result['monitor']), logs),
                            (dict(result, spi=result['monitor']), logs), (dict(result, mode=[w, h + 2]), logs),
                            (result, logs.replace(f'inset={inset}'.encode(), b'inset=34')), (result, logs + logs),
                            (result, logs.replace(b'backing=2.000', b'backing=1.000')),
                            (result, logs.replace(b'work=0,', b'work=1,')),
                            (result, logs.replace(b'clients as ', b'clients as 9')),
                            (result, logs.splitlines()[1]), (result, logs.replace(b'applied ', b'applied 9'))):
            try:
                verify(screen, settings[name], json.dumps(bad), stderr)
            except ValueError:
                continue
            raise AssertionError(f'{name}: accepted inconsistent readings: {bad}, {stderr!r}')

    # No notch, a left Dock, fractional backing, and reduction on a small
    # desktop. Neither rendering nor the 640x480 guard changes automatic DPI.
    for backing, tag, size, dpi, area in (
        (1, 'default', [800, 600], 96, [40, 24, 800, 600]),
        (1, 'scaled', [640, 480], 96, [32, 19, 640, 480]),
        (1.5, 'default', [1200, 900], 144, [60, 36, 1200, 900]),
        (3, 'points', [800, 600], 96, [40, 24, 800, 600]),
    ):
        primary = {'points': [800, 600], 'housing': 0, 'visible': [40, 24, 760, 576], 'backing': backing, 'hz': 60}
        _, win, _ = expected(primary, settings[tag])
        if (win['mode'], win['dpi'], win['work']) != (size, dpi, area):
            raise AssertionError(f'backing={backing} {tag}: {win}')
    tiny = {'points': [600, 450], 'housing': 0, 'visible': [0, 0, 600, 450], 'backing': 2, 'hz': 0}
    for tag in ('points', 'scaled-points'):
        _, win, _ = expected(tiny, settings[tag])
        if win['mode'] != [600, 450] or win['hz'] != 60:
            raise AssertionError(f'{tag} must not enlarge a smaller desktop: {win}')


def build(home, env):
    source = HERE / 'fex-x64-display.c'
    primary, exe = home / 'primary', home / 'display.exe'
    flags = ['-O2', '-Wall', '-Wextra', '-Werror']
    subprocess.run(['/usr/bin/clang', *flags, '-x', 'objective-c', '-fobjc-arc', '-fno-modules',
                    '-mmacosx-version-min=15.0', source, '-framework', 'AppKit', '-framework', 'Foundation',
                    '-o', primary], cwd=home, env=env, check=True)
    subprocess.run(['x86_64-w64-mingw32-gcc', *flags, '-s', source, '-o', exe, '-luser32'],
                   cwd=home, env=env, check=True)
    return primary, exe


def exercise(smoke, home):
    hello = smoke.query('hello')
    features = hello.get('features')
    smoke.require('hello', hello.get('protocol') == 1 and hello.get('runner') == 'fex-darwin-x64'
                  and isinstance(features, list) and 'fex.display.v1' in features, f'missing display feature: {hello}')
    primary, exe = build(home, smoke.env)
    screen = json.loads(subprocess.check_output([primary], cwd=home, env=smoke.env, timeout=15))
    smoke.log('primary', 'json').write_text(json.dumps(screen) + '\n')
    path = smoke.prefixes['A'] / 'finewine.json'
    metadata = json.loads(path.read_bytes())
    results = {}
    for tag, settings in CASES:
        if 'fullScreenMode' in settings and 'fex.fullscreen.v1' not in features:
            raise ValueError('runtime has no negotiated full-screen policy')
        # finish() has drained the last process tree. Preserve the UUID and
        # leave the previous Wine state in place to catch stale mode and DPI.
        path.write_text(json.dumps(dict(metadata, settings=settings)) + '\n')
        smoke.start(tag, 'run-file', 'A', '--file', exe)
        output = smoke.finish(tag)
        try:
            result = verify(screen, settings, output, smoke.log(tag, 'stderr').read_bytes())
        except ValueError as error:
            raise smoke.failure(tag, str(error)) from error
        results[tag] = result
        print(f"[{tag}] {result['mode']} work={result['work']} dpi={result['dpi']} hz={result['hz']}", flush=True)
    smoke.require('restore', results['default'] == results['restore'], 'did not restore the initial display')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('root', type=Path, nargs='?', help='packaged Darwin FEX runtime')
    parser.add_argument('--work', type=Path, help='new directory to retain per-case logs and results')
    parser.add_argument('--offline', action='store_true', help='only check synthetic measurements')
    args = parser.parse_args()
    if args.offline:
        if args.root or args.work:
            parser.error('--offline takes no runtime or work directory')
        offline()
        print('fex-x64-display: offline checks passed')
        return
    if not args.root or not (args.root / 'runner.py').is_file():
        parser.error('supply a packaged runtime containing runner.py')
    root = args.root.resolve(strict=True)
    with ExitStack() as stack:
        if args.work:
            work = args.work.resolve()
            if work.is_relative_to(root):
                parser.error('--work must be outside the runtime')
            work.mkdir(mode=0o700, exist_ok=False)
            print(f'Logs: {work}', flush=True)
        else:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='fex-x64-display-'))).resolve()
        home = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=work, prefix='home-')))
        smoke = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))['Smoke'](root, work, home)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print('fex-x64-display: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-display: FAIL: {error}')
