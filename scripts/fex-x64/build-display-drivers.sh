#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Optional native Apple Silicon build. Does not install or execute either ELF.
# Usage: build-display-drivers.sh --runtime STAGED_VOILE --output NEW_DIR
#        [--source VOILE_WINE] [--zig ARM64_ZIG] [--patch-dir DIR]...
# Patches are trusted, Wine-root-relative git diffs. Both the display driver
# and Neptune's WSD unixlib live in voile-wine, not in the Mesa DRM build.
set -euo pipefail
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export LC_ALL=C GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL=
[[ $(/usr/bin/uname -s) == Darwin && $(/usr/bin/uname -m) == arm64 && $(/usr/sbin/sysctl -in sysctl.proc_translated) != 1 ]] ||
    { echo 'build-display-drivers: native Apple Silicon macOS required' >&2; exit 1; }

exec /usr/bin/python3 -IB - "$0" "$@" <<'PY'
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile

SCRIPT = Path(sys.argv[1]).resolve()
LOCAL = SCRIPT.parents[2] / 'build/fex-darwin'
WINE = '35c9bb332fc299335d6cb3d551096b831c48848d'
ZIG = '0.16.0'
# Extracted zig executable from Zig's aarch64-macos-0.16.0 release, whose
# .tar.xz is pinned in Voile sources.json (b23d70deaa879b5c...50d401489).
ZIG_SHA = 'e6cd688d25664983833aae272f501d4bceeae304875b8f1741209d15fd13a4ec'
# Original ELF files from the signed v26.3.0-29.beta2 release. Link against
# an isolated copy of this exact set, never against local host libraries.
PINS = {
    'wineobelisk.so': '608c059b06f354ef5afe44460073d94f9a9ff5056b189d7c9b2c4ed3fa9120e6',
    'nptunix.so': 'e6f643144440fe9e399d428b6c62b8b8e8fa9f32035e2d3fc9e62dcbfa7c4c77',
    'ntdll.so': '07921602cc2d8959372cfa1e0d43c4429cf705ab654852329e7b7f56426abcab',
    'win32u.so': 'f302c459898f73f0574fa8cf0d71a468465fd4515a20ef292a23db1e3775544e',
    'libc.so.6': '9792e3cbb541c8f44c7acf5f14f4022ea62998ecc787d326bed4d8b6547dfd92',
}
DISPLAY = 'dlls/wineobelisk.drv'
NEPTUNE = 'dlls/nptunix'
SOURCES = {
    'wineobelisk.so': [f'{DISPLAY}/obelisk.c'],
    'nptunix.so': [f'{NEPTUNE}/{name}.c' for name in
                   ('npt_display_wsd', 'npt_unix', 'npt_unix_virtgpu_none', 'npt_unix_wsi_wsd')],
}
# nptunix resolves these with dlsym. The ELF symbol type alone cannot tell
# whether an edit changed the calling signature of one of those callbacks.
ABI_CHECKS = r'''
#include "obelisk.c"
_Static_assert(WINE_GDI_DRIVER_VERSION == 108 && sizeof(struct user_driver_funcs) == 1224, "win32u ABI");
_Static_assert(sizeof(struct obeliskdrv_app_icon_params) == 16, "icon ABI");
#define CHECK(fn, type) _Static_assert(__builtin_types_compatible_p(__typeof__(&obelisk_wsd_##fn), type), #fn " ABI")
CHECK(send, BOOL (*)(UINT, const void *, UINT, int));
CHECK(set_release_listener, void (*)(void (*)(UINT, UINT, UINT64)));
CHECK(set_presented_listener, void (*)(void (*)(UINT, UINT64, UINT64)));
CHECK(client_rect, BOOL (*)(UINT, int *, int *, UINT *, UINT *));
CHECK(set_external, void (*)(UINT, BOOL));
CHECK(get_display, BOOL (*)(UINT *, UINT *, UINT *));
CHECK(get_native_display, BOOL (*)(UINT *, UINT *));
CHECK(next_serial, UINT64 (*)(void));
'''


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(1024 * 1024):
            sha.update(chunk)
    return sha.hexdigest()


def snapshot(repo, dest, patch_dirs):
    git = ['/usr/bin/git', '-c', 'core.hooksPath=/dev/null']
    require((repo / '.git').exists(), f'no local Zagrios/voile-wine checkout: {repo}')
    # No checkout, index refresh, fetch or patch application in the source tree.
    with subprocess.Popen([*git, '-C', repo, 'archive', '--format=tar', WINE, 'include', DISPLAY, NEPTUNE],
                          stdout=subprocess.PIPE) as export:
        with export.stdout as pipe:
            subprocess.run(['/usr/bin/bsdtar', '-xf', '-', '--no-same-owner', '--no-mac-metadata',
                            '--no-xattrs', '--ignore-zeros', '-C', dest], stdin=pipe, check=True)
        require(export.wait() == 0, f'cannot export voile-wine {WINE}')
    if not patch_dirs:
        return
    # Stop git from discovering an enclosing FineWine worktree. Only implementation
    # files can change: keep public types, unix call enums and WSD protocol pinned.
    subprocess.run([*git, 'init', '-q', '--template=', dest], check=True)
    allowed = {p for group in SOURCES.values() for p in group}
    for directory in patch_dirs:
        patches = sorted(p for p in directory.iterdir() if p.suffix in ('.patch', '.diff'))
        require(patches, f'no .patch or .diff files in {directory}')
        for patch in patches:
            require(patch.is_file() and not patch.is_symlink(), f'not a regular patch: {patch}')
            diff = patch.read_bytes()
            cmd = [*git, '-C', dest, 'apply', '-p1']
            changes = subprocess.check_output([*cmd, '--numstat', '-z'], input=diff).split(b'\0')[:-1]
            require(changes and all(os.fsdecode(line.split(b'\t', 2)[-1]) in allowed for line in changes),
                    f'{patch}: only the five Unix C sources may be patched (paths relative to Wine)')
            require(not re.search(rb'^(?:old mode|new mode|new file mode|deleted file mode|rename (?:from|to)|copy (?:from|to)) ',
                                  diff, re.M), f'{patch}: no file moves or mode changes')
            print(f'Applying {patch}', flush=True)
            subprocess.run(cmd, input=diff, check=True)
            for name in allowed:
                require((dest / name).is_file() and not (dest / name).is_symlink(), f'unsafe patch target: {name}')


def elf(path):
    """Static audit of our Zig/LLD ELF64 output. No dlopen or guest tools."""
    data = path.read_bytes()
    require(data[:7] == b'\x7fELF\x02\x01\x01' and struct.unpack_from('<HH', data, 16) == (3, 62),
            f'{path}: expected little-endian x86-64 ET_DYN')
    phoff, shoff = struct.unpack_from('<QQ', data, 32)
    phsize, phnum, shsize, shnum, shstr = struct.unpack_from('<5H', data, 54)
    require((phsize, shsize) == (56, 64), 'invalid ELF tables')
    headers = [struct.unpack_from('<IIQQQQQQ', data, phoff + i * phsize) for i in range(phnum)]
    segments = [(kind, flags, align) for kind, flags, *_, align in headers]
    for kind, flags, offset, va, _, size, mem, align in headers:
        if kind == 1:  # PT_LOAD
            require(align == 16384 and (va - offset) % align == 0 and size <= mem
                    and offset + size <= len(data) and flags & 3 != 3, f'{path}: invalid 16 KiB LOAD segment')
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, shoff + i * shsize) for i in range(shnum)]

    def content(s):
        return b'' if s[1] == 8 else data[s[4]:s[4]+s[5]]  # SHT_NOBITS

    def string(buf, start):
        return buf[start:buf.index(b'\0', start)].decode()

    names = content(sections[shstr])
    table = {string(names, s[0]): s for s in sections}
    alloc = {name: (s[1:], content(s)) for name, s in table.items() if s[2] & 2}
    dynstr = content(table['.dynstr'])
    tags = list(struct.iter_unpack('<qQ', content(table['.dynamic'])))
    require(not any(t in (15, 22, 29) for t, _ in tags), f'{path}: RPATH, TEXTREL or RUNPATH')
    needed = [string(dynstr, v) for t, v in tags if t == 1]
    soname, = [string(dynstr, v) for t, v in tags if t == 14]
    require(soname == path.name, f'{path}: wrong SONAME')
    flags = [(t, v) for t, v in tags if t in (30, 0x6ffffffb)]

    # Interpret the version indexes instead of comparing their linker-local numbers.
    versions = {}
    need = content(table['.gnu.version_r'])
    pos = 0
    while pos < len(need):
        _, count, file, aux, step = struct.unpack_from('<HHIII', need, pos)
        cursor = pos + aux
        for _ in range(count):
            _, _, index, name, advance = struct.unpack_from('<IHHII', need, cursor)
            version = string(dynstr, name)
            require(string(dynstr, file) == 'libc.so.6' and version.startswith('GLIBC_')
                    and tuple(map(int, version[6:].split('.'))) <= (2, 36), f'unsupported version {version}')
            versions[index] = version
            cursor += advance
        if not step:
            break
        pos += step
    versym = content(table['.gnu.version'])
    exports, imports, funcs, arrays = {}, set(), {}, {}
    for section in ('.symtab', '.dynsym'):
        sym = table[section]
        strings = content(sections[sym[6]])
        for i, (key, info, vis, ndx, addr, size) in enumerate(struct.iter_unpack('<IBBHQQ', content(sym))):
            if not key:
                continue
            name = string(strings, key)
            if section == '.symtab':
                if ndx and info & 15 == 2:
                    funcs[addr] = name
                continue
            version, = struct.unpack_from('<H', versym, 2*i)
            if not ndx:
                imports.add((name, versions[version] if version > 1 else ''))
                continue
            exports[name] = (info, vis, version, size if info & 15 == 1 else None)
            if name.startswith('__wine_unix_call_'):
                arrays[name] = (addr, size)
    # Follow relative relocations to verify the actual ABI slot order, not just
    # the byte length of each exported pointer array.
    relocs = {offset: target for offset, kind, target in struct.iter_unpack('<QQq', content(table['.rela.dyn'])) if kind == 8}
    slots = {name: [funcs[relocs[addr + i]] for i in range(0, size, 8)] for name, (addr, size) in arrays.items()}
    require(slots, f'{path}: missing Unix dispatch table')
    return dict(segments=segments, needed=needed, flags=flags, exports=exports, slots=slots), imports, alloc


def compare(original, rebuilt, baseline):
    expected, old_imports, old_sections = elf(original)
    actual, imports, sections = elf(rebuilt)
    for key in expected:
        require(actual[key] == expected[key], f'{rebuilt.name}: {key} mismatch: {actual[key]} != {expected[key]}')
    changed = sorted(k for k in old_sections.keys() | sections.keys() if old_sections.get(k) != sections.get(k))
    if baseline:
        require(not changed and imports == old_imports, f'{rebuilt.name}: baseline drift in {changed}')
    elif imports != old_imports:
        print(f'{rebuilt.name}: imports added {sorted(imports-old_imports)}, removed {sorted(old_imports-imports)}')
    counts = [len(v) for v in actual['slots'].values()]
    print(f'{rebuilt.name}: {len(actual["exports"])} exports, slots {counts}, NEEDED {actual["needed"]}; '
          + (f'changed sections {changed}' if changed else f'all {len(sections)} allocated sections identical'))


def run(args):
    require(platform.machine() == 'arm64', 'native ARM64 Python required')
    out = args.output.absolute()
    require(not os.path.lexists(out), f'output already exists: {out}')
    runtime = args.runtime.resolve(strict=True)
    repo = args.source.resolve(strict=True)
    zig = args.zig.resolve(strict=True)
    patches = [p.resolve(strict=True) for p in args.patch_dir]
    for source in (runtime, repo, zig.parent, *patches):
        require(not out.resolve().is_relative_to(source), f'output inside input: {source}')
    require(digest(zig) == ZIG_SHA, 'expected official Zig 0.16.0 for macOS arm64')
    manifest = json.loads((runtime / 'licenses/voile/source.json').read_bytes())
    require(manifest.get('voile-wine') == WINE and manifest.get('version') == 'v26.3.0-29.beta2',
            'expected staged Voile v26.3.0-29.beta2 at Wine ' + WINE)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.display-', dir=out.parent) as tmp:
        work = Path(tmp).resolve()
        src, ref, result = work / 'wine', work / 'ref', work / 'result'
        for d in (src, ref, result, work / 'tmp', work / 'home'):
            d.mkdir()
        os.chdir(work)
        os.environ.update(HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'), XDG_CACHE_HOME=str(work / 'cache'),
                          ZIG_GLOBAL_CACHE_DIR=str(work / 'global'), ZIG_LOCAL_CACHE_DIR=str(work / 'local'),
                          GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_COUNT='0')
        for key in ('CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH', 'ZIG_LIB_DIR', 'CFLAGS', 'LDFLAGS', 'SDKROOT'):
            os.environ.pop(key, None)
        require(subprocess.check_output([zig, 'version'], text=True).strip() == ZIG, 'wrong Zig version')
        for name, sha in PINS.items():
            directory = 'sysroot/usr/lib/x86_64-linux-gnu' if name == 'libc.so.6' else 'opt/wine-devel/lib/wine/x86_64-unix'
            original = runtime / directory / name
            require(not original.is_symlink() and original.is_file() and original.resolve().is_relative_to(runtime),
                    f'invalid runtime input: {original}')
            shutil.copyfile(original, ref / name)
            require(digest(ref / name) == sha, f'wrong release binary: {name}')
        snapshot(repo, src, patches)
        # Only obelisk.c includes config.h; its Linux code needs GNU declarations.
        (src / 'include/config.h').write_text('#ifndef __WINE_CONFIG_H\n#define __WINE_CONFIG_H\n#define _GNU_SOURCE 1\n#endif\n')
        (work / 'abi-check.c').write_text(ABI_CHECKS)
        cc = [zig, 'cc', '-target', 'x86_64-linux-gnu.2.36']
        # Local protocol extensions (finewine-surface.h) live beside this script;
        # keep Voile's pinned headers and the original WSD protocol unchanged.
        cflags = ['-fPIC', '-O2', '-g0', '-fvisibility=hidden', '-fno-strict-aliasing', '-fno-stack-protector',
                  '-fno-sanitize=all', '-D__WINESRC__', '-DWINE_UNIX_LIB', '-I', src / 'include', '-I', SCRIPT.parent]
        # Serial single-TU invocations. -nostdlib keeps Zig from building CRTs;
        # explicitly resolve every symbol against the verified release DSOs.
        ldflags = ['-shared', '-nostdlib', '-Wl,-Bsymbolic', '-Wl,-z,max-page-size=16384',
                   '-Wl,-z,defs', '-Wl,-z,now', '-Wl,-z,relro', '-Wl,--as-needed']
        for name, sources in SOURCES.items():
            objects = []
            for path in sources:
                obj = work / (Path(path).stem + '.o')
                unit = work / 'abi-check.c' if name == 'wineobelisk.so' else src / path
                subprocess.run([*cc, *cflags, '-I', (src / path).parent, '-c', unit, '-o', obj], check=True)
                objects.append(obj)
            libs = [ref / 'ntdll.so', ref / 'win32u.so'] if name == 'wineobelisk.so' else []
            subprocess.run([*cc, *ldflags, '-Wl,-soname,' + name, '-o', result / name,
                            *objects, *libs, ref / 'libc.so.6'], check=True)
            compare(ref / name, result / name, not patches)
        out.mkdir(mode=0o700)  # Exclusive reservation, even if another build just finished.
        try:
            for name in SOURCES:
                os.link(result / name, out / name)
        except BaseException:
            shutil.rmtree(out)
            raise
        print('Built', out)


parser = argparse.ArgumentParser(prog=SCRIPT.name, description='Rebuild two Voile x64 Unix display DSOs, offline. Never installs them.')
parser.add_argument('--runtime', type=Path, required=True, help='directory staged by packages.py')
parser.add_argument('--source', type=Path, default=LOCAL / 'voile/wine', help='local voile-wine Git repository containing the pinned commit')
parser.add_argument('--zig', type=Path, default=LOCAL / 'tool/zig/zig', help='official macOS arm64 Zig 0.16.0 executable')
parser.add_argument('--patch-dir', action='append', type=Path, default=[], help='Wine-root-relative *.patch or *.diff, lexical order; repeatable')
parser.add_argument('--output', type=Path, required=True, help='new directory for only wineobelisk.so and nptunix.so')
try:
    run(parser.parse_args(sys.argv[2:]))
except (OSError, ValueError, KeyError, struct.error, subprocess.CalledProcessError) as error:
    sys.exit(f'{SCRIPT.name}: {error}')
PY
