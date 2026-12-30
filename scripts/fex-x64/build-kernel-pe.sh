#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Build only Wine's AMD64 PE ntoskrnl.exe. No install, guest execution or downloads.
# Usage: build-kernel-pe.sh --output NEW_DIR [--patch-dir WINE_PATCHES]... [--allow-export NAME]...
#        [--source WINE] [--llvm-mingw ROOT] [--bison EXE] [--wine-tools OBJDIR]
# By default the same Wine commit also builds all native tools from scratch.
# Preserve ordinals 1..1667. Append new @ entries at the END of ntoskrnl.exe.spec
# and list each new name once in that same order. No wildcard or implicit additions.
set -euo pipefail
[[ $(/usr/bin/uname -sm) == 'Darwin arm64' && $(/usr/sbin/sysctl -in sysctl.proc_translated) != 1 ]] ||
    { echo 'build-kernel-pe: native Apple Silicon macOS required' >&2; exit 1; }

exec /usr/bin/arch -arm64 /usr/bin/python3 -IB - "$0" "$@" <<'PY'
import argparse
import hashlib
from itertools import zip_longest
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

SCRIPT = Path(sys.argv[1]).resolve()
LOCAL = SCRIPT.parents[2] / 'build/fex-darwin'
LAB = LOCAL / 'nt-build-lab'
PIN = '35c9bb332fc299335d6cb3d551096b831c48848d'
TARGET = Path('dlls/ntoskrnl.exe/x86_64-windows/ntoskrnl.exe')
SPEC = Path('dlls/ntoskrnl.exe/ntoskrnl.exe.spec')
NATIVE = ('tools/makedep', 'tools/winebuild/winebuild', 'tools/winegcc/winegcc', 'tools/widl/widl', 'tools/wrc/wrc')
GIT = ['/usr/bin/git', '-c', 'core.hooksPath=/dev/null', '-c', 'pack.threads=1']
# Ordered "ordinal name\n" entries from the pinned Wine module, also checked
# against the packaged Voile x86_64-windows/ntoskrnl.exe. RVAs may change.
EXPORT_SHA256 = 'e7af661cd611c40521a9a27d89c183fc5696a23d3c66fbfc1caff5e24d444142'


def arm64(tool):
    if not os.access(tool, os.X_OK) or 'arm64' not in subprocess.check_output(
            ['/usr/bin/lipo', '-archs', tool], text=True).split():
        raise ValueError(f'need a native arm64 executable: {tool}')


def snapshot(repo, src, patch_dirs):
    if not (repo / '.git').exists():
        raise ValueError(f'expected local Wine Git checkout: {repo}')
    os.environ['SOURCE_DATE_EPOCH'] = subprocess.check_output(
        [*GIT, '-C', repo, 'show', '-s', '--format=%ct', PIN], text=True).strip()
    with subprocess.Popen([*GIT, '-C', repo, 'archive', '--format=tar', PIN], stdout=subprocess.PIPE) as archive:
        with archive.stdout as stream:
            subprocess.run(['/usr/bin/bsdtar', '-xf', '-', '--no-same-owner', '--no-mac-metadata',
                            '--no-xattrs', '--ignore-zeros', '-C', src], stdin=stream, check=True)
        if archive.wait():
            raise ValueError(f'cannot export Wine {PIN}')
    shutil.copyfile(src / SPEC, src.parent / SPEC.name)
    if not patch_dirs:
        return
    # Apply root-relative diffs only in the disposable tree, not an enclosing repo.
    subprocess.run([*GIT, 'init', '-q', '--template=', src], check=True)
    for directory in patch_dirs:
        patches = sorted(p for p in directory.iterdir() if p.suffix in ('.patch', '.diff'))
        if not patches:
            raise ValueError(f'no .patch or .diff files in {directory}')
        for patch in patches:
            if patch.is_symlink() or not patch.is_file():
                raise ValueError(f'not a regular patch: {patch}')
            data = patch.read_bytes()
            print(f'Applying {patch}  sha256={hashlib.sha256(data).hexdigest()}', flush=True)
            subprocess.run([*GIT, '-C', src, 'apply', '-p1'], input=data, check=True)


def spec_exports(winebuild, spec):
    # Let Wine itself filter by architecture and allocate the implicit @ slots.
    definition = subprocess.check_output([winebuild, '-b', 'x86_64-w64-mingw32', '--def', '--export', spec],
                                         cwd=spec.parent, text=True)
    rows = definition.split('\nEXPORTS\n', 1)[-1].splitlines()
    entries = []
    for row in rows:
        match = re.fullmatch(r'  ([^=\s]+)(?:=\S+)? @(\d+)(?: .*)?', row)
        if not match:
            raise ValueError(f'unrecognized winebuild export: {row}')
        name, ordinal = match.groups()
        entries.append((int(ordinal), name))
    return sorted(entries)


def check_slots(expected, actual, stage):
    for old, new in zip_longest(expected, actual):
        if old != new:
            raise ValueError(f'{stage}: export slot mismatch: expected {old}, got {new}')


def expected_exports(work, winebuild, allowed):
    original = spec_exports(winebuild, work / SPEC.name)
    table = ''.join(f'{ordinal} {name}\n' for ordinal, name in original).encode()
    if hashlib.sha256(table).hexdigest() != EXPORT_SHA256:
        raise ValueError(f'pristine Wine {PIN} export table does not match the pin')
    existing = {name for _, name in original}
    additions = list(enumerate(allowed, start=original[-1][0] + 1))
    for ordinal, name in additions:
        if name in existing:
            raise ValueError(f'already exported by pristine Wine: {name}')
        print(f'Expected new export @{ordinal} {name}', flush=True)
    expected = original + additions
    check_slots(expected, spec_exports(winebuild, work / 'src' / SPEC), 'Wine spec')
    return expected


def build(work, native, jobs, allowed):
    obj = work / 'obj'
    # Configure and run probes as native arm64. Only Wine's PE target is x64.
    configure = ['../src/configure', '--build=aarch64-apple-darwin', '--host=aarch64-apple-darwin',
                 '--enable-archs=x86_64', '--with-mingw=llvm-mingw', '--disable-tests',
                 'CC=/usr/bin/clang -arch arm64', 'CXX=/usr/bin/clang++ -arch arm64',
                 'OBJC=/usr/bin/clang -arch arm64', 'CFLAGS=-O2', 'x86_64_CFLAGS=-O2',
                 'x86_64_LDFLAGS=-Wl,--no-insert-timestamp,--threads=1']
    configure.extend('--without-' + feature for feature in (
        'x', 'freetype', 'gstreamer', 'gnutls', 'vulkan', 'gettext', 'sdl', 'opengl', 'pcap', 'cups',
        'usb', 'gphoto', 'sane', 'dbus', 'krb5', 'unwind', 'opencl', 'netapi', 'pcsclite'))
    if native:
        # Never invoke make in a supplied Wine object tree or reuse its PE objects.
        for name in NATIVE:
            arm64(native / name)
            dest = work / 'native' / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(native / name, dest)
        configure.append('--with-wine-tools=../native')
    subprocess.run(configure, cwd=obj, check=True)
    make = ['/usr/bin/make', f'-j{jobs}']
    if not native:
        subprocess.run([*make, *NATIVE], cwd=obj, check=True)
        for name in NATIVE:
            arm64(obj / name)
    winebuild = (work / 'native' if native else obj) / 'tools/winebuild/winebuild'
    expected = expected_exports(work, winebuild, allowed)
    subprocess.run([*make, TARGET], cwd=obj, check=True)
    verify(obj / TARGET, expected)
    return obj / TARGET


def verify(pe, expected):
    # Read the linked PE, not just its input .spec. Reject gaps, aliases and
    # unnamed slots as well as shifted names. Code addresses need not match.
    data = pe.read_bytes()
    nt, = struct.unpack_from('<I', data, 60)
    signature, machine, count, timestamp, _, _, size, flags = struct.unpack_from('<4sHHIIIHH', data, nt)
    opt = nt + 24
    if (not data.startswith(b'MZ') or not data.startswith(b'Wine builtin DLL\0', 64) or
            signature != b'PE\0\0' or machine != 0x8664 or flags & 0x2002 != 0x2002 or
            size < 120 or struct.unpack_from('<H', data, opt)[0] != 0x20b):
        raise ValueError(f'{pe}: expected Wine AMD64 PE32+ module')
    if timestamp:
        raise ValueError(f'{pe}: nonzero COFF timestamp')
    sections = [struct.unpack_from('<III', data, opt + size + 40*i + 12) for i in range(count)]

    def offset(rva, length):
        for start, raw_size, raw in sections:
            if start <= rva and rva + length <= start + raw_size and raw + raw_size <= len(data):
                return raw + rva - start
        raise ValueError(f'{pe}: invalid export RVA {rva:#x}')

    directory, = struct.unpack_from('<I', data, opt + 112)
    base, slots, names, functions, strings, indices = struct.unpack_from('<6I', data, offset(directory, 40) + 16)
    if (base, slots, names) != (1, len(expected), len(expected)):
        raise ValueError(f'{pe}: expected {len(expected)} named slots at @1; got {slots} slots, {names} names at @{base}')
    addresses = struct.unpack_from(f'<{slots}I', data, offset(functions, 4*slots))
    if 0 in addresses:
        raise ValueError(f'{pe}: empty export slot @{base + addresses.index(0)}')
    pointers = struct.unpack_from(f'<{names}I', data, offset(strings, 4*names))
    ordinals = struct.unpack_from(f'<{names}H', data, offset(indices, 2*names))
    exports = []
    for index, pointer in zip(ordinals, pointers):
        start = offset(pointer, 1)
        exports.append((base + index, data[start:data.index(b'\0', start)].decode('ascii')))
    check_slots(expected, sorted(exports), 'linked PE')
    print(f'{hashlib.sha256(data).hexdigest()}  {pe.name}  (AMD64, {len(exports)} exports)')


def run(args):
    if args.allow_export and not args.patch_dir:
        raise ValueError('--allow-export requires --patch-dir')
    if len(set(args.allow_export)) != len(args.allow_export) or any(
            not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', name) for name in args.allow_export):
        raise ValueError('--allow-export needs distinct, exact C names')
    if args.jobs not in (1, 2, 3):
        raise ValueError('--jobs / JOBS must be 1, 2 or 3')
    if os.getpriority(os.PRIO_PROCESS, 0) < 10:
        os.setpriority(os.PRIO_PROCESS, 0, 10)
    os.umask(0o077)
    out = args.output.parent.resolve() / args.output.name
    if os.path.lexists(out):
        raise ValueError(f'output already exists: {out}')
    repo = args.source.resolve(strict=True)
    tools = args.llvm_mingw.resolve(strict=True) / 'bin'
    bison = args.bison.resolve(strict=True)
    native = args.wine_tools.resolve(strict=True) if args.wine_tools else None
    patches = [p.resolve(strict=True) for p in args.patch_dir]
    for source in (repo, tools.parent, bison.parent, native, *patches):
        if source and out.is_relative_to(source):
            raise ValueError(f'output inside input: {source}')
    print(f'Wine {PIN} | llvm-mingw: {tools.parent} | native tools: {native or "from source"} | '
          f'nice {os.getpriority(os.PRIO_PROCESS, 0)} | jobs {args.jobs}', flush=True)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.kernel-pe-', dir=out.parent) as tmp:
        work = Path(tmp)
        for sub in ('home', 'tmp', 'src', 'obj', 'bin'):
            (work / sub).mkdir()
        (work / 'bin/bison').symlink_to(bison)
        os.environ.clear()
        os.environ.update(HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'), XDG_CACHE_HOME=str(work / 'cache'),
                          PATH=f'{work}/bin:/usr/bin:/bin:/usr/sbin:/sbin:{tools}', LC_ALL='C', TZ='UTC',
                          BISON_PKGDATADIR=str(bison.parent.parent / 'share/bison'), M4='/usr/bin/m4',
                          GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_OPTIONAL_LOCKS='0',
                          GIT_NO_REPLACE_OBJECTS='1', GIT_NO_LAZY_FETCH='1', GIT_ALLOW_PROTOCOL='',
                          GIT_CEILING_DIRECTORIES=str(work))
        arm64(bison)
        for name in ('clang', 'clang++'):
            arm64(subprocess.check_output(['/usr/bin/xcrun', '--find', name], text=True).strip())
        for name in ('clang', 'ld.lld', 'llvm-ar', 'llvm-dlltool', 'llvm-nm', 'llvm-strip'):
            arm64(tools / name)
        # llvm-mingw ships shell wrappers for the triplet drivers; check the
        # underlying compiler/linker above, and any binary drivers directly.
        for name in ('clang', 'gcc', 'as', 'ld'):
            driver = tools / ('x86_64-w64-mingw32-' + name)
            with driver.open('rb') as stream:
                if stream.read(2) != b'#!':
                    arm64(driver)
        snapshot(repo, work / 'src', patches)
        pe = build(work, native, args.jobs, args.allow_export)
        out.mkdir(mode=0o700)  # Exclusive, including concurrent builds for the same output.
        try:
            os.link(pe, out / pe.name)
        except BaseException:
            out.rmdir()
            raise
        print('Built', out / pe.name)


toolchain = LOCAL / 'pe-lab/llvm-mingw'
if not toolchain.exists():
    toolchain = LOCAL.parent / 'llvm-mingw'
bison = LAB / 'bison/bin/bison'
if not bison.exists():
    bison = Path('/opt/homebrew/opt/bison/bin/bison')
parser = argparse.ArgumentParser(prog=SCRIPT.name, description='Offline native arm64 build of Wine AMD64 ntoskrnl.exe.')
parser.add_argument('--output', type=Path, required=True, help='new directory for ntoskrnl.exe only')
parser.add_argument('--source', type=Path, default=LOCAL / 'voile/wine', help=f'local Wine checkout containing {PIN}')
parser.add_argument('--patch-dir', type=Path, action='append', default=[],
                    help='trusted Wine-root *.patch or *.diff files in lexical order, repeatable; keep export ABI')
parser.add_argument('--allow-export', metavar='NAME', action='append', default=[],
                    help='require exactly this appended export, repeat in ordinal order (@1668 onward); patches only')
parser.add_argument('--llvm-mingw', type=Path, default=os.getenv('LLVM_MINGW') or toolchain,
                    help='LLVM_MINGW root (default: pe-lab/llvm-mingw or build/llvm-mingw)')
parser.add_argument('--bison', type=Path, default=bison,
                    help='arm64 Bison >=3 executable with ../share/bison (default: nt-build-lab/bison/bin/bison or Homebrew)')
parser.add_argument('--wine-tools', type=Path, help='optional matching arm64 Wine object directory containing tools/')
parser.add_argument('--jobs', type=int, metavar='{1,2,3}', default=os.getenv('JOBS', '3'), help='make jobs (JOBS or 3)')
try:
    run(parser.parse_args(sys.argv[2:]))
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit(f'{SCRIPT.name}: {error}')
PY
