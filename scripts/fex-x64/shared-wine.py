#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Export the standard FineWine source and select its portable changes for FEX.

No Wine checkout or prefix is modified. Only Git objects from the locked
commit are read, even when the normal FineWine build has patched the tree.
"""

import argparse
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PATCHES = REPO / 'patches'
RUNTIME = PATCHES / 'runtime'
DARWIN = PATCHES / 'fex-darwin'
PREP = runpy.run_path(str(HERE / 'prepare-display.py'))
BRIDGE = runpy.run_path(str(HERE / 'wine12-display.py'))
WDM = runpy.run_path(str(HERE / 'driver-series.py'))
MENU = runpy.run_path(str(HERE / 'native-menu-series.py'))
PROGRESS = runpy.run_path(str(HERE / 'native-progress-series.py'))
FONT = runpy.run_path(str(HERE / 'native-font-series.py'))
PANELS = runpy.run_path(str(HERE / 'native-file-series.py'))
DOCK = runpy.run_path(str(HERE / 'native-dock-series.py'))
PICKER = runpy.run_path(str(HERE / 'native-picker-series.py'))
ALERT = runpy.run_path(str(HERE / 'native-alert-series.py'))
LIVE = runpy.run_path(str(HERE / 'native-live-series.py'))
CONTROLLERS = runpy.run_path(str(HERE / 'controller-series.py'))
BUS_HEADERS = ('dualsense-guest.h', 'dualsense-wire.h')
HEAP = runpy.run_path(str(HERE / 'heap-series.py'))
ADAPTERS = {'native-live-series.py': LIVE, 'controller-series.py': CONTROLLERS,
            'driver-series.py': WDM, 'native-menu-series.py': MENU, 'native-progress-series.py': PROGRESS,
            'native-font-series.py': FONT, 'heap-series.py': HEAP,
            'native-alert-series.py': ALERT, 'native-file-series.py': PANELS,
            'native-picker-series.py': PICKER, 'native-dock-series.py': DOCK}
git = PREP['git']

# This is a selection, not an application order. The native build owns the
# order. Never auto-apply a new patch solely because `git apply` accepts it:
# e.g. the ARM64EC/Apple, MSync, WoW64 and graphics ABIs are not this target's.
PORTABLE = {
    'loader, files and processes': '0006 0013 0123 0127 0141 0163 0164 0166 0234 0240 0268 0297',
    'heap, synchronization and timers': '0016 0053 0058 0062 0161 0174 0179 0185 0222 0236',
    'network and credentials': '0021 0063 0064 0075 0119',
    'text, controls and applications': '0015 0029 0065 0066 0122 0129 0162 0191 0223 0285',
    'graphics, audio and media': '0067 0068 0073 0074 0078 0079 0082 0083 0090 0121 0124 0184 0192 0274 0286 0298',
    'device and service interfaces': '0069 0241 0256',
    'diagnostics': '0093 0251 0275 0276',
    'native live controls': ' '.join(LIVE['SERIES']),
    'controller bridge': ' '.join(CONTROLLERS['SERIES']),
    'native files': ' '.join(PANELS['SERIES']),
    'native alerts and static controls': ' '.join(ALERT['SERIES']),
    'native dock': ' '.join(DOCK['SERIES']),
    'native color and font pickers': ' '.join(PICKER['SERIES']),
    'native menus': ' '.join(MENU['SERIES']),
    'native progress': ' '.join(PROGRESS['SERIES']),
    'native fonts': ' '.join(FONT['SERIES']),
}
# 0053 supplies context to 0161. Its nested wait path is specific to WoW64 children.
# 0058 contains several unrelated loader changes. Adapt only heap policy, CPU
# count, RAM and short names. Omit the Mach-only Unix parts of 0161 and 0174.
# Share 0192's validated source-alpha and position-only flags, not the
# winemac Objective-C implementation. The FEX presenter consumes them in WSD.
FILES = {**LIVE['FILES'], **CONTROLLERS['FILES'], **MENU['FILES'], **PROGRESS['FILES'], **FONT['FILES'], **PICKER['FILES'], **DOCK['FILES'],
         **PANELS['FILES'], **ALERT['FILES'], **HEAP['FILES'], '0161': 'dlls/ntdll/sync.c', '0174': 'dlls/ntdll/sync.c',
         '0184': 'dlls/win32u/window.c',
         '0192': ('dlls/win32u/window.c', 'include/wine/gdi_driver.h')}


def common(script, **paths):
    env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', LC_ALL='C', REPO=str(REPO),
               **{k: str(v) for k, v in paths.items()})
    return subprocess.check_output(['/bin/bash', '-euc',
        '. "$REPO/scripts/lib/sources-lock.sh"; lock_load; . "$REPO/scripts/lib/wine-series.sh"; ' + script],
        env=env, text=True).splitlines()


def profile():
    commit, *queue = common('printf "%s\\n" "$WINE_COMMIT"; patch_series')
    if not re.fullmatch('[0-9a-f]{40}', commit):
        raise ValueError('expected a full Wine commit in finewine-sources.lock')
    ids = [number for group in PORTABLE.values() for number in group.split()] + list(WDM['SERIES'])
    if len(set(ids)) != len(ids) or set(FILES) - set(ids):
        raise ValueError('duplicate or dangling Wine patch selection')
    expected = {(PATCHES / name, number) for name, numbers in WDM['BASE'].items() for number in numbers}
    expected.update((RUNTIME, number) for number in ids)
    selected = [Path(p) for p in queue if (Path(p).parent, Path(p).name[:4]) in expected]
    if len(selected) != len(expected) or {(p.parent, p.name[:4]) for p in selected} != expected:
        raise ValueError('missing or ambiguous patch in the FineWine series')
    for patch in selected:
        if not patch.is_file() or patch.is_symlink():
            raise ValueError(f'expected a regular FineWine patch: {patch}')
    return commit, selected


def export(repo, commit, work):
    repo = repo.resolve(strict=True)
    if not (repo / '.git').exists() or git(repo, 'rev-parse', '--show-toplevel') != str(repo):
        raise ValueError(f'expected Wine checkout: {repo}')
    if git(repo, 'rev-parse', '--verify', commit + '^{commit}') != commit:
        raise ValueError('the FineWine Wine commit is not available locally')
    archive = work / 'wine.tar'
    git(repo, 'archive', '--format=tar', f'--output={archive}', commit)
    src = work / 'src'
    src.mkdir()
    subprocess.run(['/usr/bin/bsdtar', '-xf', archive, '--no-same-owner', '--no-xattrs',
                    '--no-mac-metadata', '-C', src], check=True)
    archive.unlink()
    # Keep git apply from discovering a parent checkout and skipping paths.
    git(src, 'init', '-q', '--template=')
    return src


def adapter(path):
    matches = [name for name, module in ADAPTERS.items() if module['required'](path)]
    if len(matches) > 1:
        raise ValueError(f'ambiguous patch adapter: {path}')
    return matches[0] if matches else None


def apply(src, patches):
    for p in patches:
        number = p.name[:4]
        selected = FILES.get(number) if p.parent == RUNTIME else None
        args = []
        name = adapter(p)
        if name:
            body = ADAPTERS[name]['adapt'](p)
        if selected:
            if not name:
                body = p.read_text()
            for file in (selected,) if isinstance(selected, str) else selected:
                if f'+++ b/{file}\n' not in body:
                    raise ValueError(f'missing {file} in {p.name}')
                args.append('--include=' + file)
        if p.parent == RUNTIME and number in WDM['EXCLUDE']:
            args.append('--exclude=' + WDM['EXCLUDE'][number])
        if name:
            p = src.parent / p.name
            p.write_text(body)
            args.append('--recount')
        git(src, 'apply', *args, p)
    WDM['verify'](src)


def record(patch):
    result = dict(path=str(patch.relative_to(PATCHES)), sha256=PREP['sha256'](patch))
    if patch.parent == RUNTIME and patch.name[:4] in FILES:
        result['only'] = FILES[patch.name[:4]]
    if patch.parent == RUNTIME and patch.name[:4] in WDM['EXCLUDE']:
        result['exclude'] = WDM['EXCLUDE'][patch.name[:4]]
    if name := adapter(patch):
        result['adapter'] = name
    return result


def prepare(repo, dest):
    commit, patches = profile()
    if os.path.lexists(dest) or dest.resolve().is_relative_to(repo.resolve()):
        raise ValueError('choose a new directory outside the Wine checkout')
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.wine-src-', dir=dest.parent.resolve()) as tmp:
        work = Path(tmp)
        src = export(repo, commit, work)
        apply(src, patches)
        abi = sorted((DARWIN / 'abi12').glob('*.patch'))
        if not abi:
            raise ValueError('missing Darwin shared page support')
        for patch in abi:
            git(src, 'apply', patch)
        BRIDGE['adapt'](src, (PREP['ROOT'] / BRIDGE['VOILE'].path).resolve(strict=True))
        shutil.rmtree(src / '.git')
        for msg in common('finish_wine_sources', BUILD_DIR=work, SRC=src, HOME=work, TMPDIR=work):
            print(msg)
        provenance = dict(wine=commit, modules=BRIDGE['DRIVERS'], moduleSource=BRIDGE['VOILE'].commit,
                          inputs={name: PREP['sha256'](HERE / name)
                                  for name in (*ADAPTERS, *BUS_HEADERS, *BRIDGE['DRIVER_HEADERS'])},
                          shared=[record(p) for p in patches],
                          platform=[record(p) for p in [*abi, *(DARWIN / n for n in BRIDGE['PATCHES'])]])
        (src / 'finewine-source.json').write_text(json.dumps(provenance, indent=2) + '\n')
        PREP['publish'](src, dest)
    print(f'Wine {commit}: {len(patches)} shared FineWine patches, {len(FILES) + len(WDM["EXCLUDE"])} file-scoped')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--source', type=Path, required=True, help='existing FineWine Wine checkout (read only)')
    parser.add_argument('--output', type=Path, required=True, help='new patched source export')
    args = parser.parse_args()
    try:
        prepare(args.source, args.output)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'shared-wine: {error}')
