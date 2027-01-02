#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Build only OUT/dxmt-native for a new Darwin FEX graphics stage. Offline, no install.

  python3 -IB scripts/fex-x64/build-dxmt-native.py --output NEW_DIR [--d3d12]

Use native Apple Silicon, Xcode with Metal, Ninja on PATH and the Meson
1.12.1 Python environment described by prepare-display.py --help. Supply
local Git checkouts (worktree edits ignored) and unpacked Homebrew prefixes
(defaults under build/fex-darwin/dxmt-reuse: source, llvm15 and zstd26):
  Zagrios/dxmt (Voile v26.3.0-29.beta2), misyltoad/mingw-directx-headers
  llvm@15 15.0.7 arm64_sonoma, zstd 1.6.0 arm64_tahoe (not macOS 27).
For --d3d12 supply the same llvm-mingw used by the Neptune build.
Only the verified headers and static archives are used, never bottle programs.

Local developer build, not a redistribution bundle. Retain DXMT LICENSE and
COPYING.LIB (LGPL-2.1+), corresponding sources and patches, LLVM/libunwind
(Apache-2.0 with LLVM exceptions), zstd (BSD-3-Clause), DirectX header and
DXVK notices when packaging.

Both native builds adapt FineWine DXMT patch 0022 for per-prefix Metal
pipeline archives. Check source staging and the archive budget without a GPU:
  python3 -IB tests/test-fex-x64-dxmt.py NativeDXMT.test_native_archive
Check native compilation, cache reuse and Metal tuning without Wine or a window:
  python3 -IB tests/dxmt/run-fex-shader-activity.py OUT/dxmt-native --archive [--d3d12]

In a separate new runtime stage use the file at
  graphics/dxmt-native.framework/Versions/A/dxmt-native
On an unlocked desktop, check D3D11 readback AND wsd presentation/detach:
  python3 -IB tests/runtime/fex-x64-smoke.py NEW_RUNTIME
  python3 -IB tests/runtime/fex-x64-cross.py NEW_RUNTIME
For 0010 compare a multi-patch quad HS/DS draw with single-patch draws,
including a partial last group. For 0011 read a DXBC RGB32 SRV starting
at element 2: check XYZ, GetDimensions and the first out-of-range load.
Present alone proves neither fix.
For D3D12 on Apple GPU family 10 or newer, run tests/runtime/d3d12-minmax.c:
require all nine static/heap checks, not just the final marker (DXIL can skip).
"""

import argparse
import os
from pathlib import Path
import platform
import re
import runpy
import shutil
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'prepare-display.py'))
git = PREP['git']
LOCAL = PREP['ROOT'] / 'dxmt-reuse'
DXMT = ('e72883437251eda589dffc15208b43637513227c', 'efaab74925594bf5b97c3d0f77d6356465cf8d53')
DIRECTX = ('9df86f2341616ef1888ae59919feaa6d4fad693d', '66fcb250507a2c45bd9a22f44795d0e4c7b613f5')
PATCHES = (
    '0010-airconv-tessellation-quad-workloads-fit-what-the-pipeline-declares.patch',
    '0011-d3d11-airconv-three-float-typed-buffer-views-read-three-floats.patch',
)
ARCHIVE_PATCH = HERE.parents[1] / 'patches/dxmt/0022-winemetal-per-prefix-mtl-binary-archive.patch'
ARCHIVE_ADAPTER = HERE / 'graphics-archive.py'
RECIPE_ADAPTER = HERE / 'shader-recipes.py'
NATIVE_PATCHES = HERE.parents[1] / 'patches/fex-darwin/dxmt'
D3D12 = NATIVE_PATCHES  # build.py also reads the D3D12 header adapter from this directory.
SHADER_IPC = HERE.parents[1] / 'runtime-extras/mac-host/FineWineShaderIPC.h'
D3D12_PATCHES = ('0001-native-d3d12-queue.patch', '0002-neptune-shared-textures.patch',
                 '0003-feature-levels.patch', '0004-gpu-timestamps.patch', '0005-d3d12-options9.patch',
                 '0006-d3d12-sampler-reduction.patch', '0009-d3d12-adapter-and-capability-queries.patch',
                 '0010-d3d12-format-support.patch', '0011-d3d12-dxil-packed-dot.patch')
D3D12_SHA = '3baae1bf3b464d7aa2d9fa49f2c6d9beb32593521ea247e7721d97af71adf045'
# Homebrew bottle SHA256 (before unpacking), then the exact subset used below:
# llvm/15 b767f1c1ae0719c1a8d1b5f7e7c7d9cead4eca26cab4b204c72800e824c06845
# zstd    406c93bb4ed7d09e857ba4d00e30fb72c2f6e7d610bd5e888a498b9269c957c4
LLVM_TREE = '1fd3c4bb19c0270bbedf9136f8fdbcce00ed92d7db8de224bab353d9b539d21e'
ZSTD_SHA = 'f7582e41e47d700ef2f6d2e0c371bf9b86e7fbc8fd8d82853d7b5dd3ae98906a'
TARGET = 'src/dxmt-native/libdxmt-native.dylib'
IDENTITY = '@rpath/dxmt-native.framework/dxmt-native'


def export(repo, pin, dest):
    # Local mirrors (including the original offline lab) need not have an origin.
    commit, tree = pin
    if (not (repo / '.git').exists() or (repo / '.git').is_symlink() or
            Path(git(repo, 'rev-parse', '--show-toplevel')) != repo or
            git(repo, 'rev-parse', '--verify', commit + '^{tree}') != tree):
        raise ValueError(f'expected pinned checkout {commit} at {repo}')
    dest.mkdir(exist_ok=True)
    archive = dest.with_suffix('.tar')
    git(repo, 'archive', '--format=tar', f'--output={archive}', commit)
    subprocess.run(['/usr/bin/bsdtar', '-xf', archive, '--no-same-owner', '--no-xattrs',
                    '--no-mac-metadata', '-C', dest], check=True)
    archive.unlink()


def patches(d3d12):
    yield from (HERE.parents[1] / 'patches/dxmt' / name for name in PATCHES)
    if d3d12:
        yield from (D3D12 / name for name in D3D12_PATCHES)
    yield NATIVE_PATCHES / '0007-shader-activity.patch'
    if d3d12:
        yield NATIVE_PATCHES / '0008-d3d12-shader-cache.patch'
    yield NATIVE_PATCHES / '0012-native-worker-qos.patch'
    if d3d12:
        yield NATIVE_PATCHES / '0013-d3d12-worker-qos.patch'
    yield ARCHIVE_PATCH


def stage_d3d12(src, mingw):
    # The native headers pinned by DXMT predate ID3D12Device5. Take one
    # checked WIDL header, not the Win32 headers or ABI of the cross SDK.
    include = src / 'include/native/directx'
    sdk = include / 'dxmt_mingw_d3d12.h'
    shutil.copyfile(mingw / 'x86_64-w64-mingw32/include/d3d12.h', sdk)
    if PREP['sha256'](sdk) != D3D12_SHA:
        raise ValueError('expected the pinned llvm-mingw D3D12 header')
    shutil.copyfile(D3D12 / 'd3d12.h', include / 'd3d12.h')


def sources(src, repo, headers, mingw=None):
    export(repo, DXMT, src)
    export(headers, DIRECTX, src / 'include/native/directx')
    if SHADER_IPC.is_symlink() or not SHADER_IPC.is_file():
        raise ValueError(f'expected regular shader IPC header: {SHADER_IPC}')
    ipc = src / 'include' / SHADER_IPC.name
    shutil.copyfile(SHADER_IPC, ipc)
    print(f"{PREP['sha256'](ipc)}  {ipc.name}", flush=True)
    git(src, 'init', '-q', '--template=')  # keep git apply out of the enclosing checkout
    lists = ['dxmt_native.exports']
    if mingw:
        lists.append('dxmt_native_d3d12.exports')
        stage_d3d12(src, mingw)
    exports = '\n'.join((src / 'src/dxmt-native' / name).read_text() for name in lists)
    for patch in patches(bool(mingw)):  # 0011 depends on 0010's cache version
        if patch.is_symlink() or not patch.is_file():
            raise ValueError(f'expected regular patch: {patch}')
        print(f"{PREP['sha256'](patch)}  {patch.name}", flush=True)
        if patch == ARCHIVE_PATCH:
            for adapter in (ARCHIVE_ADAPTER, RECIPE_ADAPTER):
                if adapter.is_symlink() or not adapter.is_file():
                    raise ValueError(f'expected regular DXMT adapter: {adapter}')
                print(f"{PREP['sha256'](adapter)}  {adapter.name}", flush=True)
            runpy.run_path(str(ARCHIVE_ADAPTER))['apply'](src, patch)
            runpy.run_path(str(RECIPE_ADAPTER))['apply'](src)
        else:
            git(src, 'apply', '--whitespace=error', patch)
    return re.findall(r'^_\w+', exports, re.M)


def libraries(work, llvm, zstd):
    # Isolate -lLLVM* from shared libraries and DXMT's automatic /opt/homebrew
    # zstd selection. Use the archive list of this exact airconv revision.
    prefix = work / 'llvm'
    for name in ('llvm', 'llvm-c'):
        shutil.copytree(llvm / 'include' / name, prefix / 'include' / name, symlinks=True)
    (prefix / 'lib').mkdir()
    meson = (work / 'dxmt/src/airconv/meson.build').read_text()
    for name in [*re.findall(r"'-l(LLVM\w+)'", meson), 'unwind']:
        archive = f'lib{name}.a'
        shutil.copyfile(llvm / 'lib' / archive, prefix / 'lib' / archive)
    if PREP['installed_tree'](prefix) != LLVM_TREE:
        raise ValueError('expected LLVM 15.0.7 arm64_sonoma headers and static libraries')
    lib = work / 'libzstd.a'
    shutil.copyfile(zstd / 'lib/libzstd.a', lib)
    if PREP['sha256'](lib) != ZSTD_SHA:
        raise ValueError('expected zstd 1.6.0 arm64_tahoe static archive')
    return prefix, [str(lib), str(prefix / 'lib/libunwind.a')]


def verify(binary, exports):
    runpy.run_path(str(HERE / 'verify-images.py'))['macho'](binary.read_bytes(), dylib=True)
    lines = subprocess.check_output(['/usr/bin/otool', '-L', binary], text=True).splitlines()[1:]
    names = [line.strip().partition(' (compatibility version')[0] for line in lines]
    if len(names) < 2 or names[0] != IDENTITY or not all(
            name.startswith(('/System/Library/', '/usr/lib/')) for name in names[1:]):
        raise ValueError(f'unexpected DXMT install name or dependencies: {names}')
    actual = subprocess.check_output(['/usr/bin/nm', '-gUj', binary], text=True).splitlines()
    if not exports or sorted(actual) != sorted(exports):
        raise ValueError('DXMT exports differ from pinned dxmt_native.exports')
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', binary], check=True)


def compile_native(args, work, llvm, link):
    ninja = shutil.which('ninja')
    if not ninja:
        raise ValueError('native Ninja required on PATH')
    ninja = Path(ninja).resolve()
    PREP['native'](ninja)
    PREP['native'](args.python)
    for name in ('tmp', 'home', 'bin'):
        (work / name).mkdir()
    (work / 'bin/ninja').symlink_to(ninja)
    env = dict(PATH=f'{work}/bin:/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(work / 'home'),
               TMPDIR=str(work / 'tmp'), CLANG_MODULE_CACHE_PATH=str(work / 'modules'),
               PYTHONDONTWRITEBYTECODE='1', GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='',
               MACOSX_DEPLOYMENT_TARGET='26.0', CC='/usr/bin/clang', CXX='/usr/bin/clang++', LC_ALL='C')
    if 'DEVELOPER_DIR' in os.environ:
        env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
    subprocess.run([args.python, '-IB', '-m', 'mesonbuild.mesonmain', 'setup', 'obj', 'dxmt',
                    '--buildtype=release', '--wrap-mode=nodownload', f'-Dnative_llvm_path={llvm}',
                    f'-Dcpp_link_args={link}', '-Denable_nvapi=false', '-Denable_nvngx=false',
                    '-Denable_tests=false', f'-Denable_d3d12={str(args.d3d12).lower()}'], env=env, cwd=work, check=True)
    subprocess.run([ninja, '-j', str(args.jobs), '-C', 'obj', TARGET], env=env, cwd=work, check=True)


def build(args, work):
    exports = sources(work / 'dxmt', args.source, args.directx, args.llvm_mingw if args.d3d12 else None)
    compile_native(args, work, *libraries(work, args.llvm, args.zstd))
    binary = work / 'result/dxmt-native'
    binary.parent.mkdir()
    shutil.copy(work / 'obj' / TARGET, binary)
    subprocess.run(['/usr/bin/install_name_tool', '-id', IDENTITY, binary], check=True)
    subprocess.run(['/usr/bin/codesign', '-s', '-', '-f', binary], check=True)
    verify(binary, exports)
    print(f"{PREP['sha256'](binary)}  dxmt-native ({len(exports)} exports)")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument('--output', type=Path, required=True, help='new directory, never an existing runtime')
    parser.add_argument('--source', type=Path, default=LOCAL / 'source', help=f'DXMT Git checkout: {DXMT[0]}')
    parser.add_argument('--directx', type=Path, help=f'DirectX headers Git checkout: {DIRECTX[0]}')
    parser.add_argument('--llvm', type=Path, default=LOCAL / 'llvm15', help='LLVM 15.0.7 prefix')
    parser.add_argument('--zstd', type=Path, default=LOCAL / 'zstd26', help='zstd 1.6.0 prefix')
    parser.add_argument('--python', type=Path, default=PREP['ROOT'] / 'pe-lab/py/bin/python3', help='native Meson Python')
    parser.add_argument('--d3d12', action='store_true', help='include the native D3D12 backend for Neptune')
    parser.add_argument('--llvm-mingw', type=Path, default=runpy.run_path(str(HERE / 'build-components.py'))['llvm_mingw']())
    parser.add_argument('--jobs', type=int, choices=(1, 2), default=2)
    args = parser.parse_args()
    out = args.output.parent.resolve() / args.output.name
    if os.path.lexists(out):
        parser.error(f'output already exists: {out}')
    if sys.platform != 'darwin' or platform.machine() != 'arm64':
        parser.error('native Apple Silicon required')
    args.source = args.source.resolve(strict=True)
    if args.directx is None:
        args.directx = args.source / 'include/native/directx'
        if args.source == LOCAL / 'source' and not (args.directx / '.git').exists():
            args.directx = LOCAL / 'native/include/native/directx'
    args.python = args.python.absolute()  # keep the venv symlink
    for path in (args.source, args.directx, args.llvm, args.zstd, args.llvm_mingw):
        if out.is_relative_to(path.resolve()):
            parser.error(f'output inside input: {path}')
    args.directx = args.directx.resolve(strict=True)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.dxmt-', dir=out.parent) as tmp:
        build(args, Path(tmp))
        PREP['publish'](Path(tmp) / 'result', out)
    print('Built', out / 'dxmt-native')


if __name__ == '__main__':
    try:
        os.umask(0o077)
        if os.getpriority(os.PRIO_PROCESS, 0) < 10:
            os.setpriority(os.PRIO_PROCESS, 0, 10)
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'build-dxmt-native: {error}')
