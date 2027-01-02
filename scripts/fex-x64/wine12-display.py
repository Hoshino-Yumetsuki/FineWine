#!/usr/bin/python3 -IB
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Add the pinned Voile bridges to a disposable x86_64 Linux Wine 12 export.

Run after git archive of WINE_COMMIT from finewine-sources.lock and any
shared FineWine patches, before configure. A scratch git init is fine
(no remotes or history). No checkout, fetch or build.
"""

import argparse
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PREP = runpy.run_path(str(HERE / 'prepare-display.py'))
VOILE = next(p for p in PREP['SOURCES'] if p.path == 'voile/wine')
git = PREP['git']  # offline, no replacements, hooks or lazy fetches
DRIVERS = VOILE.inputs
FILES = ('configure.ac', 'configure', 'loader/wine.inf.in', 'programs/explorer/desktop.c', 'dlls/mmdevapi/main.c')
PATCHES = ('wine/0001-child-surfaces.patch', 'wine/0002-work-area.patch',
           'bridge12/0001-register-drivers.patch', 'bridge12/0002-wine12-abi.patch',
           'wine/0003-layered-window-style.patch', 'wine/0004-owned-windows.patch',
           'wine/0005-deferred-gdi-flush.patch', 'wine/0006-client-frame.patch',
           'wine/0007-neptune-wsi-pacing.patch', 'wine/0008-focused-text-paste.patch',
           'wine/0009-gdi-surface-damage.patch',
           'wine/0013-neptune-wsi-return.patch', 'wine/0014-child-refresh.patch',
           'wine/0015-window-cursor-ownership.patch', 'wine/0016-native-menus.patch',
           'wine/0017-native-progress.patch', 'wine/0018-child-presenter.patch',
           'wine/0019-render-period.patch', 'wine/0020-native-alerts.patch', 'wine/0021-native-files.patch',
           'wine/0022-native-color.patch', 'wine/0023-native-dock.patch', 'wine/0024-right-shift.patch',
           'wine/0026-neptune-wake-drain.patch', 'wine/0027-native-tray.patch',
           'wine/0028-native-controls.patch', 'wine/0029-frame-units.patch',
           'wine/0030-native-font-picker.patch', 'wine/0032-minimized-hide.patch',
           'wine/0033-native-shell.patch', 'wine/0034-display-gamma.patch',
           'wine/0035-fullscreen-exit-frame.patch', 'wine/0036-fullscreen-present.patch',
           'wine/0037-layered-pixels.patch', 'wine/0038-frame-order.patch',
           'wine/0039-flush-mouse-motion.patch', 'wine/0040-display-mode-catalogue.patch',
           'wine/0041-iconic-restore.patch', 'wine/0042-cross-damage.patch')
DRIVER_HEADERS = ('finewine-surface.h', 'finewine-menu.h', 'obelisk-menu.h', 'finewine-progress.h', 'finewine-alert.h',
                  'finewine-file.h', 'obelisk-file.h', 'finewine-picker.h', 'obelisk-picker.h',
                  'finewine-dock.h', 'obelisk-dock.h', 'finewine-tray.h', 'obelisk-tray.h',
                  'finewine-control.h', 'obelisk-control.h', 'obelisk-font-picker.h',
                  'finewine-shell.h', 'obelisk-live.h', 'finewine-gamma.h', 'finewine-modes.h')


def adapt(src, repo):
    # Some build scripts git init an export solely to isolate git apply.
    for parent in (src, *src.parents):
        if parent == ROOT and src.is_relative_to(ROOT / 'build'):
            break
        dot = parent / '.git'
        if not os.path.lexists(dot):
            continue
        if (parent == src and dot.is_dir() and not dot.is_symlink() and
                git(src, 'rev-parse', '--show-toplevel') == str(src) and
                not git(src, 'remote') and not git(src, 'rev-list', '--all', '--max-count=1')):
            continue
        raise ValueError(f'refusing to modify a checkout: {parent}')
    for name in ('Makefile', 'include/config.h', *DRIVERS):
        if os.path.lexists(src / name):
            raise ValueError(f'expected a fresh export, found {name}')
    for name in (*FILES, 'VERSION', 'dlls/mmdevapi/unixlib.h'):
        path = src / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f'expected a regular source file without symlinks: {path}')
    # The old and new audio tables have the same length but different slots.
    if ((src / 'VERSION').read_text().strip() != 'Wine version 12.0-rc1' or
            PREP['sha256'](src / 'dlls/mmdevapi/unixlib.h') !=
            '0de9fde40d091d82afb74df6d01628b87044fc4e0976289af8872919cea2fc21'):
        raise ValueError('expected the FineWine Wine 12.0-rc1 mmdevapi ABI')
    if git(repo, 'rev-parse', '--verify', VOILE.commit + '^{tree}') != VOILE.tree:
        raise ValueError(f'wrong Voile tree for {VOILE.commit}')

    # Apply every hunk in private staging before touching any existing source.
    with tempfile.TemporaryDirectory(prefix='.bridge12-', dir=src) as tmp:
        stage = Path(tmp)
        git(stage, 'init', '-q', '--template=')  # keep git apply out of the enclosing repo
        for name in FILES:
            (stage / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(src / name, stage / name)
        archive = stage / 'drivers.tar'
        git(repo, 'archive', '--format=tar', f'--output={archive}', VOILE.commit, *DRIVERS)
        subprocess.run(['/usr/bin/bsdtar', '-xf', archive, '--no-same-owner', '--no-xattrs',
                        '--no-mac-metadata', '-C', stage], check=True)
        for name in DRIVER_HEADERS:
            shutil.copyfile(HERE / name, stage / 'dlls/wineobelisk.drv' / name)
        # Use the original shared 0056 layout even in a standalone driver export.
        source, = (ROOT / 'patches/runtime').glob('0056-*.patch')
        if source.is_symlink() or not source.is_file():
            raise ValueError('missing shared panel layout')
        git(stage, 'apply', '--include=dlls/winemac.drv/filepanel.h', source)
        (stage / 'dlls/winemac.drv/filepanel.h').rename(stage / 'dlls/wineobelisk.drv/filepanel.h')
        for name in PATCHES:
            git(stage, 'apply', '--whitespace=error', ROOT / 'patches/fex-darwin' / name)
        for name in DRIVERS:
            PREP['publish'](stage / name, src / name)
        for name in FILES:
            (stage / name).replace(src / name)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('snapshot', type=Path, help='unconfigured Wine 12 source export, modified in place')
    parser.add_argument('--voile', type=Path, default=PREP['ROOT'] / VOILE.path, help='local voile/wine checkout')
    args = parser.parse_args()
    try:
        adapt(args.snapshot.resolve(strict=True), args.voile.resolve(strict=True))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(f'Wine 12: added Obelisk display, audio and nptunix from {VOILE.commit}')
