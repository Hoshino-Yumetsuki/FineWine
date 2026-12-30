#!/usr/bin/env python3
"""Stage pinned Ubuntu Noble, FEX and WineHQ payloads. Never install or run them.

The locks pin runtime subsets, not an apt installation (no i386, desktop,
maintainer scripts or package manager). Kernel debs use the arm cache prefix.
--graphics adds Xorg, client libraries, CJK fonts and Ubuntu's Mozilla CA set,
not Mesa drivers or a Vulkan ICD.
Use Python 3.14+ with compression.zstd, or install the host zstd command.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

try:
    from compression.zstd import ZstdFile
except ImportError:
    ZstdFile = None


LOCK = Path(__file__).with_name('packages.lock.json')
GRAPHICS_LOCK = LOCK.with_name('graphics.lock.json')
ORIGINS = {
    'arm': 'https://ports.ubuntu.com/ubuntu-ports/',
    'x64': 'https://archive.ubuntu.com/ubuntu/',
    'fex': 'https://ppa.launchpadcontent.net/fex-emu/fex/ubuntu/',
    'wine': 'https://dl.winehq.org/wine-builds/ubuntu/',
}
GROUPS = ('arm', 'fex', 'x64', 'wine', 'kernel')
LIB_DIRS = {'arm': 'usr/lib/aarch64-linux-gnu', 'x64': 'usr/lib/x86_64-linux-gnu'}
CJK_FONT = 'usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf'
CA_CONFIG = 'etc/ca-certificates.conf'
CA_ROOT = 'usr/share/ca-certificates'
CA_NAME = re.compile(r'mozilla/[\w.+=-]+\.crt')
CHUNK = 1024 * 1024


@dataclass(frozen=True)
class Package:
    group: str
    name: str
    url: str
    size: int
    sha256: str
    graphics: bool = False

    @property
    def tag(self):
        return 'arm' if self.group == 'kernel' else self.group

    @property
    def filename(self):
        return self.tag + '-' + self.url.rsplit('/', 1)[-1]

    @property
    def destination(self):
        return 'arm' if self.group == 'fex' else self.group


def load_lock(path=LOCK, *, graphics=False):
    groups = tuple(LIB_DIRS) if graphics else GROUPS
    lock = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(lock, dict) or lock.pop('format', None) != 1 or set(lock) != set(groups):
        raise ValueError(f'invalid {path.name} format or groups')
    packages = []
    for group in groups:
        if not isinstance(lock[group], dict) or not lock[group]:
            raise ValueError(f'empty or invalid package group: {group}')
        for name, entry in lock[group].items():
            if not isinstance(entry, dict) or set(entry) != {'url', 'size', 'sha256'}:
                raise ValueError(f'invalid package fields: {group}/{name}')
            pkg = Package(group, name, graphics=graphics, **entry)
            arch = 'arm64' if pkg.tag in ('arm', 'fex') else 'amd64'
            prefix = ORIGINS[pkg.tag] + 'pool/main/'
            pattern = rf'[a-z0-9+.-]+/[a-z0-9+.-]+/{re.escape(name)}_[a-zA-Z0-9.+~-]+_({arch}|all)\.deb'
            if (not isinstance(pkg.url, str) or not isinstance(pkg.sha256, str)
                    or not re.fullmatch(r'[a-z0-9][a-z0-9+.-]*', name) or not pkg.url.startswith(prefix)
                    or not re.fullmatch(pattern, pkg.url[len(prefix):]) or '/..' in pkg.url
                    or type(pkg.size) is not int or pkg.size <= 0 or not re.fullmatch('[0-9a-f]{64}', pkg.sha256)):
                raise ValueError(f'invalid package pin: {group}/{name}')
            packages.append(pkg)
    return packages


def selection(graphics):
    packages = load_lock()
    if graphics:
        packages.extend(load_lock(GRAPHICS_LOCK, graphics=True))
    if len({(p.tag, p.name) for p in packages}) != len(packages):
        raise ValueError('duplicate package in locks')
    return packages


def verified_copy(pkg, source, dest):
    # Unpack the bytes we hashed, not a cache path that may subsequently change.
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as src:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size != pkg.size:
            raise ValueError(f'{pkg.filename}: expected a regular file of {pkg.size} bytes')
        digest = hashlib.sha256()
        with dest.open('xb') as out:
            while chunk := src.read(CHUNK):
                out.write(chunk)
                digest.update(chunk)
            if out.tell() != pkg.size or digest.hexdigest() != pkg.sha256:
                raise ValueError(f'{pkg.filename}: size or SHA256 mismatch')


def fetch(pkg, cache, stage):
    cached = cache / pkg.filename
    staged = stage / pkg.filename
    if os.path.lexists(cached):
        verified_copy(pkg, cached, staged)
        return
    print(f'Downloading {pkg.filename}', flush=True)
    with tempfile.TemporaryDirectory(prefix='.fetch-', dir=cache) as scratch:
        partial = Path(scratch) / 'download.deb'
        subprocess.run(['/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
                        '--retry', '3', '--connect-timeout', '20', '--max-time', '300',
                        '--max-filesize', str(pkg.size), '-o', partial, pkg.url], check=True)
        verified_copy(pkg, partial, staged)
        try:
            os.link(partial, cached)  # Atomic publication; never replace another build's file.
        except FileExistsError:
            pass  # We already have a verified private copy.


@contextmanager
def payload(deb, part='data'):
    # Print a single member. Never materialize ar-supplied filenames or run
    # package scripts, including when reading ca-certificates' control data.
    prefix = part + '.tar'
    names = subprocess.check_output(['/usr/bin/ar', 't', deb], text=True).splitlines()
    members = [n for n in names if n.startswith(prefix)]
    if len(members) != 1 or members[0][len(prefix):] not in ('', '.zst', '.gz', '.xz'):
        raise ValueError(f'{deb.name}: expected one supported {prefix} member')
    member = members[0]
    with ExitStack() as stack:
        processes = []

        def pipe(command, stdin=None):
            process = stack.enter_context(subprocess.Popen(command, stdin=stdin, stdout=subprocess.PIPE))
            processes.append(process)
            return stack.enter_context(process.stdout)

        stream = pipe(['/usr/bin/ar', 'p', deb, member])
        if member.endswith('.zst'):
            if ZstdFile is not None:
                stream = stack.enter_context(ZstdFile(stream, 'rb'))
            else:
                zstd = shutil.which('zstd')
                if not zstd:
                    raise ValueError(f'{member} requires Python compression.zstd or the host zstd command')
                compressed = stream
                stream = pipe([zstd, '-dc'], compressed)
                compressed.close()
        with tarfile.open(fileobj=stream, mode='r|*', bufsize=CHUNK) as archive:
            yield archive
        # A tar reader can stop before the last padding block. Drain the pipe
        # and check both tools rather than treating a broken pipeline as success.
        while stream.read(CHUNK):
            pass
        for process in reversed(processes):
            if process.wait():
                raise subprocess.CalledProcessError(process.returncode, process.args)


def link_target(path, target):
    # The guest's absolute Fontconfig links must not refer to the build Mac.
    if (path.parent == PurePosixPath('etc/fonts/conf.d')
            and target == '/usr/share/fontconfig/conf.avail/' + path.name):
        return '../../..' + target
    parts = PurePosixPath(target).parts
    # Only leading '..' components are safe: never traverse a link and then pop it.
    up = parts.count('..')
    if not parts or target.startswith('/') or up > len(path.parent.parts) or '..' in parts[up:]:
        raise ValueError(f'unsafe symlink: {path} -> {target}')
    return target


# These packages also ship unrelated libraries (e.g. GLib's GIO needs a
# separate mount stack; libxml2 uses ICU data and uc, not its test suite).
LIB_SUBSETS = {
    'libglib2.0-0t64': ('libglib-2.0', 'libgobject-2.0'),
    'libicu74': ('libicudata', 'libicuuc'),
    'libcap2': ('libcap',),
    'libbrotli1': ('libbrotlicommon', 'libbrotlidec'),
    'libexpat1': ('libexpat',),
}


def graphics_file(pkg, path):
    if pkg.name == 'fonts-droid-fallback':
        return pkg.group == 'arm' and str(path) == CJK_FONT
    if pkg.name == 'ca-certificates':
        return pkg.group == 'arm' and (str(path) == CA_CONFIG or (
            path.is_relative_to(CA_ROOT) and CA_NAME.fullmatch(str(path.relative_to(CA_ROOT))) is not None))
    if pkg.group == 'arm' and (str(path) == 'usr/bin/xkbcomp'
                               or str(path).startswith(('usr/lib/xorg/', 'usr/share/X11/'))):
        return True
    # Only top-level shared libraries and their SONAME links. In particular,
    # don't include dri/, gbm/dri_gbm.so or the GLib host utilities.
    if str(path.parent) != LIB_DIRS[pkg.group]:
        return False
    stem, sep, _ = path.name.partition('.so.')
    subset = LIB_SUBSETS.get(pkg.name)
    return bool(sep) and stem.startswith('lib') and (subset is None or stem in subset)


def filter_payload(source, output, pkg):
    # Re-emit just ordinary entries. This also strips pax overrides, ownership,
    # ACLs and privileged bits before bsdtar sees anything from the package.
    copyright_path = f'usr/share/doc/{pkg.name}/copyright'
    required = set()
    if pkg.name == 'util-linux':
        required.update(('usr/bin/setpriv', copyright_path))
    if pkg.graphics:
        required.add(copyright_path)
    has_payload = False
    with tarfile.open(fileobj=output, mode='w|', bufsize=CHUNK, copybufsize=CHUNK) as clean:
        for entry in source:
            path = PurePosixPath(entry.name)
            if path.is_absolute() or '..' in path.parts or (not path.parts and not entry.isdir()):
                raise ValueError(f'unsafe archive path: {entry.name}')
            if not path.parts:
                continue
            name = str(path)
            if name in required:
                if not entry.isfile():
                    raise ValueError(f'{name}: expected a regular file')
                required.remove(name)
            elif pkg.name == 'util-linux':
                continue
            elif pkg.graphics:
                if entry.isdir() or not graphics_file(pkg, path):
                    continue
                if pkg.name in ('ca-certificates', 'fonts-droid-fallback') and not entry.isfile():
                    raise ValueError(f'{name}: expected a regular file')
                has_payload = True
            info = tarfile.TarInfo(name)
            info.mode = entry.mode & 0o755
            info.mtime = int(entry.mtime)
            if entry.isdir():
                info.type = tarfile.DIRTYPE
            elif entry.issym():
                info.type = tarfile.SYMTYPE
                info.linkname = link_target(path, entry.linkname)
            elif entry.isfile() and not entry.issparse() and entry.size >= 0:
                info.size = entry.size
            else:
                raise ValueError(f'unsupported archive entry: {name}')
            clean.addfile(info, source.extractfile(entry) if info.isfile() else None)
    if required:
        raise ValueError(f'{pkg.filename}: missing {sorted(required)}')
    if pkg.graphics and not has_payload:
        raise ValueError(f'{pkg.filename}: no graphics payload selected')


def unpack(pkg, deb, target):
    # Keep bsdtar's traversal and symlink protections enabled. Never overwrite
    # a previous package's files. Read through the final tar padding to EOF:
    # otherwise bsdtar can close the pipe while tarfile is still writing zeros.
    command = ['/usr/bin/bsdtar', '-xkf', '-', '--ignore-zeros', '--no-same-owner', '--no-same-permissions',
               '--no-xattrs', '--no-acls', '--no-fflags', '--no-mac-metadata', '-C', target]
    with payload(deb) as source, subprocess.Popen(command, stdin=subprocess.PIPE) as tar:
        with tar.stdin as output:
            filter_payload(source, output, pkg)
        if tar.wait():
            raise subprocess.CalledProcessError(tar.returncode, command)


def default_ca_config(deb):
    # Noble generates the conffile at install time. On a fresh install its
    # debconf config selects CERTS_LIST. Read only that literal, never eval it
    # or assume every .crt in the archive is trusted (it includes an example).
    lists = []
    with payload(deb, 'control') as control:
        for entry in control:
            if PurePosixPath(entry.name) == PurePosixPath('config') and entry.isfile():
                text = control.extractfile(entry).read().decode('utf-8')
                lists.extend(re.findall(r'^CERTS_LIST="([^"\n]+)"$', text, re.MULTILINE))
    if len(lists) != 1:
        raise ValueError('expected one literal CERTS_LIST in ca-certificates control/config')
    names = [name.strip() for name in lists[0].split(',')]
    if not all(CA_NAME.fullmatch(name) for name in names):
        raise ValueError('unexpected certificate in CERTS_LIST')
    return '\n'.join(names) + '\n'


def enabled_certs(config):
    enabled = {}
    disabled = set()
    for line in config.splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        name = line.removeprefix('!')
        if not CA_NAME.fullmatch(name):
            raise ValueError(f'invalid {CA_CONFIG} entry: {line!r}')
        if line.startswith('!'):
            disabled.add(name)
        else:
            enabled[name] = None
    names = [name for name in enabled if name not in disabled]
    if not names:
        raise ValueError(f'no enabled certificates in {CA_CONFIG}')
    return names


def build_ca_bundle(arm, deb):
    """Use only this image's explicit Ubuntu selection, never the host CA store."""
    config = arm / CA_CONFIG
    if not os.path.lexists(config):
        config.parent.mkdir(parents=True, exist_ok=True)
        with config.open('x', encoding='utf-8') as out:
            out.write(default_ca_config(deb))
    if config.is_symlink() or not config.is_file():
        raise ValueError(f'expected a regular {CA_CONFIG}')
    certs = []
    for name in enabled_certs(config.read_text(encoding='utf-8')):
        path = arm / CA_ROOT / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'missing or unsafe enabled certificate: {name}')
        pem = path.read_bytes().rstrip(b'\r\n')
        if not re.fullmatch(rb'-----BEGIN CERTIFICATE-----\r?\n[A-Za-z0-9+/=\r\n]+\n-----END CERTIFICATE-----', pem):
            raise ValueError(f'expected one PEM certificate: {name}')
        certs.append(pem + b'\n')
    bundle = arm / 'etc/ssl/certs/ca-certificates.crt'
    bundle.parent.mkdir(parents=True, exist_ok=True)
    with bundle.open('xb') as out:
        out.writelines(certs)
    print(f'Bundled {len(certs)} Ubuntu CA certificates')


def build(packages, cache, output):
    cache_path, output_path = cache.resolve(), output.resolve()
    if (cache.is_symlink() or output.is_symlink() or cache_path.is_relative_to(output_path)
            or output_path.is_relative_to(cache_path)):
        raise ValueError('cache and output must be separate directories, not symlinks or nested')
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    try:
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.verified-', dir=output) as work:
            stage = Path(work)
            with ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(lambda pkg: fetch(pkg, cache, stage), packages))
            print(f'Verified {len(packages)} packages. Extracting into {output}', flush=True)
            for pkg in packages:
                target = output / pkg.destination
                target.mkdir(exist_ok=True)
                try:
                    unpack(pkg, stage / pkg.filename, target)
                    if pkg.graphics and pkg.group == 'arm' and pkg.name == 'ca-certificates':
                        build_ca_bundle(target, stage / pkg.filename)
                except (OSError, ValueError, tarfile.TarError, subprocess.CalledProcessError) as error:
                    raise ValueError(f'{pkg.filename}: {error}') from error
    except BaseException:
        shutil.rmtree(output)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cache', required=True, type=Path, help='shared .deb download cache')
    parser.add_argument('--output', required=True, type=Path, help='new, non-existing work directory')
    parser.add_argument('--graphics', action='store_true', help='also stage the optional Xorg and X11 runtime')
    args = parser.parse_args()
    try:
        build(selection(args.graphics), args.cache, args.output)
    except (OSError, ValueError, tarfile.TarError, subprocess.CalledProcessError) as error:
        sys.exit(f'packages: {error}')
    print('Ready: arm/ (including FEX), x64/, wine/, kernel/')


if __name__ == '__main__':
    main()
