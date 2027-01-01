# SPDX-License-Identifier: LGPL-2.1-or-later
"""Shared native tool selection and offline, isolated Neptune PE builds."""

import argparse
from contextlib import contextmanager
import hashlib
import json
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
# Reuse the preparer's declarations and helpers without calling its CLI.
# -I deliberately excludes the caller's working directory from module lookup.
PREP = runpy.run_path(str(HERE / 'prepare-display.py'))
LOCAL = PREP['ROOT']
SOURCES = {pin.path: pin for pin in PREP['SOURCES']}
NEPTUNE = SOURCES['voile/neptune']
arm64 = PREP['native']
sha256 = PREP['sha256']
publish = PREP['publish']
GIT = ['/usr/bin/git', '-c', 'core.hooksPath=/dev/null', '-c', 'pack.threads=1']
SYSTEM_PATH = '/usr/bin:/bin:/usr/sbin:/sbin'


def require(ok, message):
    if not ok:
        raise ValueError(message)


@contextmanager
def workspace(args, outputs, *inputs):
    for path in (args.source, *args.patch_dir, *inputs):
        if path and args.output.is_relative_to(path):
            raise ValueError(f'output inside input: {path}')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=f'.{args.target}-', dir=args.output.parent) as tmp:
        work = Path(tmp)
        for sub in ('bin', 'src', 'home', 'tmp', 'result'):
            (work / sub).mkdir()
        # This is a single-target CLI process. Only explicit tool selections
        # survive; Git, Python and compiler overrides must not leak into builds.
        previous = os.environ.copy()
        os.environ.clear()
        os.environ.update(HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'), XDG_CACHE_HOME=str(work / 'cache'),
                          PATH=f'{work}/bin:{SYSTEM_PATH}', LC_ALL='C', TZ='UTC',
                          PYTHONDONTWRITEBYTECODE='1', PYTHONNOUSERSITE='1', PYTHONHASHSEED='0',
                          GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_COUNT='0',
                          GIT_OPTIONAL_LOCKS='0', GIT_NO_REPLACE_OBJECTS='1', GIT_NO_LAZY_FETCH='1',
                          GIT_ALLOW_PROTOCOL='', GIT_TERMINAL_PROMPT='0', GIT_CEILING_DIRECTORIES=str(work))
        try:
            yield work
        finally:
            os.environ.clear()
            os.environ.update(previous)
        # renamex_np(RENAME_EXCL) never replaces even an empty directory that
        # appeared while compiling. Never clean up a path owned by the caller.
        result = work / 'result'
        require(not result.is_symlink() and result.is_dir(), 'invalid output directory')
        files = list(result.iterdir())
        require({p.name for p in files} == set(outputs), 'unexpected build outputs')
        for path in files:
            require(not path.is_symlink() and path.is_file(), f'not a regular build output: {path}')
        publish(result, args.output)
        print('Built', args.output / files[0].name if len(files) == 1 else args.output)


def snapshot(args, src):
    # Read the pinned object, not HEAD, the index or local changes. Submodules
    # use a .git file. Explicit local mirrors need not use the same remote URL.
    repo, pin = args.source, args.pin
    git = [*GIT, '-C', repo]
    require((repo / '.git').exists() and not (repo / '.git').is_symlink() and
            Path(subprocess.check_output([*git, 'rev-parse', '--show-toplevel'], text=True).strip()) == repo,
            f'expected local Git checkout: {repo}')
    tree, epoch = subprocess.check_output([*git, 'show', '-s', '--format=%T:%ct', pin.commit],
                                          text=True).strip().split(':')
    require(tree == pin.tree and epoch.isdigit(), f'wrong tree for {pin.commit} in {repo}')
    os.environ['SOURCE_DATE_EPOCH'] = epoch
    with subprocess.Popen([*git, 'archive', '--format=tar', pin.commit, *pin.inputs], stdout=subprocess.PIPE) as archive:
        with archive.stdout as stream:
            subprocess.run(['/usr/bin/bsdtar', '-xf', '-', '--no-same-owner', '--no-mac-metadata',
                            '--no-xattrs', '--ignore-zeros', '-C', src], stdin=stream, check=True)
        require(archive.wait() == 0, f'cannot export {pin.commit} from {repo}')


def apply_patches(src, directories):
    applied = []
    if not directories:
        return applied
    # Never let git apply discover the enclosing FineWine checkout.
    subprocess.run([*GIT, 'init', '-q', '--template=', src], check=True)
    cmd = [*GIT, '-C', src, 'apply', '-p1']
    for directory in directories:
        patches = sorted(p for p in directory.iterdir() if p.suffix in ('.patch', '.diff'))
        require(patches, f'no .patch or .diff files in {directory}')
        for patch in patches:
            require(not patch.is_symlink() and patch.is_file(), f'not a regular patch: {patch}')
            diff = patch.read_bytes()
            digest = hashlib.sha256(diff).hexdigest()
            print(f'Applying {patch}  sha256={digest}', flush=True)
            subprocess.run(cmd, input=diff, check=True)
            applied.append(dict(name=patch.name, sha256=digest))
    return applied


def check_compilers(tools, binaries):
    for name in ('clang', 'clang++'):
        arm64(Path(subprocess.check_output(['/usr/bin/xcrun', '--find', name], text=True).strip()))
    for name in binaries:
        arm64(tools / name)


# Neptune: preserve the upstream .def lists before applying any patches.
DRIVER = Path('src/virtio/neptune')
DLLS = ('d3d11.dll', 'd3d12.dll', 'dxgi.dll')


def neptune_exports(definition):
    # Preserve aliased public names and the ordinals used by D3D12 imports.
    symbols = {}
    for line in definition.partition('EXPORTS')[2].splitlines():
        line = line.partition(';')[0].strip()
        if not line:
            continue
        match = re.fullmatch(r'(\w+)(?:\s*=\s*\w+)?(?:\s+@(\d+))?', line)
        if not match or match[1] in symbols:
            raise ValueError(f'bad Neptune export: {line}')
        symbols[match[1]] = int(match[2]) if match[2] else None
    require(symbols, 'empty Neptune export list')
    return symbols


def build_neptune(args):
    tools = args.llvm_mingw / 'bin'
    # Resolve the directory, not the Python symlink: it selects the venv.
    python = args.python or args.venv / 'bin/python3'
    python = python.parent.resolve(strict=True) / python.name
    pyroot = python.parent.parent if (python.parent.parent / 'pyvenv.cfg').exists() else python.parent
    ninja = shutil.which('ninja', path=f"{python.parent}:{os.environ.get('PATH', '')}")
    require(ninja, 'ninja not found in PATH')
    ninja = Path(ninja).absolute()
    outputs = (*DLLS, 'neptune-source.json') if args.receipt else DLLS
    with workspace(args, outputs, tools.parent, pyroot) as work:
        (work / 'bin/ninja').symlink_to(ninja)
        os.environ.update(PATH=f'{work}/bin:{python.parent}:{SYSTEM_PATH}',
                          CC_FOR_BUILD='/usr/bin/clang', CXX_FOR_BUILD='/usr/bin/clang++')
        check_compilers(tools, PREP['LLVM_BINS'])
        arm64(ninja)
        arm64(python)
        src = work / 'src'
        snapshot(args, src)
        exports = {}
        for dll in DLLS:
            definition = (src / 'mesa' / DRIVER / dll).with_suffix('.def')
            exports[dll] = neptune_exports(definition.read_text())
        patches = apply_patches(src, args.patch_dir)
        compile_neptune(work, tools, python, ninja, args.jobs)
        images = {}
        for dll in DLLS:
            built = work / 'client' / DRIVER / dll
            images[dll] = verify_neptune(tools, built, exports[dll])
            os.link(built, work / 'result' / dll)
        if args.receipt:
            # The digests printed by the export check, not a later scan of the install tree.
            with (work / 'result/neptune-source.json').open('x') as stream:
                json.dump(dict(commit=args.pin.commit, patches=patches, sha256=images), stream, indent=2)
                stream.write('\n')


def compile_neptune(work, tools, python, ninja, jobs):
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


def verify_neptune(tools, path, exports):
    info = subprocess.check_output([tools / 'llvm-readobj', '--file-headers', '--coff-exports', path], text=True)
    if not all(tag in info for tag in ('IMAGE_FILE_MACHINE_AMD64', 'IMAGE_FILE_DLL', 'Magic: 0x20B')):
        raise ValueError(f'not a PE32+ AMD64 DLL: {path}')
    if not re.search(r'TimeDateStamp: .*\(0x0\)', info):
        raise ValueError(f'nonzero COFF timestamp: {path}')
    entries = re.findall(r'^  Ordinal: (\d+)\n  Name: (.+)$', info, re.M)
    actual = {name: int(ordinal) for ordinal, name in entries}
    if (len(entries) != len(exports) or actual.keys() != exports.keys() or
            any(ordinal is not None and actual[name] != ordinal for name, ordinal in exports.items())):
        raise ValueError(f'{path}: exports differ from pinned .def')
    digest = sha256(path)
    print(f'{digest}  {path.name}  ({len(exports)} exports)')
    return digest


# Build tools common to the Wine and graphics targets. Never execute a
# Windows or ELF tool while compiling on Apple Silicon.
NATIVE = ('tools/makedep', 'tools/winebuild/winebuild', 'tools/winegcc/winegcc', 'tools/widl/widl', 'tools/wrc/wrc')


def llvm_mingw():
    default = LOCAL / PREP['LLVM'].path
    return Path(os.getenv('LLVM_MINGW') or (default if default.exists() else LOCAL.parent / 'llvm-mingw'))


def bison():
    root = LOCAL / 'nt-build-lab/bison'
    if not (root / 'bin/bison').exists():
        root = Path('/opt/homebrew/opt/bison')
    return Path(os.getenv('BISON_ROOT') or root) / 'bin/bison'


def arguments(argv):
    parser = argparse.ArgumentParser(prog='build-neptune.sh', description=__doc__, allow_abbrev=False)
    parser.set_defaults(target='neptune', pin=NEPTUNE)
    parser.add_argument('--receipt', action='store_true', help='include neptune-source.json for the runner packager')
    parser.add_argument('--output', type=Path, required=True, help='new directory for verified outputs only')
    parser.add_argument('--source', type=Path, default=LOCAL / NEPTUNE.path, help=f'local checkout of {NEPTUNE.commit}')
    parser.add_argument('--patch-dir', type=Path, action='append', default=[], help='trusted *.patch or *.diff files')
    parser.add_argument('--llvm-mingw', type=Path, default=llvm_mingw())
    parser.add_argument('--jobs', type=int, default=os.getenv('JOBS', '3'))
    env = parser.add_mutually_exclusive_group()
    env.add_argument('--venv', type=Path, default=LOCAL / 'pe-lab/py')
    env.add_argument('--python', type=Path, help='explicit arm64 Python instead of a venv directory')
    return parser.parse_args(argv)


def run(args):
    require(args.jobs in (1, 2, 3), '--jobs / JOBS must be 1, 2 or 3')
    if os.getpriority(os.PRIO_PROCESS, 0) < 10:
        os.setpriority(os.PRIO_PROCESS, 0, 10)
    args.output = args.output.parent.resolve() / args.output.name
    require(not os.path.lexists(args.output), f'output already exists: {args.output}')
    args.source = args.source.resolve(strict=True)
    args.patch_dir = [p.resolve(strict=True) for p in args.patch_dir]
    args.llvm_mingw = args.llvm_mingw.resolve(strict=True)
    print(f'{args.pin.path} {args.pin.commit} | llvm-mingw: {args.llvm_mingw} | jobs {args.jobs}', flush=True)
    build_neptune(args)


if __name__ == '__main__':
    try:
        require(sys.platform == 'darwin' and platform.machine() == 'arm64', 'native Apple Silicon macOS required')
        os.umask(0o077)
        run(arguments(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f'build-neptune.sh: {error}')
