# SPDX-License-Identifier: LGPL-2.1-or-later
"""Build only the native macOS arm64 Neptune render server from local inputs."""

import argparse
import os
from pathlib import Path
import platform
import runpy
import shutil
import subprocess
import sys


HERE = Path(__file__).resolve().parent
COMPONENTS = runpy.run_path(str(HERE / 'build-components.py'))
PREP = COMPONENTS['PREP']
NEPTUNE = COMPONENTS['NEPTUNE']._replace(inputs=('virglrenderer',))
require = COMPONENTS['require']
SERVER = 'virgl_render_server'
EPOXY = dict(url='https://download.gnome.org/sources/libepoxy/1.5/libepoxy-1.5.10.tar.xz', size=223528,
             sha256='072cda4b59dd098bba8c2363a6247299db1fa89411dc221c8b81b8ee8192e623')


def compile_server(work, python, epoxy, jobs):
    meson = [python, '-IB', '-m', 'mesonbuild.mesonmain']
    options = ['--wrap-mode=nodownload', '--buildtype=release', '-Dtests=false']
    ninja = [work / 'bin/ninja', '-j', str(jobs), '-C']
    # Virgl requires epoxy even without EGL and GLX. Keep its headers, library
    # and pkg-config metadata private and exclude host package search paths.
    prefix = work / 'prefix'
    os.environ.update(CC='/usr/bin/clang', OBJC='/usr/bin/clang', MACOSX_DEPLOYMENT_TARGET='26.0',
                      PKG_CONFIG_LIBDIR=str(prefix / 'lib/pkgconfig'))
    subprocess.run([*meson, 'setup', 'epoxy', epoxy, *options, '--prefix', prefix, '--libdir=lib',
                    '-Ddocs=false', '-Dglx=no', '-Degl=no', '-Dx11=false'], cwd=work, check=True)
    subprocess.run([*ninja, 'epoxy', 'install'], cwd=work, check=True)

    # The process worker uses Neptune from libvirgl.a. Drop unused dylib
    # links and stage the installed executable without build-tree rpaths.
    subprocess.run([*meson, 'setup', 'host', 'src/virglrenderer', *options, '--prefix=/usr', '--libexecdir=libexec',
                    '-Dneptune=true', '-Dvenus=false', '-Dvtest=false', '-Dcheck-gl-errors=false',
                    '-Drender-server-mode=process', '-Drender-server-worker=process',
                    '-Dc_link_args=-Wl,-dead_strip_dylibs'], cwd=work, check=True)
    subprocess.run([*ninja, 'host', f'server/{SERVER}'], cwd=work, check=True)
    subprocess.run([*meson, 'install', '-C', 'host', '--no-rebuild', '--destdir', work / 'stage'],
                   cwd=work, check=True)
    return work / 'stage/usr/libexec' / SERVER


def verify(binary):
    runpy.run_path(str(HERE / 'verify-images.py'))['check_file'](None, binary, 'fex')
    lines = subprocess.check_output(['/usr/bin/otool', '-L', binary], text=True).splitlines()[1:]
    deps = [line.strip().partition(' (compatibility version')[0] for line in lines]
    require(deps and all(name.startswith(('/System/Library/', '/usr/lib/')) and '..' not in Path(name).parts
                         for name in deps), f'unexpected {SERVER} dependencies: {deps}')
    print(f"{COMPONENTS['sha256'](binary)}  {SERVER}")


def build(args):
    python = args.venv / 'bin/python3'  # Keep the venv symlink.
    tools = {}
    for name in ('ninja', 'pkg-config'):
        path = shutil.which(name, path=f"{python.parent}:{os.environ.get('PATH', '')}")
        require(path, f'native {name} required on PATH')
        tools[name] = Path(path).absolute()
    with COMPONENTS['workspace'](args, (SERVER,), args.venv, args.epoxy) as work:
        for name, path in tools.items():
            (work / 'bin' / name).symlink_to(path)
        COMPONENTS['check_compilers'](work / 'bin', tools)
        COMPONENTS['arm64'](python)
        os.environ['PATH'] = f"{work}/bin:{python.parent}:{COMPONENTS['SYSTEM_PATH']}"
        subprocess.run([python, '-IB', '-c', 'import mesonbuild, yaml'], cwd=work, check=True)

        archive = work / 'libepoxy.tar.xz'
        with archive.open('xb') as private:
            runpy.run_path(str(HERE / 'packages.py'))['verified_copy'](EPOXY, args.epoxy, private)
        epoxy = PREP['extract'](archive, work)
        COMPONENTS['snapshot'](args, work / 'src')
        COMPONENTS['apply_patches'](work / 'src', args.patch_dir)
        binary = compile_server(work, python, epoxy, args.jobs)
        verify(binary)
        os.link(binary, work / 'result' / SERVER)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.set_defaults(target='render-server', pin=NEPTUNE)
    parser.add_argument('--source', type=Path, default=PREP['ROOT'] / NEPTUNE.path,
                        help=f'local Neptune checkout of {NEPTUNE.commit}')
    parser.add_argument('--venv', type=Path, default=PREP['ROOT'] / 'pe-lab/py', help='native Meson and PyYAML venv')
    parser.add_argument('--epoxy', type=Path, required=True, help='local libepoxy-1.5.10.tar.xz archive')
    parser.add_argument('--patch-dir', type=Path, action='append', default=[], help='trusted *.patch or *.diff files')
    parser.add_argument('--output', type=Path, required=True, help=f'new directory for {SERVER} only')
    parser.add_argument('--jobs', type=int, default=os.getenv('JOBS', '3'))
    args = parser.parse_args()
    require(args.jobs in (1, 2, 3), '--jobs / JOBS must be 1, 2 or 3')
    require(sys.platform == 'darwin' and platform.machine() == 'arm64', 'native Apple Silicon macOS required')
    args.output = args.output.parent.resolve() / args.output.name
    require(not os.path.lexists(args.output), f'output already exists: {args.output}')
    args.source = args.source.resolve(strict=True)
    args.venv = args.venv.resolve(strict=True)
    args.patch_dir = [p.resolve(strict=True) for p in args.patch_dir]
    # verified_copy opens the archive itself with O_NOFOLLOW.
    args.epoxy = args.epoxy.parent.resolve(strict=True) / args.epoxy.name
    print(f'{NEPTUNE.path} {NEPTUNE.commit} | {SERVER} | jobs {args.jobs}', flush=True)
    build(args)


if __name__ == '__main__':
    try:
        os.umask(0o077)
        if os.getpriority(os.PRIO_PROCESS, 0) < 10:
            os.setpriority(os.PRIO_PROCESS, 0, 10)
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'build-render-server: {error}')
