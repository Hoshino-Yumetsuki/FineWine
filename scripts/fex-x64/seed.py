#!/usr/bin/python3 -IB
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Seed a new FEX state disk with one application for C:\\Program Files. No VM or mounts."""

import argparse
from contextlib import contextmanager, ExitStack
import ctypes
import errno
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unicodedata


ROOT = Path(__file__).resolve().parent
MIB = 1024 * 1024
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
MARKERS = {'finewine.json', 'drive_c', 'dosdevices', 'system.reg', 'runner.owner', 'state.raw'}
DEVICE = re.compile(r'CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9]')

if sys.platform == 'darwin':
    CLONE = ctypes.CDLL(None, use_errno=True).fclonefileat
    CLONE.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32)
    AT_FDCWD, CLONE_NOOWNERCOPY = -2, 0x0002
    # A clone can inherit BSD flags that prevent cleanup of the temporary tree.
    PROTECTED = (stat.UF_IMMUTABLE | stat.UF_APPEND | stat.UF_NOUNLINK |
                 stat.SF_IMMUTABLE | stat.SF_APPEND | stat.SF_NOUNLINK)


def windows_name(name):
    # Device matching precedes the first extension and ignores intervening
    # spaces. Compatibility normalization also catches COM¹, LPT² and LPT³.
    stem = unicodedata.normalize('NFKC', name).partition('.')[0].rstrip(' ').upper()
    if (not name or name.endswith((' ', '.')) or re.search(r'[\x00-\x1f<>:"/\\|?*]', name)
            or DEVICE.fullmatch(stem) or len(name.encode('utf-8')) > 255
            or len(name.encode('utf-16-le')) > 510):
        raise ValueError(f'unsafe Windows filename: {name!r}')
    return unicodedata.normalize('NFC', name).casefold()


def plain_path(path):
    if not path.is_absolute() or '..' in path.parts:
        raise ValueError(f'expected an absolute path without ..: {path}')
    for part in (*reversed(path.parents), path):
        if part.is_symlink():
            raise ValueError(f'symlink not allowed: {part}')


def overlaps(a, b):
    # APFS may accept differently cased or normalized spellings of a path.
    a, b = (Path(unicodedata.normalize('NFC', str(p)).casefold()) for p in (a, b))
    return a.is_relative_to(b) or b.is_relative_to(a)


def check_source(source, prefix, state_root):
    plain_path(source)
    if (windows_name(source.name) in {'program files', 'program files (x86)', 'windows', 'users', 'drive_c'}
            or overlaps(source, prefix) or overlaps(source, state_root) or overlaps(source, ROOT)
            or overlaps(prefix, state_root)):
        raise ValueError('select one application folder outside the runtime, prefixes and state')
    for parent in source.parents:
        if any(os.path.lexists(parent / name) for name in MARKERS):
            raise ValueError(f'source is inside a prefix or state directory: {parent}')


@contextmanager
def opened(name, flags, parent=None):
    fd = os.open(name, flags, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def tree(folder, relative=Path()):
    """Walk descriptor-relative, without following links even on the copy pass."""
    before = os.fstat(folder)
    seen = set()
    for name in os.listdir(folder):
        path = relative / name
        key = windows_name(name)
        if key in seen or key in MARKERS:
            raise ValueError(f'Windows name collision or nested prefix/state: {path}')
        seen.add(key)
        info = os.stat(name, dir_fd=folder, follow_symlinks=False)
        if info.st_dev != before.st_dev:
            raise ValueError(f'nested filesystem: {path}')
        if stat.S_ISDIR(info.st_mode):
            with opened(name, DIRECTORY, folder) as child:
                if not os.path.samestat(info, os.fstat(child)):
                    raise ValueError(f'directory changed: {path}')
                yield path, folder, info
                yield from tree(child, path)
        elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
            yield path, folder, info
        else:
            raise ValueError(f'links and special files are not allowed: {path}')
    if identity(before) != identity(os.fstat(folder)):
        raise ValueError(f'directory changed during import: {relative}')


def inventory(folder, capacity):
    # Budget logical 4 KiB blocks (including sparse input), leaving space for
    # ext4 metadata, the journal and the guest's first Wine initialization.
    budget = capacity - max(512 * MIB, capacity // 10)
    entries, used, has_exe = {}, 0, False
    for path, _, info in tree(folder):
        entries[path] = identity(info)
        used += 4096
        if stat.S_ISREG(info.st_mode):
            used += (info.st_size + 4095) // 4096 * 4096
            has_exe |= path.suffix.lower() == '.exe'
        if used > budget:
            raise ValueError('application too large for diskGiB with guest headroom')
    if not has_exe:
        raise ValueError('select an application folder containing a Windows .exe')
    return entries, used


def copy_file(fd, dest):
    if sys.platform == 'darwin' and not os.fstat(fd).st_flags & PROTECTED:
        # fclonefileat is clonefile with a pinned source. Do not copy ownership
        # or ACLs. Like cp -c, copy bytes if the filesystems cannot share blocks.
        if CLONE(fd, AT_FDCWD, os.fsencode(dest), CLONE_NOOWNERCOPY) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.EXDEV, errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOSYS):
            raise OSError(code, os.strerror(code), dest)
    with os.fdopen(fd, 'rb', closefd=False) as src, dest.open('xb') as out:
        shutil.copyfileobj(src, out, MIB)


def stage(folder, dest, entries):
    for path, parent, info in tree(folder):
        expected = entries.pop(path, None)
        if expected != identity(info):
            raise ValueError(f'source changed before import: {path}')
        target = dest / path
        if stat.S_ISDIR(info.st_mode):
            target.mkdir()
            target.chmod(0o755)
            continue
        with opened(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, parent) as fd:
            if identity(os.fstat(fd)) != expected:
                raise ValueError(f'source replaced: {path}')
            copy_file(fd, target)
            if identity(os.fstat(fd)) != expected or target.stat().st_size != info.st_size:
                raise ValueError(f'source changed during import: {path}')
        target.chmod(0o644)  # mke2fs preserves host UID; the guest reads as UID 1000.
    if entries:
        raise ValueError('source files disappeared before import')


def check_image(path, capacity):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1
            or info.st_mode & 0o077 or info.st_size != capacity or info.st_blocks * 512 >= capacity):
        raise ValueError('expected a private sparse state image of the configured size')
    with opened(path, os.O_RDONLY | os.O_NOFOLLOW) as fd:
        # run-vm's mkfs uses ext4 with 4096-byte blocks. Never publish an
        # unformatted truncate-only image, even if the tool returned success.
        sb = os.pread(fd, 1024, 1024)
        if (len(sb) != 1024 or sb[56:58] != b'\x53\xef' or struct.unpack_from('<I', sb, 24)[0] != 2
                or struct.unpack_from('<I', sb, 4)[0] * 4096 != capacity or not sb[96] & 0x40):
            raise ValueError('invalid ext4 state image')
        os.fsync(fd)


def settings():
    # runner.py also reads this file at module load time. Reject special files
    # and non-object JSON before running it.
    path = ROOT / 'backend.json'
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError('expected a regular backend.json')
    config = json.loads(path.read_bytes())
    if not isinstance(config, dict):
        raise ValueError('expected a backend.json object')
    tool, gib = Path(config['mke2fs']), config['diskGiB']
    plain_path(tool)
    if not tool.is_file() or not os.access(tool, os.X_OK):
        raise ValueError('missing or inaccessible mke2fs')
    if type(gib) is not int or not 4 <= gib <= 512:
        raise ValueError('diskGiB must be an integer in [4, 512]')
    return tool, gib


def seed(args, runner, mkfs, tool, gib):
    args.target = runner['TARGET']
    plain_path(args.prefix)
    plain_path(runner['STATE_ROOT'])
    prefix, state = runner['prefix_state'](args)
    if os.path.lexists(state / 'state.raw'):
        raise ValueError('state.raw already exists; seeding is only for new prefixes')
    check_source(args.source, prefix, runner['STATE_ROOT'])
    capacity = gib * 1024 * MIB

    with ExitStack() as stack:
        folder = None
        for component in args.source.parts:
            folder = stack.enter_context(opened(component, DIRECTORY, folder))
        previous = stack.enter_context(opened('.', DIRECTORY))
        stack.callback(os.fchdir, previous)
        lock = stack.enter_context(runner['claim'](prefix, state))  # also fchdir to the locked state
        owner = os.fstat(lock)
        if owner.st_uid != os.getuid() or owner.st_mode & 0o022:
            raise ValueError('expected a private state directory')
        if os.path.lexists('state.raw'):
            raise ValueError('state.raw already exists')
        entries, used = inventory(folder, capacity)
        if shutil.disk_usage('.').free < used + 64 * MIB:
            raise ValueError('insufficient host space for the new image')
        with tempfile.TemporaryDirectory(dir='.', prefix='.seed-') as work:
            payload = Path(work) / 'payload'
            dest = payload / 'import' / args.source.name
            for directory in (payload, dest.parent, dest):
                directory.mkdir()
                directory.chmod(0o755)
            stage(folder, dest, entries)
            if shutil.disk_usage('.').free < used + 64 * MIB:
                raise ValueError('insufficient host space after staging')
            pending = Path(work) / 'new.raw'
            mkfs(tool, pending, gib * 1024, payload)
            check_image(pending, capacity)
            shutil.rmtree(payload)
            if (not os.path.samestat(os.fstat(lock), state.lstat()) or runner['prefix_state'](args) != (prefix, state)
                    or not runner['check_owner'](state, prefix)):
                raise ValueError('prefix or state changed during import')
            # Same filesystem, same no-replace publication as run-vm. A racing
            # file (even a dangling symlink) wins; never format or replace it.
            os.link(pending, 'state.raw', dst_dir_fd=lock, follow_symlinks=False)
            pending.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--prefix', required=True, type=Path)
    parser.add_argument('--source', required=True, type=Path, help='absolute path of one Windows application folder')
    args = parser.parse_args()
    args.prefix = args.prefix.absolute()  # claim changes the working directory
    tool, gib = settings()
    runner = runpy.run_path(str(ROOT / 'runner.py'))
    try:
        seed(args, runner, runpy.run_path(str(ROOT / 'run-vm'))['mkfs'], tool, gib)
    except runner['Failure'] as exc:
        raise ValueError(str(exc)) from exc
    print(f'Seeded /import/{args.source.name} for C:\\Program Files\\{args.source.name}')


if __name__ == '__main__':
    os.umask(0o077)
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, RecursionError, subprocess.CalledProcessError) as exc:
        sys.exit(f'fex-linux-x64: seed failed: {exc}')
