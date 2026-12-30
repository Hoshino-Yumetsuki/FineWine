#!/usr/bin/python3 -IB
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Apply FineWine FEX 0008 and 0019 to a disposable Darwin FEX export, never a checkout."""

import argparse
import hashlib
import os
from pathlib import Path
import stat
import sys
import tempfile
from textwrap import indent


REPO = Path(__file__).resolve().parents[2]
# Not 0004: EmitSuspendInterruptCheck only checks the suspend doorbell on
# Wow64/Arm64ec. Darwin uses HostTypeEnum::Unknown and the runner has no gdbserver.
# 0019 fixes the decoded length (including for SMC validation). Darwin still
# computes the guest fetch fault address independently in FirstUnfetchable.
PATCHES = {
    '0008': '49aa397d4f61aa96a728dd19eed9f6b8cef3db9500f5a5ff58e8357e86e3d9be',
    '0019': '180aa1a7044493afecd64f00dfea47ba19bb3337fd66309de06d6c0a86f4f3aa',
}
# Unmodified git archive of Zagrios/FEX ea5cd565957966dd12e8404cd955861b459e332f.
INTERFACE = 'FEXCore/Source/Interface/'
INPUTS = {
    INTERFACE + 'Config/Config.json.in': '79f3a4eceb353b52e1c7c5507a3258422ed103c2a1fd4b9c4038236a7da47d42',
    INTERFACE + 'Core/LookupCache.h': 'da0f8e451f89480df1f17f9f03b48dcd2d671e9c432aee222d02e8a72606153a',
    INTERFACE + 'Core/LookupCache.cpp': '2743960d6d2f45d9eb3514ccee45ffbf25c496f35102076af47a4d246a56e462',
    INTERFACE + 'Core/Frontend.cpp': 'de4075ca2abf7e6481513612d17697f5de2e36c64be417e6e0206aa8eda26155',
}


def checked_text(path, digest):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or path.resolve(strict=True) != path:
        raise ValueError(f'expected a regular file without symlinks or hard links: {path}')
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f'unexpected contents (wrong revision or already patched): {path}')
    return data.decode('utf-8')


def snapshot_root(path):
    if path.is_symlink() or '..' in path.parts:
        raise ValueError('expected a plain snapshot directory')
    root = path.resolve(strict=True)
    if root.is_relative_to(REPO) or any(os.path.lexists(p / '.git') for p in (root, *root.parents)):
        raise ValueError('refusing to patch a checkout')
    # build-host.sh uses /tmp, which is itself a symlink on macOS.
    temps = (Path('/tmp').resolve(), Path(tempfile.gettempdir()).resolve())
    if not root.is_dir() or not any(t.parent != t and t in root.parents for t in temps):
        raise ValueError('expected an independent export in a temporary directory')
    return root


def fragment(text, start, stop):
    pos = text.index(start)
    return text[pos:text.index(stop, pos)]


def adapt_invalidation(source, patched):
    # Keep the Darwin traversal verbatim apart from the map parameter. Both
    # representations invalidate under the original shared write lock.
    drop = source.index('    const auto Drop =', source.index('  bool InvalidateCacheRange('))
    scan = source.index('    if (Last - First < CachedCodePages.size())', drop)
    end = source.index('    return ret;', scan)
    traversal = indent(source[scan:end].replace('CachedCodePages', 'Pages'), '  ')

    # Take the signed address reconstruction and the *independent* far-page
    # pass from 0008. A range may contain only far records, with no map hit.
    decode = fragment(patched, '        const uint64_t PageBase =', '      }\n      bool ret = upper')
    far = fragment(patched, '      // Blocks too far', '    auto lower = CachedCodePages.')
    far = far.replace('FirstPage', 'First').replace('LastPage', 'Last')
    return source[:drop] + f'''    const auto VisitPages = [&](auto& Pages, auto Drop) {{
{traversal}    }};
    if (CompactBlockRecords()) {{
      VisitPages(CompactCodePages, [&](auto it) {{
{decode}        ret = true;
      }});
{far}{source[drop:scan]}    VisitPages(CachedCodePages, Drop);
''' + source[end:]


def adapt(files, number, patch):
    # The pinned unified diff has only context, additions and deletions. Match
    # whole hunks once (no fuzz), with two Darwin-specific exceptions in 0008.
    for section in patch.split('--- a/')[1:]:
        header, *hunks = section.split('@@ -')
        name = header.splitlines()[0]
        source = files[name]
        for hunk in hunks:
            lines = hunk.splitlines(keepends=True)[1:]
            old = ''.join(line[1:] for line in lines if not line.startswith('+'))
            new = ''.join(line[1:] for line in lines if not line.startswith('-'))
            if number == '0008' and 'CompactCodePages.lower_bound(' in new:
                source = adapt_invalidation(source, new)
                continue
            if number == '0008' and 'void RecordCompact(' in new:
                # Darwin uses unordered_dense, not the ordered map in 0008.
                # Drop the old allocator's size estimates, keep RecordCompact unchanged.
                old = old.replace('fextl::map<', 'fextl::robin_map<')
                new = new.replace('fextl::map<', 'fextl::robin_map<')
                new = new[:new.index('  // The hash set')] + new[new.index('  // Here a page'):]
            if source.count(old) != 1:
                raise ValueError(f'expected one match for {number} in {name}: {hunk.splitlines()[0]}')
            source = source.replace(old, new, 1)
        files[name] = source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('snapshot', type=Path, metavar='FEX_SNAPSHOT_PATH')
    root = snapshot_root(parser.parse_args().snapshot)
    files = {name: checked_text(root / name, digest) for name, digest in INPUTS.items()}
    for number, digest in PATCHES.items():
        patches = list((REPO / 'patches/fex').glob(f'{number}-*.patch'))
        if len(patches) != 1:
            raise ValueError(f'expected exactly one patches/fex/{number}-*.patch')
        adapt(files, number, checked_text(patches[0], digest))

    # Finish all validation and staging before replacing any input. Keep the
    # originals until the last rename succeeds, including on an interrupted run.
    with tempfile.TemporaryDirectory(dir=root, prefix='.cache-patch-') as tmp:
        staged = []
        for name, text in files.items():
            target = root / name
            new = Path(tmp) / target.name
            new.write_bytes(text.encode('utf-8'))
            new.chmod(stat.S_IMODE(target.stat().st_mode))
            staged.append((target, new, Path(tmp) / ('original-' + target.name)))
        try:
            for target, new, backup in staged:
                os.link(target, backup, follow_symlinks=False)
                new.replace(target)
        except BaseException:
            for target, _, backup in reversed(staged):
                if backup.exists():
                    backup.replace(target)
            raise
    print('Applied FineWine 0008 (COMPACTBLOCKRECORDS, core default off) and 0019 (partial decode length) to Darwin FEX')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, RuntimeError) as exc:
        sys.exit(f'apply-finewine-cache: {exc}')
