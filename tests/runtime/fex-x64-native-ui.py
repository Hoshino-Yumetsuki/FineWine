#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise native progress, controls and menu bars on a packaged x64 FEX runtime.

Usage: python3 -IB tests/runtime/fex-x64-native-ui.py ROOT [--fonts] [--controls] [--font-picker] [--upgrade-from OLD_ROOT] [--work NEW_DIR]
Shows transient windows. Only --font-picker requires manual input. --work keeps logs, JSON results
and control bitmaps; the two first boots use Smoke's disposable HOME.
"""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[1] / 'build'
SFNS = Path('/System/Library/Fonts/SFNS.ttf')
Smoke = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))['Smoke']
PROGRESS = re.compile(rb'wsd: client ([1-9][0-9]*): native progress (?:shown flags=([0-9]+)|ended)')


def compiler():
    for directory in (BUILD / 'llvm-mingw', BUILD / 'fex-darwin/pe-lab/llvm-mingw'):
        cc = directory / 'bin/x86_64-w64-mingw32-clang'
        if cc.is_file() and os.access(cc, os.X_OK):
            return cc  # Preserve the target name of the llvm-mingw wrapper symlink.
    raise RuntimeError('missing repository llvm-mingw x86_64-w64-mingw32-clang')


def check_progress(log, enabled):
    # The WSD log identifies the originating client, not the guest HWND.
    # Boot finishes before IProgressDialog is started by the probe.
    events = PROGRESS.findall(log)
    if not enabled:
        if b'native progress' in log:
            raise RuntimeError(f'progress-off: unexpected WSD progress events: {events!r}')
        return
    if len(events) == 4:
        boot, app = events[0][0], events[2][0]
        if events == [(boot, b'5'), (boot, b''), (app, b'3'), (app, b'')]:
            return
    raise RuntimeError(f'progress: expected paired boot (5) and app (3) events, got {events!r}')


def require_sfns():
    # Match run-fex's public-font filter. An unavailable font is not a
    # successful opt-out comparison, even if the two fallback faces match.
    try:
        info = SFNS.lstat()
        if stat.S_ISREG(info.st_mode) and not (info.st_mode & 0o022):
            with SFNS.open('rb') as font:
                if font.read(4) in (b'\x00\x01\x00\x00', b'OTTO', b'ttcf', b'true'):
                    return
    except OSError as exc:
        raise RuntimeError(f'--fonts: cannot verify 0137: {SFNS} unavailable: {exc}') from exc
    raise RuntimeError(f'--fonts: cannot verify 0137: {SFNS} is not a usable public font')


def check_fonts(smoke, exe):
    results = {}
    for key, suffix in [('A', ''), ('B', '-legacy')]:
        for mode in ('ownfont', 'winefont'):
            tag = mode + suffix
            smoke.start(tag, 'run-file', key, '--file', exe, args=(mode,))
            results[tag] = smoke.finish(tag).rstrip(b'\r\n')

    # Compare the entire application dialog report, including the selected
    # DC face and MapDialogRect units, without assuming one particular DPI.
    own = results['ownfont']
    smoke.require('ownfont', re.fullmatch(rb'face MS Shell Dlg height -?[1-9]\d* selected MS Shell Dlg '
                                          rb'units [1-9]\d*x[1-9]\d*', own), f'invalid ownfont: {own!r}')
    smoke.require('ownfont-legacy', results['ownfont-legacy'] == own,
                  f'own dialog changed: {own!r} vs {results["ownfont-legacy"]!r}')
    smoke.require('winefont', results['winefont'] == b'face System Font',
                  f'cannot verify SFNS.ttf substitution: {results["winefont"]!r}')
    smoke.require('winefont-legacy', results['winefont-legacy'] == results['winefont'],
                  f'legacy opt-out changed a built-in Wine dialog: {results["winefont-legacy"]!r}')
    print(f'[fonts] unchanged: {own.decode()}; Wine dialog: System Font on both prefixes', flush=True)


# Text interiors in mac-look.c's 96 DPI client coordinates. Exclude borders,
# check/radio marks, the combo arrow and the deliberately dim disabled button.
CONTROL_LABELS = {
    'Cancel': (30, 21, 92, 37), 'Install': (130, 21, 192, 37),
    'Checked': (36, 55, 122, 73), 'Unchecked': (150, 55, 236, 73), 'Mixed': (270, 55, 346, 73),
    'Radio on': (36, 81, 122, 99), 'Radio off': (150, 81, 236, 99),
    'Group': (24, 107, 76, 122),
    'Some text': (21, 224, 140, 239), 'First choice': (195, 224, 300, 239),
}


def check_control_bitmap(bitmap):
    """Check the exported pixels independently of GetPixel and return the two button fills."""
    if len(bitmap) < 54:
        raise ValueError('truncated control bitmap header')
    magic, size, offset, dib, width, height, planes, depth, compression, image_size = struct.unpack_from(
        '<2sI4xIIiiHHII', bitmap)
    if (magic != b'BM' or size != len(bitmap) or offset != 54 or dib != 40 or width <= 0 or height <= 0 or
            (planes, depth, compression) != (1, 32, 0) or size != offset + width * height * 4 or
            image_size not in (0, size - offset)):
        raise ValueError('expected a complete bottom-up 32-bit BI_RGB control bitmap')
    if bitmap[offset + 3::4].count(255) != width * height:
        raise ValueError('control bitmap is not fully opaque')

    def pixel(x, y):
        return offset + 4 * ((height - 1 - y) * width + x)

    for label, (left, top, right, bottom) in CONTROL_LABELS.items():
        if right > width or bottom > height:
            raise ValueError(f'control bitmap does not contain {label!r}')
        # Three strokes (six edges) on four scanlines exclude borders and
        # solid fills. Use the strongest channel for light/dark and colored fills.
        rows = 0
        for y in range(top, bottom):
            row = list(struct.iter_unpack('BBBx', bitmap[pixel(left, y):pixel(right, y)]))
            edges = sum(max(abs(b - b0), abs(g - g0), abs(r - r0)) >= 96
                        for (b, g, r), (b0, g0, r0) in zip(row, row[1:]))
            if edges >= 6:
                rows += 1
        if rows < 4:
            raise ValueError(f'{label!r}: only {rows} rows with high-contrast text strokes')

    # COLORREF printed as hex is BBGGRR, the same order as the DIB bytes.
    return tuple(bitmap[p:p + 3].hex().encode() for p in (pixel(24, 29), pixel(124, 29)))


def check_controls(smoke, home):
    """Exercise the same Wine control probe for both backends, without assuming an accent color."""
    features = set(smoke.query('hello')['features'])
    if not {'fex.native-controls.v1', 'fex.appearance.v1'} <= features:
        raise RuntimeError('expected control drawing and palette contracts')
    exe = home / 'mac-look.exe'
    subprocess.run([compiler(), '-O1', '-municode', '-o', exe, HERE / 'mac-look.c', '-lcomctl32', '-lgdi32', '-luser32'],
                   check=True, env=smoke.env, cwd=home)
    config = smoke.prefixes['A'] / 'finewine.json'
    meta = json.loads(config.read_bytes())
    drive = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id'] / 'home/prefix/drive_c'
    for tag, enabled, themed in [('classic', True, False), ('themed', True, True),
                                 ('unstyled', False, True), ('restored', True, True)]:
        meta['settings'] = dict(nativeMacUIVersion=1, macAppearance=enabled, automaticDPI=False, dpi=96)
        config.write_text(json.dumps(meta), encoding='utf-8')
        args = ['sample', f'C:\\{tag}.bmp'] + (['v6'] if themed else [])
        smoke.start(tag, 'run-file', 'A', '--file', exe, args=args)
        result = re.fullmatch(rb'mac-look sample: normal=([a-f0-9]{6}) default=([a-f0-9]{6})', smoke.finish(tag).strip())
        smoke.require(tag, result and (result[1] != result[2]) == enabled, 'unexpected default button fill')
        bitmap = (drive / (tag + '.bmp')).read_bytes()
        smoke.log(tag, 'bmp').write_bytes(bitmap)
        try:
            fills = check_control_bitmap(bitmap)
        except ValueError as exc:
            raise smoke.failure(tag, str(exc)) from exc
        smoke.require(tag, fills == result.groups(), 'control bitmap does not match sampled button fills')
    smoke.require('restored', smoke.log('restored', 'bmp').read_bytes() == smoke.log('themed', 'bmp').read_bytes(),
                  'restoring appearance did not restore the same control pixels')
    print('[controls] opaque bitmaps and label contrast verified for classic, v6, unstyled fallback '
          'and exact v6 restoration', flush=True)


def verify_font_picker(log, output, tenths):
    # A Win32 dialog can produce the same result. Require two presentations on
    # the same WSD connection, not one native window followed by a fallback.
    shown = re.findall(rb'^wsd: client ([1-9][0-9]*): native font panel shown owned=([01])\r?$', log, re.M)
    if len(shown) != 2 or shown != [(shown[0][0], b'0'), (shown[0][0], b'1')] or b'FineWine font: fallback' in log:
        raise ValueError(f'expected an unowned panel followed by its native sheet, got {shown!r}')
    lines = output.splitlines()
    if (not any(line.startswith(f'ownerless=1 tenths={tenths} dpi='.encode()) for line in lines) or
            b'owned=0 enabled=1 pumped=1 error=0' not in lines or b'fex-x64-font-picker: PASS' not in lines):
        raise ValueError('font selection, cancel, owner or Win32 hook probe failed')


def check_font_picker(smoke, home):
    exe = home / 'FineWineFontPicker.exe'
    subprocess.run([compiler(), '-municode', '-Wall', '-Wextra', '-Werror', HERE / 'fex-x64-font-picker.c',
                    '-o', exe, '-lcomdlg32', '-luser32', '-lgdi32'], check=True, env=smoke.env, cwd=home)
    for tag, points, args in [('wide', 12, []), ('ansi', 18, ['--ansi', '--change'])]:
        tag = 'font-picker-' + tag
        print(f'[{tag}] Choose Helvetica {points} pt, confirm, then change the selection and cancel the sheet.',
              flush=True)
        smoke.start(tag, 'run-file', 'A', '--file', exe, args=args)
        out = smoke.finish(tag)
        try:
            verify_font_picker(smoke.log(tag, 'stderr').read_bytes(), out, points * 10)
        except ValueError as exc:
            raise smoke.failure(tag, str(exc)) from exc
        print(f'[{tag}] PASS', flush=True)


def initialize_legacy(smoke, home, previous):
    # A real upgrade, not a modified .update-timestamp: both packages use the
    # same disposable UUID and the previous version must show classic Wine.
    runner = smoke.runner
    try:
        smoke.runner = previous / 'runner.py'
        smoke.start('legacy', 'run-file', 'A', '--file', home / 'native-wine-ui.exe', args=('progress',))
        output = smoke.finish('legacy').splitlines()
        log = smoke.log('legacy', 'stderr').read_bytes()
        smoke.require('legacy', output == [b'dialog'] and re.search(rb'wsd: window [0-9]+ shown by macOS', log),
                      'expected a classic graphical runner as the upgrade baseline')
        check_progress(log, False)
    finally:
        smoke.runner = runner


def run(smoke, home, *, fonts=False, previous=None):
    cc = compiler()
    for name, libs in [('native-wine-ui', ['-lole32', '-luuid', '-lshell32', '-lgdi32']), ('native-menus', [])]:
        subprocess.run([cc, '-O1', '-municode', '-o', home / (name + '.exe'), HERE / (name + '.c'),
                        *libs, '-luser32'], check=True, env=smoke.env, cwd=home)

    for key, tag in [('A', 'progress'), ('B', 'progress-legacy')]:
        config = smoke.prefixes[key] / 'finewine.json'
        meta = json.loads(config.read_bytes())
        if key == 'B':
            # Existing profiles may still carry Wine-only troubleshooting settings.
            # Their values must not turn off the FEX host's native UI.
            meta['settings'] = dict(nativeMacUIVersion=1, macProgressPanels=False, macSystemFont=False,
                                    macMenus=False, macMenuBar=False, environment=[
                                        {'id': str(uuid.uuid4()), 'name': 'FINEWINE_MAC_DROPDOWNS', 'value': '0'}])
            config.write_text(json.dumps(meta), encoding='utf-8')
        prefix = home / 'Library/Application Support/FineWine-FEX-Darwin' / meta['id'] / 'home/prefix'
        if prefix.exists():
            raise RuntimeError(f'{tag}: expected an uninitialized prefix')
        upgrading = key == 'A' and previous is not None
        if upgrading:
            initialize_legacy(smoke, home, previous)
        smoke.start(tag, 'run-file', key, '--file', home / 'native-wine-ui.exe', args=('progress',))
        output = smoke.finish(tag).splitlines()
        log = smoke.log(tag, 'stderr').read_bytes()
        smoke.require(tag, (prefix / '.finewine-ready').is_file() and b'wsd: listening on ' in log,
                      'missing first graphical bootstrap')
        smoke.require(tag, output == [b'panel'], f'expected a native panel, got {output!r}')
        check_progress(log, True)
        classic = re.findall(rb'wsd: window [0-9]+ shown by macOS', log)
        smoke.require(tag, not classic,
                      f'unexpected number of classic windows: {len(classic)}')
        phase = 'upgraded' if upgrading else 'fresh'
        print(f'[{tag}] {phase} graphical prefix {key}: panel and progress events verified', flush=True)

    smoke.start('menubar', 'run-file', 'B', '--file', home / 'native-menus.exe', args=('menubar',))
    output = smoke.finish('menubar').splitlines()
    smoke.require('menubar', output == [b'native-menus menubar: ok'], f'unexpected stdout: {output!r}')
    log = smoke.log('menubar', 'stderr').read_bytes()
    smoke.require('menubar', not PROGRESS.search(log), 'unnecessary progress panel on subsequent launch')
    smoke.require('menubar', b'wsd: native menu type=0 items=2' in log.splitlines(),
                  'WSD did not publish the two-item native menu bar')
    if fonts:
        check_fonts(smoke, home / 'native-wine-ui.exe')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime_root', type=Path)
    parser.add_argument('--upgrade-from', type=Path, help='trusted older FEX runner with classic Wine progress')
    parser.add_argument('--controls', action='store_true', help='exercise classic and v6 control styling on/off/on')
    parser.add_argument('--font-picker', action='store_true', help='interactive: confirm and cancel both font APIs')
    parser.add_argument('--fonts', action='store_true',
                        help='also verify 0137 font isolation with legacy options; requires SFNS.ttf')
    parser.add_argument('--work', type=Path, help='new directory for logs and JSON results')
    args = parser.parse_args()
    root = args.runtime_root.resolve(strict=True)
    if not (root / 'runner.py').is_file() or json.loads((root / 'backend.json').read_bytes()).get('graphics') is not True:
        parser.error('expected a packaged graphical FEX runtime')
    previous = args.upgrade_from.resolve(strict=True) if args.upgrade_from else None
    if previous:
        inf = Path('opt/wine-devel/share/wine/wine.inf')
        if (not (previous / 'runner.py').is_file() or not (previous / inf).is_file() or
                int((previous / inf).stat().st_mtime) == int((root / inf).stat().st_mtime)):
            parser.error('--upgrade-from requires a runner with a different wine.inf timestamp')
    if args.fonts:
        require_sfns()
    os.umask(0o077)
    with ExitStack() as stack:
        if args.work is None:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='fex-native-ui-'))).resolve()
        else:
            work = args.work.absolute()
            if work.resolve().is_relative_to(root) or (previous and work.resolve().is_relative_to(previous)):
                parser.error('--work must be outside the runtime')
            work.mkdir(mode=0o700, exist_ok=False)
            print(f'Logs: {work}', flush=True)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=work, prefix='home-')))
        smoke = Smoke(root, work, home)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            run(smoke, home, fonts=args.fonts, previous=previous)
            if args.controls:
                check_controls(smoke, home)
            if args.font_picker:
                check_font_picker(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print('fex-x64-native-ui: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        sys.exit(f'fex-x64-native-ui: FAIL: {error}')
