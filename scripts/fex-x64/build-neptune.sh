#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offline, native Apple Silicon rebuild of Neptune's two x64 Wine/WSD DLLs.
# Usage: build-neptune.sh --output NEW_DIR [--patch-dir patches/fex-darwin/neptune]...
#        [--source NEPTUNE] [--llvm-mingw TOOLCHAIN] [--venv VENV] [--jobs 1..3]
# Only the two verified DLLs are published. Scratch space is beside NEW_DIR.
# Tested with llvm-mingw UCRT (Clang/LLD 23.1.7), Ninja 1.13.2 and a local
# build/fex-darwin/pe-lab/py venv: Python 3.12, meson==1.12.1, Mako==1.4.3,
# MarkupSafe==3.0.4, packaging==26.4, PyYAML==6.0.5. No installs or downloads.
set -euo pipefail
[[ $(/usr/bin/uname -sm) == 'Darwin arm64' && $(/usr/sbin/sysctl -in sysctl.proc_translated) != 1 ]] ||
    { echo 'build-neptune: native Apple Silicon macOS required' >&2; exit 1; }

exec /usr/bin/arch -arm64 /usr/bin/python3 -IB - "$0" "$@" <<'PY'
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

SCRIPT = Path(sys.argv[1]).resolve()
LOCAL = SCRIPT.parents[2] / 'build/fex-darwin'
LAB = LOCAL / 'pe-lab'
PIN = '17da695fa814c14e78874fb47b1497ab1a9a43d1'
GIT = ['/usr/bin/git', '-c', 'core.hooksPath=/dev/null']
DRIVER = Path('src/virtio/neptune')
DLLS = ('d3d11.dll', 'dxgi.dll')


def check_arm64(tool):
    if not os.access(tool, os.X_OK) or 'arm64' not in subprocess.check_output(
            ['/usr/bin/lipo', '-archs', tool], text=True).split():
        raise ValueError(f'need a native arm64 executable: {tool}')


def snapshot(repo, src, patch_dirs):
    # Read the exact commit, never the checkout or its index. The scratch repo
    # stops git apply from discovering the enclosing FineWine working tree.
    if not (repo / '.git').exists():
        raise ValueError(f'expected a local Neptune Git checkout: {repo}')
    os.environ['SOURCE_DATE_EPOCH'] = subprocess.check_output(
        [*GIT, '-C', repo, 'show', '-s', '--format=%ct', PIN], text=True).strip()
    with subprocess.Popen([*GIT, '-C', repo, 'archive', '--format=tar', PIN, 'mesa'],
                          stdout=subprocess.PIPE) as archive:
        with archive.stdout as stream:
            subprocess.run(['/usr/bin/bsdtar', '-xf', '-', '--no-same-owner', '--no-mac-metadata',
                            '--no-xattrs', '--ignore-zeros', '-C', src], stdin=stream, check=True)
        if archive.wait():
            raise ValueError(f'cannot export Neptune {PIN} from {repo}')
    exports = {}
    for dll in DLLS:
        definition = (src / 'mesa' / DRIVER / dll).with_suffix('.def')
        exports[dll] = definition.read_text().partition('EXPORTS')[2].split()
    if patch_dirs:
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
    return exports


def build(work, tools, python, ninja, jobs):
    for name in ('clang', 'clang++', 'ld.lld', 'llvm-ar', 'llvm-strip', 'x86_64-w64-mingw32-windres', 'llvm-readobj'):
        check_arm64(tools / name)
    for name in ('clang', 'clang++'):
        check_arm64(subprocess.check_output(['/usr/bin/xcrun', '--find', name], text=True).strip())
    check_arm64(ninja)
    check_arm64(python)
    subprocess.run([python, '-c', 'import mesonbuild, mako, yaml, packaging'], cwd=work, check=True)
    # Invoke the native compiler directly, with the target used by llvm-mingw's
    # x86_64-w64-mingw32-clang wrappers. Never run cross-built sanity checks.
    cross = work / 'cross.txt'
    cross.write_text(f"""[binaries]
c = ['/usr/bin/arch', '-arm64', '{tools}/clang', '--target=x86_64-w64-mingw32']
cpp = ['/usr/bin/arch', '-arm64', '{tools}/clang++', '--target=x86_64-w64-mingw32']
ar = '{tools}/llvm-ar'
strip = '{tools}/llvm-strip'
windres = '{tools}/x86_64-w64-mingw32-windres'
pkg-config = 'false'
[host_machine]
system = 'windows'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
[properties]
needs_exe_wrapper = true
[built-in options]
c_link_args = ['-Wl,--no-insert-timestamp,--threads=1']
cpp_link_args = ['-Wl,--no-insert-timestamp,--threads=1']
""")
    subprocess.run([python, '-m', 'mesonbuild.mesonmain', 'setup', 'client', 'src/mesa', '--cross-file', cross,
                    '-Dbuildtype=release', '-Db_lto=false', '-Dexpat=disabled', '-Dgallium-drivers=',
                    '-Dglx=disabled', '-Dneptune=true', '-Dnpt_wine=true', '-Dnpt_wsi=wsd', '-Dopengl=false',
                    '-Dplatforms=', '-Dvulkan-drivers=', '-Dwrap_mode=nodownload', '-Dxmlconfig=disabled',
                    '-Dzlib=disabled', '-Dzstd=disabled'], cwd=work, check=True)
    subprocess.run([ninja, '-j', str(jobs), '-C', 'client', *(DRIVER / dll for dll in DLLS)], cwd=work, check=True)


def verify(tools, path, exports):
    info = subprocess.check_output([tools / 'llvm-readobj', '--file-headers', '--coff-exports', path], text=True)
    if not all(tag in info for tag in ('IMAGE_FILE_MACHINE_AMD64', 'IMAGE_FILE_DLL', 'Magic: 0x20B')):
        raise ValueError(f'not a PE32+ AMD64 DLL: {path}')
    if not re.search(r'TimeDateStamp: .*\(0x0\)', info):
        raise ValueError(f'nonzero COFF timestamp: {path}')
    if re.findall(r'^  Name: (.+)$', info, re.M) != exports:
        raise ValueError(f'{path}: exports differ from pinned .def')
    print(f'{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}  ({len(exports)} exports)')


def run(args):
    if args.jobs not in (1, 2, 3):
        raise ValueError('--jobs / JOBS must be 1, 2 or 3')
    if os.getpriority(os.PRIO_PROCESS, 0) < 10:
        os.setpriority(os.PRIO_PROCESS, 0, 10)
    os.umask(0o077)
    out = args.output.parent.resolve() / args.output.name
    if os.path.lexists(out):
        raise ValueError(f'output already exists: {out}')
    repo = args.source.resolve(strict=True)
    patches = [p.resolve(strict=True) for p in args.patch_dir]
    tools = args.llvm_mingw.resolve(strict=True) / 'bin'
    # Resolve the directory, not the Python symlink: it selects the venv.
    python = args.python or args.venv / 'bin/python3'
    python = python.parent.resolve(strict=True) / python.name
    pyroot = python.parent.parent if (python.parent.parent / 'pyvenv.cfg').exists() else python.parent
    for source in (repo, tools.parent, pyroot, *patches):
        if out.is_relative_to(source):
            raise ValueError(f'output inside input: {source}')
    ninja = shutil.which('ninja', path=f"{python.parent}:{os.environ['PATH']}")
    if not ninja:
        raise ValueError('ninja not found in PATH')
    ninja = Path(ninja).absolute()
    print(f'Neptune {PIN} | llvm-mingw: {tools.parent} | '
          f'nice {os.getpriority(os.PRIO_PROCESS, 0)} | jobs {args.jobs}', flush=True)
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.neptune-', dir=out.parent) as tmp:
        work = Path(tmp)
        for sub in ('src', 'bin', 'tmp', 'home'):
            (work / sub).mkdir()
        (work / 'bin/ninja').symlink_to(ninja)
        os.environ.clear()
        os.environ.update(HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'), LC_ALL='C',
                          XDG_CACHE_HOME=str(work / 'cache'),
                          PATH=f"{work}/bin:{python.parent}:/usr/bin:/bin:/usr/sbin:/sbin",
                          PYTHONDONTWRITEBYTECODE='1', PYTHONNOUSERSITE='1', PYTHONHASHSEED='0',
                          CC_FOR_BUILD='/usr/bin/clang', CXX_FOR_BUILD='/usr/bin/clang++',
                          GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_OPTIONAL_LOCKS='0',
                          GIT_NO_REPLACE_OBJECTS='1', GIT_NO_LAZY_FETCH='1', GIT_ALLOW_PROTOCOL='')
        exports = snapshot(repo, work / 'src', patches)
        build(work, tools, python, ninja, args.jobs)
        built = work / 'client' / DRIVER
        for dll in DLLS:
            verify(tools, built / dll, exports[dll])
        out.mkdir(mode=0o700)  # Exclusive even if another build finished first.
        try:
            for dll in DLLS:
                os.link(built / dll, out / dll)
        except BaseException:
            shutil.rmtree(out)
            raise
        print('Built', out)


toolchain = LAB / 'llvm-mingw'
if not toolchain.exists():
    toolchain = LOCAL.parent / 'llvm-mingw'
parser = argparse.ArgumentParser(
    prog=SCRIPT.name,
    description='Build AMD64 d3d11.dll and dxgi.dll from a pinned local Neptune snapshot. No install or execution.')
parser.add_argument('--output', type=Path, required=True, help='new directory for only d3d11.dll and dxgi.dll')
parser.add_argument('--source', type=Path, default=LOCAL / 'voile/neptune', help='local Neptune Git checkout')
parser.add_argument('--patch-dir', type=Path, action='append', default=[],
                    help='trusted Neptune-root *.patch / *.diff files, lexical order; repeatable')
parser.add_argument('--llvm-mingw', type=Path, default=os.getenv('LLVM_MINGW') or toolchain,
                    help='native UCRT toolchain (default: LLVM_MINGW, pe-lab/llvm-mingw or build/llvm-mingw)')
env = parser.add_mutually_exclusive_group()
env.add_argument('--venv', type=Path, default=LAB / 'py',
                 help='local arm64 Python venv with Meson, Mako, PyYAML and packaging (default: pe-lab/py)')
env.add_argument('--python', type=Path, help='explicit arm64 Python interpreter instead of a venv directory')
parser.add_argument('--jobs', type=int, metavar='{1,2,3}', default=os.getenv('JOBS', '3'),
                    help='Ninja jobs (default: JOBS or 3)')
try:
    run(parser.parse_args(sys.argv[2:]))
except (OSError, ValueError, subprocess.CalledProcessError) as error:
    sys.exit(f'{SCRIPT.name}: {error}')
PY
