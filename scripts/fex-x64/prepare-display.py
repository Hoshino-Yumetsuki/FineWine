#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
r"""Prepare the native macOS build inputs for the Wine bridges, the cross-toolchain and Neptune.

Default: offline, read-only check. --fetch fills missing paths only. The two
Git commits are unsigned: verify their exact commit/tree IDs, not a branch.
Tool downloads must match the SHA-256 pins in Voile sources.json. Keep the
llvm-mingw archive beside its extraction for subsequent offline verification.
The known local pe-lab 23.1.7 tree can also be reused; it is never downloaded.
No compiler, downloaded executable, package installer or venv Python is run.

Manual Meson setup (from the FineWine root, native arm64 Python 3.12 and
native Ninja on PATH, e.g. Homebrew ninja; never reuse an unrelated venv):
  v=build/fex-darwin/pe-lab/py
  test ! -e "$v" && test ! -L "$v" && \
    /usr/bin/arch -arm64 "$(command -v python3.12)" -m venv "$v" && \
    /usr/bin/arch -arm64 "$v/bin/python3" -m pip install meson==1.12.1 \
      Mako==1.4.3 MarkupSafe==3.0.4 packaging==26.4 PyYAML==6.0.5
  python3 -IB scripts/fex-x64/prepare-display.py --check

With a custom --root, pass the corresponding --source, --zig, --llvm-mingw
and --venv paths to the build scripts. The staged runtime is separate.
"""

import argparse
import ctypes
import hashlib
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from typing import NamedTuple


ROOT = Path(__file__).resolve().parents[2] / 'build/fex-darwin'


class Source(NamedTuple):
    path: str
    url: str
    commit: str
    tree: str
    inputs: tuple


class Tool(NamedTuple):
    path: str
    url: str
    sha256: str


# Voile v26.3.0-29.beta2 runtime.json (voile-wine and linux.neptune).
# Keep these self-contained: neither the Voile superproject nor its other
# submodules are required on a clean FineWine checkout.
SOURCES = (
    Source('voile/wine', 'https://github.com/Zagrios/voile-wine.git',
           '35c9bb332fc299335d6cb3d551096b831c48848d', 'adca2b2e03479faabceb88b36c3d2b6f8b6042ea',
           ('dlls/wineobelisk.drv', 'dlls/wineobeliskaudio.drv', 'dlls/nptunix')),
    Source('voile/neptune', 'https://github.com/Zagrios/neptune.git',
           '17da695fa814c14e78874fb47b1497ab1a9a43d1', '4f1ade0d822f68aafd3564c74c54d31dec7744a9',
           ('mesa',)),
)
# Voile 9b4f842d25495891e3333c09d6e07d2388f8c8aa, sources.json.
ZIG = Tool('tool/zig', 'https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz',
           'b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489')
LLVM = Tool('pe-lab/llvm-mingw', 'https://github.com/mstorsjo/llvm-mingw/releases/download/20260922/'
            'llvm-mingw-20260922-ucrt-macos-universal.tar.xz',
            '52e5f5a7b131021d0c39a37a38fa380a1da7885cd04bd61afd0cd4ecfb8bc1f3')
TOOLS = (ZIG, LLVM)
# File/link digest of a clean extraction of the SHA256-verified Zig archive.
ZIG_TREE = '7fe023f30657e8caa15545e9efa1c07e794bf8e52160147196f24ad0465a3b60'
LLVM_BINS = ('clang', 'clang++', 'ld.lld', 'llvm-ar', 'llvm-strip', 'x86_64-w64-mingw32-windres', 'llvm-readobj')
# The already-tested pe-lab 23.1.7 tree is NOT the Voile download. Match the
# existing files and links exactly for offline reuse only, never for a fetch.
LOCAL_LLVM_TREE = '4c2fd63e978fbf7d0ee0b7e4514dc8bf93014971f7f817b3ea6b3e5232b5048a'


def git(repo, *args, network=False):
    # No inherited Git directory, URL rewrites, hooks, credential prompts,
    # replacement objects, automatic submodules or on-demand blob downloads.
    env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', LC_ALL='C', HOME='/var/empty',
               GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_TERMINAL_PROMPT='0',
               GIT_NO_REPLACE_OBJECTS='1', GIT_NO_LAZY_FETCH='1', GIT_OPTIONAL_LOCKS='0',
               GIT_ALLOW_PROTOCOL='https' if network else '')
    output = subprocess.DEVNULL if args[0] == 'archive' else subprocess.PIPE
    result = subprocess.run(['/usr/bin/git', '-C', repo, '-c', 'core.hooksPath=/dev/null',
                             '-c', 'fetch.fsckObjects=true', '-c', 'http.followRedirects=false',
                             *args], env=env, text=True, stdout=output, check=True)
    return (result.stdout or '').strip()


def check_source(path, pin):
    # A submodule's .git is a file. Both builders use git archive <pin>, so
    # neither HEAD nor the index/worktree of a developer checkout needs changing.
    dot = path / '.git'
    if (dot.is_symlink() or not (dot.is_dir() or dot.is_file()) or
            Path(git(path, 'rev-parse', '--show-toplevel')) != path):
        raise ValueError(f'not a Git checkout: {path}')
    if git(path, 'remote', 'get-url', '--all', 'origin') != pin.url:
        raise ValueError(f'{path}: expected origin {pin.url}')
    try:
        tree = git(path, 'rev-parse', '--verify', '--quiet', pin.commit + '^{tree}')
    except subprocess.CalledProcessError as error:
        raise ValueError(f'{path}: missing pinned commit {pin.commit}; existing checkout left untouched') from error
    if tree != pin.tree:
        raise ValueError(f'{path}: wrong tree for {pin.commit}')
    # A partial clone can have a valid tree but be missing required blobs.
    # Prove both builders' exact exports work offline, discarding the bytes.
    git(path, 'archive', '--format=tar', pin.commit, *pin.inputs)
    return f'{pin.commit} (pinned Git tree)'


def fetch_source(work, pin):
    git(work, 'init', '-q', '--template=')
    git(work, 'remote', 'add', 'origin', pin.url)
    git(work, 'fetch', '-q', '--no-tags', '--no-recurse-submodules', '--depth=1',
        'origin', pin.commit, network=True)
    git(work, 'checkout', '-q', '--detach', '--no-recurse-submodules', pin.commit)
    return check_source(work, pin)


def digest(stream):
    h = hashlib.sha256()
    while chunk := stream.read(1024 * 1024):
        h.update(chunk)
    return h.digest()


def sha256(path):
    with path.open('rb') as f:
        return digest(f).hex()


def tree_digest(files):
    # Same representation for existing files and tar contents. Ignore directory
    # entries, timestamps, ownership and the extracting user's umask.
    h = hashlib.sha256()
    for path in sorted(files):
        h.update(os.fsencode(path) + b'\0' + files[path] + b'\0')
    return h.hexdigest()


def installed_tree(root):
    files = {}
    for path in root.rglob('*'):
        if path.is_symlink():
            value = b'L' + os.fsencode(os.readlink(path))
        elif path.is_file():
            with path.open('rb') as f:
                value = b'F' + digest(f)
        elif path.is_dir():
            continue
        else:
            raise ValueError(f'unexpected toolchain entry: {path}')
        files[path.relative_to(root)] = value
    return tree_digest(files)


def archive_tree(archive):
    # Compare to the cached pin itself rather than trusting a writable stamp.
    files = {}
    with tarfile.open(archive, 'r|xz') as tar:
        for entry in tar:
            name = Path(*Path(entry.name).parts[1:])
            if entry.isdir():
                continue
            if entry.issym():
                files[name] = b'L' + os.fsencode(entry.linkname)
            elif entry.islnk():
                target = Path(*Path(entry.linkname).parts[1:])
                if target not in files:
                    raise ValueError(f'unresolved hardlink: {entry.name}')
                files[name] = files[target]
            elif entry.isfile():
                with tar.extractfile(entry) as stream:
                    files[name] = b'F' + digest(stream)
            else:
                raise ValueError(f'unexpected archive member: {entry.name}')
    return tree_digest(files)


def native(path):
    if not path.is_file() or not os.access(path, os.X_OK) or 'arm64' not in subprocess.check_output(
            ['/usr/bin/lipo', '-archs', path], text=True).split():
        raise ValueError(f'expected native macOS arm64 executable: {path}')


def check_layout(path, pin):
    if pin == ZIG:
        bins = ['zig']
        data = ['lib/std/std.zig', 'lib/libc/include/generic-glibc/stdlib.h']
    else:
        bins = ['bin/' + name for name in LLVM_BINS]
        data = ['x86_64-w64-mingw32/' + name for name in ('include/windows.h', 'lib/libkernel32.a', 'lib/libucrt.a')]
    for name in bins + data:
        file = (path / name).resolve(strict=True)
        if not file.is_relative_to(path) or not file.is_file() or not file.stat().st_size:
            raise ValueError(f'invalid toolchain entry: {path / name}')
        if name in bins:
            native(file)


def check_tool(path, pin, cache, existing=True):
    check_layout(path, pin)
    tree = installed_tree(path)
    if pin == ZIG:
        if tree != ZIG_TREE:
            raise ValueError(f'{path}: wrong Zig 0.16.0 tree SHA256')
        return 'Zig 0.16.0 arm64 (tree SHA256)'
    if existing and tree == LOCAL_LLVM_TREE:
        return 'LOCAL llvm-mingw 23.1.7 (tree SHA256; NOT the Voile 20260922 archive)'
    if cache is None:
        raise ValueError(f'{path}: unknown local llvm-mingw; need {path.with_suffix(".tar.xz")} to verify it')
    if tree != archive_tree(cache):
        raise ValueError(f'{path}: cannot verify llvm-mingw against {cache}')
    return 'llvm-mingw 20260922 (archive + tree SHA256)'


def archive_path(path, pin):
    # Accept both the existing tool/zig.tar.xz convention and upstream names.
    filename = pin.url.rsplit('/', 1)[1]
    for cache in (path.with_suffix('.tar.xz'), path.parent / filename,
                  path.parents[1] / 'voile/build/downloads' / filename):
        if os.path.lexists(cache):
            if (cache.is_symlink() or not cache.resolve().is_relative_to(path.parents[1])
                    or not cache.is_file() or sha256(cache) != pin.sha256):
                raise ValueError(f'{cache}: expected regular archive with SHA256 {pin.sha256}')
            return cache
    return None


def download(url, dest):
    subprocess.run(['/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
                    '--connect-timeout', '20', '--max-time', '1200', '--retry', '3',
                    '--output', dest, url], check=True)


def extract(archive, work):
    # Keep bsdtar's default traversal/symlink protections. The archive has
    # already passed SHA256 in private storage. Never publish external links.
    unpack = work / 'unpack'
    unpack.mkdir()
    subprocess.run(['/usr/bin/bsdtar', '-xkf', archive, '--no-same-owner', '--no-same-permissions',
                    '--no-xattrs', '--no-mac-metadata', '-C', unpack], check=True)
    entries = list(unpack.iterdir())
    if len(entries) != 1 or entries[0].is_symlink() or not entries[0].is_dir():
        raise ValueError('expected one toolchain directory')
    root = entries[0]
    for path in root.rglob('*'):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            if os.path.isabs(os.readlink(path)) or not path.resolve(strict=True).is_relative_to(root):
                raise ValueError(f'unsafe archive link: {path}')
        elif not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
            raise ValueError(f'unsafe archive member: {path}')
    return root


def fetch_tool(work, pin, cache):
    private = work / 'archive.tar.xz'
    if cache is not None:
        fd = os.open(cache, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as src, private.open('xb') as dest:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError(f'not a regular archive: {cache}')
            shutil.copyfileobj(src, dest)
    else:
        download(pin.url, private)
    if sha256(private) != pin.sha256:
        raise ValueError(f'{pin.url}: SHA256 mismatch')
    tree = extract(private, work)
    check_tool(tree, pin, private, existing=False)
    if cache is None:
        # Only publish into the new tool's own parent, never Voile's cache.
        os.link(private, work.parent / (Path(pin.path).name + '.tar.xz'))
    return tree


def publish(src, dest):
    # rename(2) can clobber an empty user directory that appeared during a
    # fetch. Stage on the destination filesystem and insist on RENAME_EXCL.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    if rename(os.fsencode(src), os.fsencode(dest), 0x00000004):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(dest))


def directory(path):
    if not os.path.lexists(path):
        return False
    if path.is_symlink() or not path.is_dir():
        raise ValueError(f'expected a real directory; refusing to replace {path}')
    return True


def prepare(root, fetch):
    # Preflight all existing inputs before creating anything or using the network.
    if root == ROOT:
        directory(root.parent)
    directory(root)
    missing = []
    for pin in (*SOURCES, *TOOLS):
        path = root / pin.path
        directory(path.parent)
        present = directory(path)
        cache = archive_path(path, pin) if isinstance(pin, Tool) else None
        if not present:
            missing.append((pin, path, cache))
            print(f'missing: {path}')
            continue
        status = check_source(path, pin) if isinstance(pin, Source) else check_tool(path, pin, cache)
        print(f'{path}: {status}')
    if missing and not fetch:
        raise ValueError('missing display inputs; use --fetch to prepare them')
    for pin, path, cache in missing:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        directory(path.parent)
        if os.path.lexists(path):
            raise FileExistsError(f'refusing to replace {path}')
        print(f'Preparing {path} from {pin.url}', flush=True)
        with tempfile.TemporaryDirectory(prefix='.prepare-', dir=path.parent) as tmp:
            tree = Path(tmp)
            if isinstance(pin, Source):
                tree = tree / 'repo'
                tree.mkdir()
                status = fetch_source(tree, pin)
            else:
                tree = fetch_tool(tree, pin, cache)
                status = f'archive SHA256 {pin.sha256}'
            publish(tree, path)
        print(f'{path}: {status}')


def meson_note(root):
    # Advisory only. Venv Python may legitimately point outside the venv.
    venv = root / 'pe-lab/py'
    modules = ('mesonbuild', 'mako', 'markupsafe', 'packaging', 'yaml')
    try:
        if not (venv / 'pyvenv.cfg').is_file() or not any(
                all((site / name / '__init__.py').is_file() for name in modules)
                for site in venv.glob('lib/python*/site-packages')):
            raise ValueError(f'missing Meson venv or modules: {venv}')
        native(venv / 'bin/python3')
        ninja = shutil.which('ninja', path=f"{venv / 'bin'}:{os.environ.get('PATH', '')}")
        if not ninja:
            raise ValueError('native Ninja missing from PATH')
        native(Path(ninja))
        print(f'Meson venv: {venv}; Ninja: {ninja} (static checks only)')
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f'Neptune manual setup: {error}; see --help', file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='check existing inputs only (default, read-only)')
    mode.add_argument('--fetch', action='store_true', help='fill missing inputs, using verified local archives first')
    parser.add_argument('--root', type=Path, default=ROOT, help=f'input root (default: {ROOT})')
    args = parser.parse_args()
    if (platform.system(), platform.machine()) != ('Darwin', 'arm64'):
        parser.error('native Apple Silicon macOS required')
    root = Path(os.path.abspath(args.root.expanduser()))
    if root != ROOT:
        root = root.parent.resolve() / root.name
    try:
        prepare(root, args.fetch)
        meson_note(root)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as error:
        sys.exit(f'{parser.prog}: {error}')


if __name__ == '__main__':
    main()
