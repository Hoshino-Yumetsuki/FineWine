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
git = PREP['git']

# This is a selection, not an application order. The native build owns the
# order. Never auto-apply a new patch solely because `git apply` accepts it:
# e.g. the ARM64EC/Apple, MSync, WoW64 and graphics ABIs are not this target's.
PORTABLE = {
    'loader, files and processes': '0006 0013 0123 0127 0141 0163 0164 0166 0234 0240 0268',
    'heap, synchronization and timers': '0016 0053 0058 0062 0161 0174 0179 0185 0222 0236',
    'network and credentials': '0021 0063 0064 0075 0119',
    'text, controls and applications': '0015 0029 0065 0066 0122 0129 0162 0191 0223',
    'graphics, audio and media': '0067 0068 0073 0074 0078 0079 0082 0083 0090 0121 0124 0274',
    'device and service interfaces': '0069 0241 0256',
    'diagnostics': '0093 0251 0275 0276',
}
# 0053 supplies context to 0161, but its WoW64-only branch cannot run here.
# Only the LFH prerequisite and PE-side synchronization belong in this ABI.
# Do not import the rest of 0058 or the Mach-only Unix parts of 0161/0174.
FILES = {'0058': 'dlls/ntdll/heap.c', '0161': 'dlls/ntdll/sync.c', '0174': 'dlls/ntdll/sync.c'}
NSI = PATCHES / 'ARM/stage1-macos/0014-nsi-wait-for-cancelled-change-notifications.patch'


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
    patches = [Path(p) for p in queue]
    selected = [p for p in patches if p == NSI or (p.parent == RUNTIME and p.name[:4] in ids)]
    if (len(selected) != len(ids) + 1 or NSI not in selected or
            {p.name[:4] for p in selected if p.parent == RUNTIME} != set(ids)):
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


def apply(src, patches):
    for p in patches:
        number = p.name[:4]
        selected = FILES.get(number)
        args = []
        if selected:
            if f'+++ b/{selected}\n' not in p.read_text():
                raise ValueError(f'missing {selected} in {p.name}')
            args = ['--include=' + selected]
        if p.parent == RUNTIME and number in WDM['SERIES']:
            name, body = WDM['read_patch'](RUNTIME, number)
            if name != p.name:
                raise ValueError(f'unexpected driver patch: {name}')
            p = src.parent / name
            p.write_text(body)
        git(src, 'apply', *args, p)


def record(patch):
    result = dict(path=str(patch.relative_to(PATCHES)), sha256=PREP['sha256'](patch))
    if patch.parent == RUNTIME and patch.name[:4] in FILES:
        result['only'] = FILES[patch.name[:4]]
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
                          shared=[record(p) for p in patches],
                          platform=[record(p) for p in [*abi, *(DARWIN / n for n in BRIDGE['PATCHES'])]])
        (src / 'finewine-source.json').write_text(json.dumps(provenance, indent=2) + '\n')
        PREP['publish'](src, dest)
    print(f'Wine {commit}: {len(patches)} shared FineWine patches, {len(FILES)} file-scoped')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--source', type=Path, required=True, help='existing FineWine Wine checkout (read only)')
    parser.add_argument('--output', type=Path, required=True, help='new patched source export')
    args = parser.parse_args()
    try:
        prepare(args.source, args.output)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'shared-wine: {error}')
