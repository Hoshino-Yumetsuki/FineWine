#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Stage the pinned Voile Linux userland and native DXMT graphics only.

The pin comes from Voile's Ed25519-verified release feed. The cache holds the
original archive; no release program, installer or package script is executed.
"""

import argparse
import hashlib
import json
import lzma
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import unicodedata


LOCK = Path(__file__).with_name('packages.lock.json')
VERSION = 'v26.3.0-29.beta2'
ROOT = f'voile-{VERSION}'
ARCHIVE = ROOT + '.tar.xz'
URL = f'https://github.com/Zagrios/Voile/releases/download/{VERSION}/{ARCHIVE}'
CHUNK = 1024 * 1024
WINE = 'opt/wine-devel'
UNIX = 'lib/wine/x86_64-unix'
PE = 'lib/wine/x86_64-windows'
LICENSES = 'licenses/voile'
SOURCE = LICENSES + '/source.json'
WINE_LINKS = {
    f'{WINE}/bin/wine': f'../{UNIX}/wine',
    f'{WINE}/{UNIX}/wine-preloader': 'wine64-preloader',
    f'{WINE}/{UNIX}/wine64': 'wine',
}
FRAMEWORK = 'graphics/dxmt-native.framework'
GRAPHICS_LINKS = {
    f'{FRAMEWORK}/Versions/Current': 'A',
    f'{FRAMEWORK}/dxmt-native': 'Versions/Current/dxmt-native',
}
LINKS = {**WINE_LINKS, **GRAPHICS_LINKS}
GRAPHICS = {
    'graphics/bin/virgl_test_server', 'graphics/libexec/virgl_render_server',
    'graphics/lib/libepoxy.0.dylib', 'graphics/lib/libvirglrenderer.1.dylib',
    f'{FRAMEWORK}/Versions/A/dxmt-native', *GRAPHICS_LINKS,
}
WINDOWS = {'windows/d3d11.dll', 'windows/dxgi.dll'}
NOTICES = {'wine.txt', 'dxmt.txt', 'dxmt-COPYING.LIB.txt', 'llvm.txt', 'freetype.txt',
           'gnutls.txt', 'glib.txt', 'gmp.txt', 'nettle.txt', 'pcre2.txt', 'proxy-libintl.txt'}
REQUIRED = {
    *WINDOWS, *GRAPHICS, *WINE_LINKS, SOURCE, f'{LICENSES}/wine.txt', f'{LICENSES}/linux/lock.json',
    'sysroot/usr/bin/dash', 'sysroot/usr/lib/x86_64-linux-gnu/libc.so.6',
    f'{WINE}/bin/wineserver', f'{WINE}/share/wine/wine.inf',
    *(f'{WINE}/{UNIX}/{name}' for name in ('wine', 'wine64-preloader', 'ntdll.so', 'wineobelisk.so', 'nptunix.so')),
    *(f'{WINE}/{PE}/{name}' for name in ('ntdll.dll', 'kernel32.dll', 'wineboot.exe', 'wineobelisk.drv', 'nptunix.dll')),
}


def load_lock(path=LOCK):
    pin = json.loads(path.read_text(encoding='utf-8'))
    if (not isinstance(pin, dict) or pin.get('format') != 1 or pin.get('version') != VERSION
            or pin.get('url') != URL or type(pin.get('size')) is not int or pin['size'] <= 0
            or not isinstance(pin.get('sha256'), str) or not re.fullmatch('[0-9a-f]{64}', pin['sha256'])):
        raise ValueError('invalid Voile release pin')
    return pin


def verified_copy(pin, source, private):
    # No cache path is re-opened after verification. In particular a concurrent
    # cache replacement cannot change the archive supplied to the tar reader.
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as src:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size != pin['size']:
            raise ValueError(f'{source}: expected a regular file of {pin["size"]} bytes')
        digest = hashlib.sha256()
        while chunk := src.read(CHUNK):
            if private.tell() + len(chunk) > pin['size']:
                raise ValueError(f'{source}: size changed during verification')
            private.write(chunk)
            digest.update(chunk)
        if private.tell() != pin['size'] or digest.hexdigest() != pin['sha256']:
            raise ValueError(f'{source}: size or SHA256 mismatch')
    private.seek(0)


def fetch(pin, cache, private):
    cached = cache / ARCHIVE
    if os.path.lexists(cached):
        verified_copy(pin, cached, private)
        return
    print(f'Downloading {ARCHIVE}', flush=True)
    with tempfile.TemporaryDirectory(prefix='.fetch-', dir=cache) as scratch:
        partial = Path(scratch) / 'download.part'
        subprocess.run(['/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
                        '--retry', '3', '--connect-timeout', '20', '--max-time', '900',
                        '--max-filesize', str(pin['size']), '-o', partial, pin['url']], check=True)
        verified_copy(pin, partial, private)
        try:
            os.link(partial, cached)  # Atomic publication without replacing another build's file.
        except FileExistsError:
            pass  # Our own private snapshot is already verified.


# The Debian root includes another Wine (including i386), launch shims and
# graphics demos. Keep runtime data and libraries, not its alternate engines.
ROOT_TOOLS = frozenset('''
    sh dash env ld.so cat echo printf test [ true false pwd ls id groups uname
    basename dirname readlink realpath stat head tail cut tr sort uniq wc expr
    cp mv rm mkdir rmdir ln chmod touch mktemp sleep date timeout getconf getent
    locale iconv fc-list fc-match fc-cache fc-query fc-scan
'''.split())
ROOT_DATA = {'X11', 'alsa', 'ca-certificates', 'fontconfig', 'fonts', 'glib-2.0',
             'gst-plugins-base', 'gstreamer-1.0', 'iso-codes', 'locale',
             'libmysofa', 'libthai', 'mime', 'xml'}
ROOT_ETC = {'passwd', 'group', 'hosts', 'resolv.conf', 'nsswitch.conf', 'gai.conf',
            'ld.so.conf', 'ld.so.conf.d', 'fonts', 'ca-certificates', 'ssl', 'gss', 'pulse'}
ROOT_ENTRIES = {'bin', 'lib', 'lib64', 'sbin', 'usr/sbin', 'dev', 'proc', 'sys', 'home', 'opt', 'tmp', 'run', 'var'}
EXCLUDED_PREFIXES = ('steam', 'lsteamclient', 'xgameruntime', 'i386-', 'aarch64-', 'arm64-',
                     'libvirt', 'virtio', 'vmware', 'qemu', 'rosetta', 'hypervisor', 'virtualization')


def sysroot_path(path):
    parts = path.parts
    name = str(path)
    if len(parts) == 5 and parts[:3] == ('usr', 'share', 'doc') and path.name == 'copyright':
        return f'{LICENSES}/debian/{parts[3]}/copyright'
    if name.startswith('usr/lib/x86_64-linux-gnu/'):
        keep = (parts[3] not in ('wine', 'dri', 'gbm', 'vdpau')
                and not path.name.startswith(('libvulkan_', 'libVkLayer_')) and path.name != 'gst-ptp-helper')
    elif name.startswith('usr/bin/'):
        keep = len(parts) == 3 and path.name in ROOT_TOOLS
    elif name.startswith('usr/share/'):
        keep = parts[2] in ROOT_DATA
    elif name.startswith('etc/'):
        keep = parts[1] in ROOT_ETC or name == 'etc/X11/rgb.txt'
    else:
        keep = (name in ROOT_ENTRIES
                or name.startswith(('usr/lib64/', 'usr/lib/locale/', 'usr/lib/ssl/', 'usr/lib/sasl2/')))
    return 'sysroot/' + name if keep else None


def destination(member):
    """Translate only approved paths, before creating any filesystem entry."""
    path = PurePosixPath(member)
    if (not path.parts or path.parts[0] != ROOT or '..' in path.parts or str(path) != member
            or re.search(r'[\\:\x00-\x1f\x7f]', member)):
        raise ValueError(f'unsafe archive path: {member!r}')
    rel = path.relative_to(ROOT)
    name = str(rel)
    if name == 'runtime.json':
        return SOURCE
    if name.startswith('licenses/'):
        notice = str(rel.relative_to('licenses'))
        if notice in NOTICES or (notice.startswith(('linux/', 'gstreamer/'))
                                 and notice.endswith(('.txt', '.rst', '.json'))):
            return f'{LICENSES}/{notice}'
    if not name.startswith('linux/'):
        return None
    part = rel.relative_to('linux')
    if str(part) in GRAPHICS or str(part) in WINDOWS:
        return str(part)
    if any(s.casefold().startswith(EXCLUDED_PREFIXES) for s in part.parts):
        return None
    if part.parts[0] == 'wine':
        wine = part.relative_to('wine')
        if (str(wine) in ('bin/wine', 'bin/wineserver') or str(wine.parent) in (UNIX, PE)
                or str(wine) == 'share/wine/wine.inf' or str(wine.parent) in ('share/wine/fonts', 'share/wine/nls', 'share/wine/winmd')):
            return f'{WINE}/{wine}'
    if part.parts[0] == 'root' and len(part.parts) > 1:
        return sysroot_path(part.relative_to('root'))
    return None


def check_link(name, target):
    if name in LINKS:
        if target != LINKS[name]:
            raise ValueError(f'unexpected alias: {name} -> {target}')
        return
    # The Debian root has relative usrmerge, library and font links. Only
    # leading '..' can be reasoned about without following another symlink.
    path = PurePosixPath(target)
    up = path.parts.count('..')
    depth = len(PurePosixPath(name).parts) - 2  # exclude sysroot/ and the filename
    if (not name.startswith('sysroot/') or not path.parts or path.is_absolute() or str(path) != target
            or re.search(r'[\\:\x00-\x1f\x7f]', target) or up > depth or '..' in path.parts[up:]):
        raise ValueError(f'unsafe symlink: {name} -> {target}')


def extract(archive, output):
    """Stream into a new private tree. Never use extractall or apply tar metadata."""
    if output.is_symlink() or any(output.iterdir()):
        raise ValueError('extraction requires an empty, private directory')
    output = output.resolve(strict=True)
    pending = {}
    seen = set()
    files = set()
    for entry in archive:
        name = destination(entry.name)
        if name is None:
            continue
        key = unicodedata.normalize('NFC', name).casefold()
        if key in seen:
            raise ValueError(f'duplicate archive path: {name}')
        seen.add(key)
        dest = output / name
        if name in LINKS and not entry.issym():
            raise ValueError(f'expected a symlink: {name}')
        if entry.isdir():
            dest.mkdir(parents=True, exist_ok=True)
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        if entry.issym():
            check_link(name, entry.linkname)
            pending[name] = entry.linkname
        elif entry.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and not entry.issparse() and entry.size >= 0:
            with archive.extractfile(entry) as src, dest.open('xb') as out:
                shutil.copyfileobj(src, out, CHUNK)
                if out.tell() != entry.size:
                    raise ValueError(f'truncated archive entry: {name}')
            dest.chmod(0o755 if entry.mode & 0o111 and not name.startswith(LICENSES + '/') else 0o644)
        else:
            raise ValueError(f'unsupported archive entry: {name}')
        files.add(name)

    # Every parent directory already exists. A link with descendants therefore
    # collides with a real directory, and no file is ever written through it.
    for name, target in pending.items():
        (output / name).symlink_to(target)
    for name in pending:
        tree = WINE if name in WINE_LINKS else name.partition('/')[0]
        resolved = (output / name).resolve(strict=True)
        if not resolved.is_relative_to(output / tree):
            raise ValueError(f'link escapes {tree}: {name}')
    return files


def validate(output, files):
    missing = REQUIRED - files
    if missing:
        raise ValueError(f'incomplete Voile archive: missing {sorted(missing)}')
    manifest = json.loads((output / SOURCE).read_text(encoding='utf-8'))
    if not isinstance(manifest, dict) or manifest.get('version') != VERSION or manifest.get('contract') != 1:
        raise ValueError('unexpected Voile runtime version or contract')
    for name in ('sysroot/bin/sh', 'sysroot/lib64/ld-linux-x86-64.so.2', *WINE_LINKS, f'{FRAMEWORK}/dxmt-native'):
        if not (output / name).is_file():
            raise ValueError(f'missing runtime link target: {name}')


def build(cache, output):
    pin = load_lock()
    cache_path, output_path = cache.resolve(), output.resolve()
    if (cache.is_symlink() or output.is_symlink() or cache_path.is_relative_to(output_path)
            or output_path.is_relative_to(cache_path)):
        raise ValueError('cache and output must be separate directories, not symlinks or nested')
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    try:
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryFile(dir=output) as snapshot:
            fetch(pin, cache, snapshot)
            print(f'Verified {ARCHIVE}. Staging Linux userland and native graphics.', flush=True)
            with lzma.open(snapshot, 'rb') as stream, tarfile.open(fileobj=stream, mode='r|', bufsize=CHUNK) as tar:
                files = extract(tar, output_path)
            validate(output_path, files)
    except BaseException:
        shutil.rmtree(output)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cache', required=True, type=Path, help='directory for the pinned .tar.xz')
    parser.add_argument('--output', required=True, type=Path, help='new, non-existing work directory')
    args = parser.parse_args()
    try:
        build(args.cache, args.output)
    except (OSError, EOFError, RuntimeError, ValueError, lzma.LZMAError, tarfile.TarError, subprocess.CalledProcessError) as error:
        sys.exit(f'packages: {error}')
    print(f'Ready: {args.output} (sysroot, opt/wine-devel, graphics, windows, licenses/voile)')


if __name__ == '__main__':
    main()
