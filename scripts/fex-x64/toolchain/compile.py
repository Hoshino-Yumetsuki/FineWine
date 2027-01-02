# SPDX-License-Identifier: LGPL-2.1-or-later
"""Cross-compile a trusted, patched Wine 12 source export into a new Linux DESTDIR.

Offline; never installs into a runtime or executes guest code. LLVM_MINGW and
BISON_ROOT use the shared component defaults. ZIG is an executable, HOST_FREETYPE
is the native FreeType prefix (default: /opt/homebrew/opt/freetype). HOST_MSGFMT
selects native GNU msgfmt (default: /opt/homebrew/opt/gettext/bin/msgfmt).
"""

import argparse
import os
from pathlib import Path
import platform
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
TESTS = REPO / 'tests/runtime'
BUILD = runpy.run_path(str(HERE.parent / 'build-components.py'))
PREP = BUILD['PREP']
IMAGES = runpy.run_path(str(HERE.parent / 'verify-images.py'))
require = BUILD['require']
LOCAL = BUILD['LOCAL']
PREFIX = IMAGES['WINE']
LIBDIR = Path('usr/lib/x86_64-linux-gnu')
GSTREAMER = ('gstvideo-1.0', 'gstaudio-1.0', 'gsttag-1.0', 'gstreamer-1.0', 'gobject-2.0', 'glib-2.0')
HEADERS = ('freetype2/ft2build.h', 'gnutls/gnutls.h', 'glib-2.0/glib.h', 'gstreamer-1.0/gst/gst.h',
           'gstreamer-1.0/gst/video/video.h', 'gstreamer-1.0/gst/audio/audio.h', 'gstreamer-1.0/gst/tag/tag.h')
HOST_TOOLS = (*BUILD['NATIVE'], 'tools/install', 'tools/make_xftmpl', 'tools/wmc/wmc',
              'tools/winegcc/winecpp', 'tools/winegcc/wineg++', 'tools/sfnt2fon/sfnt2fon')
BINUTILS = ('ar', 'ranlib', 'nm', 'objdump', 'readelf', 'strip', 'objcopy')
MAKE = ('/usr/bin/make', '-j3')


def arguments(argv):
    parser = argparse.ArgumentParser(prog='compile-wine.sh', description=__doc__, allow_abbrev=False)
    parser.add_argument('--source', type=Path, required=True, help='patched, unconfigured Wine 12 source directory')
    parser.add_argument('--runtime', type=Path, required=True, help='prepared runtime containing sysroot/usr/lib')
    parser.add_argument('--dev', type=Path, required=True, help='extracted Debian development headers under usr/')
    parser.add_argument('--output', type=Path, required=True, help=f'new staging root; installs below OUTPUT/{PREFIX}')
    parser.add_argument('--wow64', action='store_true', help='include i386 Windows modules, not a second Unix loader')
    parser.add_argument('--driver-fixtures', action='store_true',
                        help='build notification, work-item and token fixtures; set WDF_SRC to the pinned Microsoft WDF '
                             'checkout to also build OUTPUT/driver-fixtures/kmdf')
    args = parser.parse_args(argv)
    wdf = os.getenv('WDF_SRC') if args.driver_fixtures else None
    args.wdf_src = Path(wdf) if wdf else None
    args.llvm = BUILD['llvm_mingw']()
    args.bison = BUILD['bison']()
    args.zig = Path(os.getenv('ZIG') or LOCAL / PREP['ZIG'].path / 'zig')
    args.freetype = Path(os.getenv('HOST_FREETYPE') or '/opt/homebrew/opt/freetype')
    args.msgfmt = Path(os.getenv('HOST_MSGFMT') or '/opt/homebrew/opt/gettext/bin/msgfmt')
    return args


def inputs(args):
    args.output = args.output.parent.resolve() / args.output.name
    require(not os.path.lexists(args.output), f'output already exists: {args.output}')
    for key in ('source', 'runtime', 'dev', 'llvm', 'zig', 'bison', 'freetype', 'msgfmt'):
        setattr(args, key, getattr(args, key).resolve(strict=True))
    for root in (args.source, args.runtime, args.dev, args.llvm, args.zig.parent, args.bison.parent.parent,
                 args.freetype, args.msgfmt.parent):
        require(not args.output.is_relative_to(root), f'output inside input: {root}')
    if args.wdf_src is not None:
        # Resolve relative to the caller, not the temporary Linux build directory.
        dot = args.wdf_src / '.git'
        require(args.wdf_src.is_dir() and not args.wdf_src.is_symlink() and not dot.is_symlink()
                and (dot.is_dir() or dot.is_file()), 'WDF_SRC must be a local Git checkout')
        args.wdf_src = args.wdf_src.resolve(strict=True)
        require(not args.output.is_relative_to(args.wdf_src), f'output inside input: WDF_SRC {args.wdf_src}')
        # Fail before compiling Wine. The KMDF builder rechecks the pin and archives the headers.
        head = PREP['git'](args.wdf_src, 'rev-parse', '--verify', 'HEAD')
        require(f'KMDF_WDF_COMMIT={head}' in (REPO / 'finewine-sources.lock').read_text().splitlines(),
                'WDF_SRC is not at KMDF_WDF_COMMIT')
    if os.getenv('WINEPREFIX'):
        prefix = Path(os.environ['WINEPREFIX']).resolve()
        require(not args.output.is_relative_to(prefix), f'output inside Wine prefix: {prefix}')
    for parent in args.output.parents:
        require(not (parent / 'drive_c').is_dir() and not (parent / 'dosdevices').is_dir(),
                f'output inside Wine prefix: {parent}')
    for name in ('Makefile', 'include/config.h'):
        require(not os.path.lexists(args.source / name), f'configured source contains {name}')
    require((args.source / 'VERSION').read_text().strip() == 'Wine version 12.0-rc1', 'expected Wine 12.0-rc1')
    configure = args.source / 'configure'
    require(configure.is_file() and os.access(configure, os.X_OK), 'missing executable source/configure')


def tools(args):
    # The preparer authenticates complete trees, including the llvm-mingw driver
    # shell wrappers. Never fetch into the user's checkout from a compile step.
    require(args.zig.name == 'zig', 'ZIG must point to the zig executable')
    for path, pin in ((args.zig.parent, PREP['ZIG']), (args.llvm, PREP['LLVM'])):
        print(PREP['check_tool'](path, pin, PREP['archive_path'](path, pin)), flush=True)
    BUILD['check_compilers'](args.llvm / 'bin', ['llvm-' + name for name in (*BINUTILS, 'dlltool')])
    PREP['native'](args.bison)
    PREP['native'](args.msgfmt)
    require((args.bison.parent.parent / 'share/bison/skeletons').is_dir(), 'missing Bison skeletons')
    require((args.freetype / 'include/freetype2/ft2build.h').is_file(), 'missing host FreeType headers')
    subprocess.run(['/usr/bin/lipo', '-verify_arch', 'arm64', args.freetype / 'lib/libfreetype.dylib'], check=True)


def dependencies(work, runtime, dev):
    # Keep paths embedded in Makefile relative and space-free. Never use the
    # unversioned library links that may happen to exist in a developer's dev/.
    for name in HEADERS:
        file = dev / 'usr/include' / name
        require(file.is_file() and file.resolve().is_relative_to(dev), f'invalid Debian header: {file}')
    glib = dev / LIBDIR / 'glib-2.0/include/glibconfig.h'
    require(glib.is_file() and glib.resolve().is_relative_to(dev), f'invalid Debian header: {glib}')
    (work / 'headers').symlink_to(dev / 'usr/include')
    (work / 'glib-headers').symlink_to(glib.parent)
    libs = work / 'lib'
    libs.mkdir()
    root = runtime / 'sysroot'
    for name in ('libgcc_s.so.1', 'libfreetype.so.6', 'libgnutls.so.30', *(f'lib{n}.so.0' for n in GSTREAMER)):
        lib = (root / LIBDIR / name).resolve(strict=True)
        require(lib.is_relative_to(root) and lib.is_file(), f'invalid sysroot library: {lib}')
        IMAGES['elf'](lib.read_bytes())
        (libs / name.rsplit('.', 1)[0]).symlink_to(lib)


def snapshot(source, dest):
    def exclude(directory, names):
        for name in names:
            if name != '.git' and (Path(directory) / name).is_symlink():
                raise ValueError(f'unexpected symlink in Wine source: {directory}/{name}')
        return {'.git'}
    # The caller already applied patches. A git archive would lose those changes.
    shutil.copytree(source, dest, ignore=exclude)


def build_driver_fixtures(work, env, wdf_src):
    # These scripts consume the same private source snapshot and Linux import
    # libraries. Their C: overlays are siblings of opt/, never Wine install inputs.
    src, linux = work / 'src', work / 'linux'
    fixtures = work / 'stage/driver-fixtures'
    fixtures.mkdir()
    for script, folder, *options in [('fex-x64-notify-build.sh', 'notify'),
                                     ('driver-work-item-build.sh', 'work-items'),
                                     ('driver-work-item-build.sh', 'token', '--token')]:
        subprocess.run([TESTS / script, *options, src, linux, fixtures / folder], cwd=work, env=env, check=True)
    if wdf_src is not None:
        # Building wdfldr.sys itself does not produce its import library.
        subprocess.run([*MAKE, 'dlls/wdfldr.sys/x86_64-windows/libwdfldr.a'], cwd=linux, env=env, check=True)
        subprocess.run([TESTS / 'fex-x64-kmdf-build.sh', src, linux, fixtures / 'kmdf'],
                       cwd=work, env=dict(env, WDF_SRC=str(wdf_src)), check=True)


def compile_wine(work, args):
    host, linux = work / 'host', work / 'linux'
    for sub in ('bin', 'host', 'linux', 'tmp', 'home', 'stage'):
        (work / sub).mkdir()
    (work / 'bin/bison').symlink_to(args.bison)
    (work / 'host-ft').symlink_to(args.freetype)
    env = dict(PATH=f"{work}/bin:{BUILD['SYSTEM_PATH']}", HOME=str(work / 'home'), TMPDIR=str(work / 'tmp'),
               XDG_CACHE_HOME=str(work / 'cache'), CLANG_MODULE_CACHE_PATH=str(work / 'modules'),
               BISON_PKGDATADIR=str(args.bison.parent.parent / 'share/bison'), M4='/usr/bin/m4',
               LC_ALL='C', TZ='UTC', SOURCE_DATE_EPOCH='1796414302', GIT_CEILING_DIRECTORIES=str(work),
               GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_ALLOW_PROTOCOL='', GIT_NO_LAZY_FETCH='1')
    common = ['../src/configure', '--build=aarch64-apple-darwin', '--disable-tests', '--with-freetype']
    common.extend('--without-' + dep for dep in (
        'x', 'wayland', 'fontconfig', 'vulkan', 'opengl', 'opencl', 'pulse', 'alsa', 'cups', 'sdl', 'dbus',
        'udev', 'usb', 'v4l2', 'gphoto', 'sane', 'pcap', 'krb5', 'oss', 'capi', 'netapi', 'pcsclite', 'inotify'))
    # sfnt2fon runs on the Mac to generate .fon files for the target install.
    subprocess.run([*common, '--host=aarch64-apple-darwin', '--enable-archs=none', '--without-mingw',
                    '--without-gettext', '--without-gnutls', '--without-gstreamer', 'CC=/usr/bin/clang -arch arm64',
                    'CXX=/usr/bin/clang++ -arch arm64', 'OBJC=/usr/bin/clang -arch arm64', 'CFLAGS=-O2',
                    'FREETYPE_CFLAGS=-I../host-ft/include/freetype2', 'FREETYPE_LIBS=-L../host-ft/lib -lfreetype'],
                   cwd=host, env=env, check=True)
    require('#define SONAME_LIBFREETYPE ' in (host / 'include/config.h').read_text(), 'host FreeType not enabled')
    # wrc and wmc resolve code pages relative to their own binary, not the
    # target tree. Build the host NLS links before compiling translated resources.
    subprocess.run([*MAKE, *HOST_TOOLS, 'nls/all'], cwd=host, env=env, check=True)
    for tool in HOST_TOOLS:
        PREP['native'](host / tool)

    (work / 'bin/msgfmt').symlink_to(args.msgfmt)
    for name in ('gcc', 'g++', 'cpp', 'ld', *BINUTILS):
        (work / 'bin' / f'x86_64-linux-gnu-{name}').symlink_to(HERE / 'cross')
    env.update(PATH=f"{env['PATH']}:{args.llvm}/bin", LLVM_MINGW=str(args.llvm), ZIG=str(args.zig),
               LIBGCC_S=str(work / 'lib/libgcc_s.so'), ZIG_GLOBAL_CACHE_DIR=str(work / 'zig-cache'),
               ZIG_LOCAL_CACHE_DIR=str(work / 'zig-local'))
    libs = ' '.join('-l' + name for name in GSTREAMER)
    archs = ('i386', 'x86_64') if args.wow64 else ('x86_64',)
    pe_flags = [f'{arch}_{flag}' for arch in archs
                for flag in ('CFLAGS=-O2', 'LDFLAGS=-Wl,--no-insert-timestamp,--threads=1')]
    subprocess.run([*common, '--host=x86_64-linux-gnu', '--with-wine-tools=../host', f'--prefix=/{PREFIX}',
                    '--enable-win64', '--enable-archs=' + ','.join(archs), '--with-mingw=llvm-mingw', '--with-gnutls',
                    '--with-gstreamer', '--with-gettext', 'CC=x86_64-linux-gnu-gcc', 'CXX=x86_64-linux-gnu-g++',
                    'CFLAGS=-O2', 'CXXFLAGS=-O2', *pe_flags,
                    'LDFLAGS=-Wl,-z,max-page-size=16384', 'FREETYPE_CFLAGS=-I../headers/freetype2',
                    'FREETYPE_LIBS=-L../lib -lfreetype -Wl,--allow-shlib-undefined', 'GNUTLS_CFLAGS=-I../headers',
                    'GNUTLS_LIBS=-L../lib -lgnutls -Wl,--allow-shlib-undefined',
                    'GSTREAMER_CFLAGS=-I../headers/gstreamer-1.0 -I../headers/glib-2.0 -I../glib-headers',
                    f'GSTREAMER_LIBS=-L../lib {libs} -Wl,--allow-shlib-undefined'], cwd=linux, env=env, check=True)
    config = (linux / 'include/config.h').read_text()
    for feature, soname in [('FREETYPE', 'libfreetype.so.6'), ('GNUTLS', 'libgnutls.so.30')]:
        require(f'#define SONAME_LIB{feature} "{soname}"' in config, f'Linux {feature} not enabled')
    require('ac_cv_func_gst_pad_new=yes' in (linux / 'config.log').read_text(), 'GStreamer check failed')
    # Locale IDs alone do not localize Wine's dialogs or system messages.
    # A missing or incompatible msgfmt must not silently yield English-only PEs.
    rules = (linux / 'Makefile').read_text()
    require('\nMSGFMT = msgfmt\n' in rules and '--po-dir=po' in rules, 'Wine translations not enabled')
    subprocess.run([*MAKE, 'all'], cwd=linux, env=env, check=True)
    # Wine emits unquoted $(DESTDIR) into shell recipes. Stay relative even
    # when the caller's staging parent contains spaces.
    subprocess.run([*MAKE, 'install-lib', 'DESTDIR=../stage'], cwd=linux, env=env, check=True)
    if args.driver_fixtures:
        build_driver_fixtures(work, env, args.wdf_src)


def finish(stage, *, wow64=False):
    wine = stage / PREFIX
    unix = wine / 'lib/wine' / IMAGES['UNIX']
    windows = wine / 'lib/wine' / IMAGES['WINDOWS']
    for path in (wine, wine / 'bin', unix, windows, wine / 'share/wine/wine.inf'):
        require(path.resolve(strict=True) == path, f'unexpected link: {path}')
    require((wine / 'share/wine/wine.inf').is_file(), 'missing wine.inf')
    require(any(p.is_file() for p in (wine / 'share/wine/fonts').glob('*.fon')), 'missing generated Wine fonts')
    # install-lib also makes shortcuts such as bin/wineboot -> wine. The
    # runner allows only the main launcher alias, not alternate entry points.
    for path in (wine / 'bin').iterdir():
        if path.is_symlink() and os.readlink(path) == 'wine':
            path.unlink()
    launcher = wine / 'bin/wine'
    require(launcher.is_file() and not launcher.is_symlink(), 'expected a real bin/wine front end')
    for program in (unix / 'wine', unix / 'wine-preloader', wine / 'bin/wineserver'):
        require(not program.is_symlink() and program.is_file() and os.access(program, os.X_OK),
                f'expected regular executable: {program}')
    launcher.unlink()
    target = f"../lib/wine/{IMAGES['UNIX']}/wine"
    launcher.symlink_to(target)
    root = os.open(wine, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with IMAGES['directory'](root, f"lib/wine/{IMAGES['UNIX']}") as folder:
            IMAGES['scan'](folder, IMAGES['UNIX'], {'wine', 'wine-preloader', 'ntdll.so', 'win32u.so', 'winegstreamer.so'})
            with IMAGES['directory'](root, 'bin') as tools:
                IMAGES['scan'](tools, 'wine', {'wine', 'wineserver'}, aliases={'wine': (target, folder)})
        with IMAGES['directory'](root, 'lib/wine') as lib:
            IMAGES['scan_windows'](lib, wow64, extra={'winegstreamer.dll'})
    finally:
        os.close(root)
    for path in stage.rglob('*'):
        require(not path.is_symlink() or path == launcher, f'unexpected staged link: {path}')


def run(args):
    inputs(args)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.compile-wine-', dir=args.output.parent) as tmp:
        work = Path(tmp)
        dependencies(work, args.runtime, args.dev)
        tools(args)
        snapshot(args.source, work / 'src')
        compile_wine(work, args)
        finish(work / 'stage', wow64=args.wow64)
        PREP['publish'](work / 'stage', args.output)
    print('Built', args.output / PREFIX)
    if args.driver_fixtures:
        print('Built', args.output / 'driver-fixtures')


if __name__ == '__main__':
    try:
        require(sys.platform == 'darwin' and platform.machine() == 'arm64', 'native Apple Silicon macOS required')
        if os.getpriority(os.PRIO_PROCESS, 0) < 10:
            os.setpriority(os.PRIO_PROCESS, 0, 10)
        os.umask(0o077)
        run(arguments(sys.argv[1:]))
    except (OSError, ValueError, KeyError, struct.error, subprocess.CalledProcessError) as error:
        sys.exit(f'compile-wine.sh: {error}')
