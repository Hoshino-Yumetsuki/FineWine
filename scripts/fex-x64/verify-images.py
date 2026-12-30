#!/usr/bin/env python3
"""Statically check the unpacked Linux/FEX and WineHQ images before packaging."""

import argparse
from contextlib import ExitStack, contextmanager
import mmap
import os
import stat
import struct
import sys


EM_X86_64 = 62
EM_AARCH64 = 183
WINE = 'opt/wine-devel'
UNIX = 'x86_64-unix'
WINDOWS = 'x86_64-windows'
SYSTEM_PE = {
    'ntdll.dll', 'kernel32.dll', 'kernelbase.dll', 'advapi32.dll', 'user32.dll',
    'win32u.dll', 'gdi32.dll', 'shell32.dll', 'msvcrt.dll', 'ucrtbase.dll',
    'ntoskrnl.exe', 'winedevice.exe', 'wineboot.exe', 'services.exe', 'explorer.exe', 'cmd.exe',
    'reg.exe', 'rundll32.exe',
}


def elf(data, machine):
    if len(data) < 64 or data[:7] != b'\x7fELF\x02\x01\x01':
        raise ValueError('expected a little-endian ELF64 image')
    kind, actual, version = struct.unpack_from('<HHI', data, 16)
    if actual != machine:
        wanted = 'EM_AARCH64' if machine == EM_AARCH64 else 'EM_X86_64'
        raise ValueError(f'expected {wanted}, got ELF e_machine={actual}')
    ehsize, entsize, count = struct.unpack_from('<HHH', data, 52)
    offset, = struct.unpack_from('<Q', data, 32)
    if version != 1 or ehsize != 64 or kind not in (2, 3):  # ET_EXEC or ET_DYN
        raise ValueError('invalid ELF64 executable/shared object header')
    if entsize != 56 or not count or offset < ehsize or offset + count * entsize > len(data):
        raise ValueError('invalid ELF64 program header table')


def dynamic_relocations(data, start, available):
    # IMAGE_DYNAMIC_RELOCATION_TABLE.Size excludes the table header. V1 has
    # packed 64-bit symbols; V2 gives the size of each variable-length header.
    if available < 8:
        raise ValueError('truncated dynamic relocation table')
    version, size = struct.unpack_from('<II', data, start)
    if version not in (1, 2) or size > available - 8:
        raise ValueError('invalid dynamic relocation table')
    pos = start + 8
    end = pos + size
    minimum = 12 if version == 1 else 24
    while pos < end:
        if end - pos < minimum:
            raise ValueError('truncated dynamic relocation record')
        if version == 1:
            symbol, payload = struct.unpack_from('<QI', data, pos)
            header = minimum
        else:
            header, payload, symbol = struct.unpack_from('<IIQ', data, pos)
        if symbol == 6:  # IMAGE_DYNAMIC_RELOCATION_ARM64X
            raise ValueError('ARM64X dynamic relocation in AMD64 image')
        if header < minimum or header + payload > end - pos:
            raise ValueError('invalid dynamic relocation record size')
        pos += header + payload


def pe(data):
    if len(data) < 64 or data[:2] != b'MZ':
        raise ValueError('expected a PE image')
    coff, = struct.unpack_from('<I', data, 60)
    opt = coff + 24
    if coff < 64 or opt > len(data) or data[coff:coff + 4] != b'PE\0\0':
        raise ValueError('invalid PE signature or offset')
    machine, count, opt_size = struct.unpack_from('<HH12xH', data, coff + 4)
    if machine != 0x8664:
        raise ValueError(f'expected AMD64 PE, got Machine=0x{machine:04x}')
    table = opt + opt_size
    if not 1 <= count <= 96 or opt_size < 112 or table + count * 40 > len(data):
        raise ValueError('invalid PE optional header or section count')
    if data[opt:opt + 2] != b'\x0b\x02':
        raise ValueError('expected PE32+')
    headers, = struct.unpack_from('<I', data, opt + 60)
    directories, = struct.unpack_from('<I', data, opt + 108)
    if not table + count * 40 <= headers <= len(data) or 112 + 8 * directories > opt_size:
        raise ValueError('invalid PE header or data directory size')

    # Map RVAs only to file-backed bytes, never to zero-fill or an adjacent section.
    sections = []
    previous_end = headers
    for i in range(count):
        virtual_size, rva, raw_size, raw = struct.unpack_from('<IIII', data, table + 40 * i + 8)
        if rva < previous_end or (raw_size and (raw < headers or raw + raw_size > len(data))):
            raise ValueError('overlapping or truncated PE section')
        previous_end = rva + max(virtual_size, raw_size)
        sections.append((rva, raw, raw_size))

    def locate(address):
        if 0 <= address < headers:
            return address, headers - address
        for base, raw, length in sections:
            delta = address - base
            if 0 <= delta < length:
                return raw + delta, length - delta
        raise ValueError(f'unmapped PE RVA {address:#x}')

    if directories <= 10:  # IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG
        return
    rva, size = struct.unpack_from('<II', data, opt + 112 + 10 * 8)
    if not rva and not size:
        return
    config, available = locate(rva)
    if not rva or not 4 <= size <= available or struct.unpack_from('<I', data, config)[0] != size:
        raise ValueError('invalid PE load configuration size')

    # IMAGE_LOAD_CONFIG_DIRECTORY64: AMD64 machine headers alone do not rule
    # out ARM64EC. Check both ways of locating a dynamic relocation table.
    if 192 < size < 200 or 200 < size < 208 or 224 < size < 230:
        raise ValueError('truncated PE load configuration field')
    if size >= 208 and struct.unpack_from('<Q', data, config + 200)[0]:
        raise ValueError('ARM64EC CHPE metadata in AMD64 image')
    if size >= 200:
        address, = struct.unpack_from('<Q', data, config + 192)
        if address:
            image_base, = struct.unpack_from('<Q', data, opt + 24)
            dynamic_relocations(data, *locate(address - image_base))
    if size >= 230:
        offset, index = struct.unpack_from('<IH', data, config + 224)
        if offset or index:
            if not 1 <= index <= count:
                raise ValueError('invalid dynamic relocation section index')
            _, raw, length = sections[index - 1]
            dynamic_relocations(data, raw + offset, length - offset)


@contextmanager
def directory(parent, path):
    # Open each component relative to a pinned directory. No inspected path
    # needs a symlink in the WineHQ layout (bin's unrelated aliases are ignored).
    try:
        with ExitStack() as stack:
            for name in path.split('/'):
                parent = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
                stack.callback(os.close, parent)
            yield parent
    except (OSError, ValueError) as error:
        raise ValueError(f'{path}: {error}') from error


def check_image(name, role, data):
    # WineHQ also ships static archives, extensionless loaders and PE files
    # with less common suffixes (e.g. .cpl, .ocx and .acm).
    if role == WINDOWS:
        if data[:2] != b'MZ' and not name.lower().endswith(('.dll', '.exe', '.sys', '.drv')):
            return 0
        pe(data)
    else:
        if role == UNIX and data[:4] != b'\x7fELF' and not (
            name.endswith('.so') or '.so.' in name or name in ('wine', 'wine-preloader')
        ):
            return 0
        elf(data, EM_AARCH64 if role == 'fex' else EM_X86_64)
    return 1


def check_file(folder, name, role):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError('expected a regular file')
        if not info.st_size:
            return check_image(name, role, b'')
        with mmap.mmap(fd, 0, access=mmap.ACCESS_READ) as data:
            return check_image(name, role, data)
    except ValueError as error:
        raise ValueError(f'{name}: {error}') from error
    finally:
        os.close(fd)


def scan(folder, role, required=()):
    names = os.listdir(folder)
    missing = set(required).difference(names)
    if missing:
        raise ValueError(f'missing {", ".join(sorted(missing))}')
    count = 0
    for name in sorted(names):
        mode = os.stat(name, dir_fd=folder, follow_symlinks=False).st_mode
        if stat.S_ISDIR(mode):
            if name in required:
                raise ValueError(f'{name}: expected a file')
            with directory(folder, name) as child:
                count += scan(child, role)
        elif stat.S_ISREG(mode):
            count += check_file(folder, name, role)
        else:
            raise ValueError(f'{name}: unexpected link or special file')
    return count


def check_architectures(names):
    for name in names:
        if name in (UNIX, WINDOWS):
            continue
        key = name.lower()
        if key.startswith(('arm', 'aarch64', 'i386')) or key.endswith(('-unix', '-windows')):
            raise ValueError(f'unexpected Wine architecture: {name}')


def verify(root):
    base = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with directory(base, 'usr/bin') as tools:
            for name in ('FEX', 'FEXServer'):
                check_file(tools, name, 'fex')
        with directory(base, WINE + '/bin') as tools:
            for name in ('wine', 'wineserver'):
                check_file(tools, name, 'wine')
        with directory(base, WINE + '/lib/wine') as lib:
            check_architectures(os.listdir(lib))
            with directory(lib, UNIX) as folder:
                unix = scan(folder, UNIX, {'ntdll.so'})
            with directory(lib, WINDOWS) as folder:
                windows = scan(folder, WINDOWS, SYSTEM_PE)
            return unix, windows
    finally:
        os.close(base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', metavar='ROOT')
    try:
        unix, windows = verify(parser.parse_args().root)
    except (OSError, ValueError) as error:
        sys.exit(f'verify-images: {error}')
    print(f'Verified AArch64 FEX + FEXServer, x86_64 wine + wineserver, {unix} Unix ELF, {windows} AMD64 PE')


if __name__ == '__main__':
    main()
