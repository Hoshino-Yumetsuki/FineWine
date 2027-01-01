#!/usr/bin/env python3
"""Statically check the native Darwin FEX host, x86-64 Wine and optional graphics images."""

import argparse
import hashlib
import json
from contextlib import ExitStack, contextmanager
import mmap
import os
import stat
import struct
import sys


EM_X86_64 = 62
WINE = 'opt/wine-devel'
UNIX = 'x86_64-unix'
WINDOWS = 'x86_64-windows'
WOW64 = 'i386-windows'
NEPTUNE_BRIDGE = {'nptunix.dll': WINDOWS, 'nptunix.so': UNIX}
NEPTUNE_CLIENTS = ('d3d11.dll', 'dxgi.dll')
UNIX_LOADERS = {'wine', 'wine-preloader', 'wine64', 'wine64-preloader'}
SYSTEM_PE = {
    'ntdll.dll', 'kernel32.dll', 'kernelbase.dll', 'advapi32.dll', 'user32.dll',
    'win32u.dll', 'gdi32.dll', 'shell32.dll', 'msvcrt.dll', 'ucrtbase.dll',
    'ntoskrnl.exe', 'winedevice.exe', 'wineboot.exe', 'services.exe', 'explorer.exe', 'cmd.exe',
    'reg.exe', 'rundll32.exe',
}
WOW64_HOST = {'wow64.dll', 'wow64cpu.dll', 'wow64win.dll'}
WOW64_PE = SYSTEM_PE - {'ntoskrnl.exe', 'winedevice.exe', 'wineboot.exe', 'services.exe', 'explorer.exe'}


def check_dylib(data, pos, size, minimum):
    if size < minimum:
        raise ValueError('truncated Mach-O dylib command')
    offset, = struct.unpack_from('<I', data, pos + 8)
    if not minimum <= offset < size:
        raise ValueError('invalid Mach-O dylib name offset')
    end = data.find(b'\0', pos + offset, pos + size)
    if end <= pos + offset:
        raise ValueError('empty or unterminated Mach-O dylib name')
    parts = data[pos + offset:end].lower().split(b'/')
    library = parts[-1].removeprefix(b'lib').split(b'.', 1)[0]
    for framework in ('Virtualization', 'Hypervisor'):
        name = framework.lower().encode()
        if name + b'.framework' in parts or library == name:
            raise ValueError(f'forbidden Mach-O dependency: {framework}')


def macho(data, *, dylib=False):
    # mach_header_64: little-endian, thin CPU_TYPE_ARM64, MH_EXECUTE or MH_DYLIB.
    if len(data) < 32 or data[:4] != b'\xcf\xfa\xed\xfe':
        raise ValueError('expected a thin 64-bit Mach-O image')
    cpu, kind, count, command_bytes = struct.unpack_from('<I4xIII', data, 4)
    if cpu != 0x0100000c or kind != (6 if dylib else 2):
        raise ValueError('expected an ARM64 Mach-O ' + ('dynamic library' if dylib else 'executable'))
    pos, end = 32, 32 + command_bytes
    if end > len(data) or count > command_bytes // 8:
        raise ValueError('invalid Mach-O load command table')
    macos = False
    has_id = False
    entry = None
    executable = []
    for _ in range(count):
        if pos + 8 > end:
            raise ValueError('truncated Mach-O load command')
        cmd, length = struct.unpack_from('<II', data, pos)
        if length < 8 or length % 8 or pos + length > end:
            raise ValueError('invalid Mach-O load command size')
        # LC_LOAD_DYLIB, PREBOUND, WEAK, REEXPORT, LAZY and UPWARD (ignore LC_REQ_DYLD).
        if (cmd & 0x7fffffff) in (0xc, 0x10, 0x18, 0x1f, 0x20, 0x23):
            check_dylib(data, pos, length, 20 if cmd == 0x10 else 24)
        elif cmd == 0xd:  # LC_ID_DYLIB
            if not dylib or has_id:
                raise ValueError('unexpected Mach-O dylib ID')
            check_dylib(data, pos, length, 24)
            has_id = True
        elif cmd == 0x32:  # LC_BUILD_VERSION
            if length < 24:
                raise ValueError('truncated Mach-O build version')
            platform, tools = struct.unpack_from('<I8xI', data, pos + 8)
            if platform != 1 or length != 24 + 8 * tools:
                raise ValueError('expected a macOS Mach-O build version')
            macos = True
        elif cmd in (0x24, 0x25, 0x2f, 0x30):  # LC_VERSION_MIN_*
            if cmd != 0x24 or length != 16:
                raise ValueError('expected a macOS Mach-O version')
            macos = True
        elif cmd == 0x19:  # LC_SEGMENT_64
            if length < 72:
                raise ValueError('truncated Mach-O segment')
            start, size, prot, sections = struct.unpack_from('<QQ4xII', data, pos + 40)
            if length != 72 + 80 * sections or start + size > len(data):
                raise ValueError('invalid Mach-O segment')
            if size and prot & 4:  # VM_PROT_EXECUTE
                executable.append((start, start + size))
        elif cmd == 0x80000028:  # LC_MAIN
            if dylib or length != 24 or entry is not None:
                raise ValueError('invalid Mach-O entry command')
            entry, = struct.unpack_from('<Q', data, pos + 8)
        pos += length
    if pos != end or not macos:
        raise ValueError('inconsistent load commands or missing macOS platform')
    if dylib:
        if not has_id or not executable:
            raise ValueError('missing Mach-O dylib ID or executable segment')
    elif entry is None or entry < end or entry % 4 or not any(a <= entry and entry + 4 <= b for a, b in executable):
        raise ValueError('missing or invalid executable Mach-O entry point')


def elf(data):
    if len(data) < 64 or data[:7] != b'\x7fELF\x02\x01\x01':
        raise ValueError('expected a little-endian ELF64 image')
    kind, actual, version = struct.unpack_from('<HHI', data, 16)
    if actual != EM_X86_64:
        raise ValueError(f'expected EM_X86_64, got ELF e_machine={actual}')
    ehsize, entsize, count = struct.unpack_from('<HHH', data, 52)
    offset, = struct.unpack_from('<Q', data, 32)
    if version != 1 or ehsize != 64 or kind not in (2, 3):  # ET_EXEC or ET_DYN
        raise ValueError('invalid ELF64 executable/shared object header')
    if entsize != 56 or not count or offset < ehsize or offset + count * entsize > len(data):
        raise ValueError('invalid ELF64 program header table')


def dynamic_relocations(data, start, available, *, pe32):
    # IMAGE_DYNAMIC_RELOCATION_TABLE.Size excludes the table header.
    # V1 packs a pointer-sized symbol; V2 includes a header size.
    if available < 8:
        raise ValueError('truncated dynamic relocation table')
    version, size = struct.unpack_from('<II', data, start)
    if version not in (1, 2) or size > available - 8:
        raise ValueError('invalid dynamic relocation table')
    pos = start + 8
    end = pos + size
    minimum = (4 if pe32 else 8) + (4 if version == 1 else 16)
    while pos < end:
        if end - pos < minimum:
            raise ValueError('truncated dynamic relocation record')
        if version == 1:
            symbol, payload = struct.unpack_from('<II' if pe32 else '<QI', data, pos)
            header = minimum
        else:
            header, payload, symbol = struct.unpack_from('<III' if pe32 else '<IIQ', data, pos)
        if symbol == 6:  # IMAGE_DYNAMIC_RELOCATION_ARM64X
            raise ValueError('ARM64X dynamic relocation in x86 image')
        if header < minimum or header + payload > end - pos:
            raise ValueError('invalid dynamic relocation record size')
        pos += header + payload


def pe(data, *, pe32=False):
    if len(data) < 64 or data[:2] != b'MZ':
        raise ValueError('expected a PE image')
    coff, = struct.unpack_from('<I', data, 60)
    opt = coff + 24
    if coff < 64 or opt > len(data) or data[coff:coff + 4] != b'PE\0\0':
        raise ValueError('invalid PE signature or offset')
    machine, count, opt_size = struct.unpack_from('<HH12xH', data, coff + 4)
    expected, label, directory_offset = (0x14c, 'i386', 96) if pe32 else (0x8664, 'AMD64', 112)
    if machine != expected:
        raise ValueError(f'expected {label} PE, got Machine=0x{machine:04x}')
    table = opt + opt_size
    if not 1 <= count <= 96 or opt_size < directory_offset or table + count * 40 > len(data):
        raise ValueError('invalid PE optional header or section count')
    if data[opt:opt + 2] != (b'\x0b\x01' if pe32 else b'\x0b\x02'):
        raise ValueError('expected PE32' if pe32 else 'expected PE32+')
    headers, = struct.unpack_from('<I', data, opt + 60)
    directories, = struct.unpack_from('<I', data, opt + directory_offset - 4)
    if not table + count * 40 <= headers <= len(data) or directory_offset + 8 * directories > opt_size:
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
    rva, size = struct.unpack_from('<II', data, opt + directory_offset + 10 * 8)
    if not rva and not size:
        return
    config, available = locate(rva)
    if not rva or not 4 <= size <= available or struct.unpack_from('<I', data, config)[0] != size:
        raise ValueError('invalid PE load configuration size')

    # IMAGE_LOAD_CONFIG_DIRECTORY32/64: reject hybrid images even with an
    # x86 machine header. Check both dynamic relocation table locators.
    pointer, reloc, chpe, section = ('<I', 120, 124, 136) if pe32 else ('<Q', 192, 200, 224)
    if reloc < size < chpe or chpe < size < chpe + struct.calcsize(pointer) or section < size < section + 6:
        raise ValueError('truncated PE load configuration field')
    if size >= chpe + struct.calcsize(pointer) and struct.unpack_from(pointer, data, config + chpe)[0]:
        raise ValueError(f'CHPE metadata in {label} image')
    if size >= chpe:
        address, = struct.unpack_from(pointer, data, config + reloc)
        if address:
            image_base, = struct.unpack_from(pointer, data, opt + (28 if pe32 else 24))
            dynamic_relocations(data, *locate(address - image_base), pe32=pe32)
    if size >= section + 6:
        offset, index = struct.unpack_from('<IH', data, config + section)
        if offset or index:
            if not 1 <= index <= count:
                raise ValueError('invalid dynamic relocation section index')
            _, raw, length = sections[index - 1]
            dynamic_relocations(data, raw + offset, length - offset, pe32=pe32)


@contextmanager
def directory(parent, path):
    # Open each component relative to a pinned directory, never through a link.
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
    if role in ('fex', 'dylib'):
        macho(data, dylib=role == 'dylib')
    elif role in (WINDOWS, WOW64):
        if data[:2] != b'MZ' and not name.lower().endswith(('.dll', '.exe', '.sys', '.drv')):
            return 0
        pe(data, pe32=role == WOW64)
    else:
        if role == UNIX and data[:4] != b'\x7fELF' and not (
            name.endswith('.so') or '.so.' in name or name in UNIX_LOADERS
        ):
            return 0
        elf(data)
    return 1


def check_file(folder, name, role, expected=None, *, build='D3D12'):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError('expected a regular file')
        if role == 'fex' and not info.st_mode & 0o111:
            raise ValueError('host file is not executable')
        if not info.st_size:
            return check_image(name, role, b'')
        with mmap.mmap(fd, 0, access=mmap.ACCESS_READ) as data:
            result = check_image(name, role, data)
            if expected is not None and hashlib.sha256(data).hexdigest() != expected:
                raise ValueError(f'does not match the {build} build')
            return result
    except ValueError as error:
        raise ValueError(f'{name}: {error}') from error
    finally:
        os.close(fd)


def scan(folder, role, required=(), *, aliases=None):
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
        elif stat.S_ISLNK(mode) and aliases and name in aliases:
            expected, target_dir = aliases[name]
            if os.readlink(name, dir_fd=folder) != expected:
                raise ValueError(f'{name}: unexpected Wine alias target')
            # Never open the link text (not even the known ../ path). Only the
            # fixed leaf in the pinned Unix directory is opened with O_NOFOLLOW.
            check_file(target_dir, expected.rsplit('/', 1)[-1], 'wine')
        else:
            raise ValueError(f'{name}: unexpected link or special file')
    return count


def check_architectures(names, *, wow64=False):
    for name in names:
        if name in (UNIX, WINDOWS) or (wow64 and name == WOW64):
            continue
        key = name.lower()
        if key.startswith(('arm', 'aarch64', 'i386')) or key.endswith(('-unix', '-windows')):
            raise ValueError(f'unexpected Wine architecture: {name}')


def scan_windows(lib, wow64, *, extra=()):
    check_architectures(os.listdir(lib), wow64=wow64)
    required = SYSTEM_PE.union(extra)
    if wow64:
        required.update(WOW64_HOST)
        with directory(lib, WOW64) as folder:
            scan(folder, WOW64, WOW64_PE)
    with directory(lib, WINDOWS) as folder:
        return scan(folder, WINDOWS, required)


def backend_config(base):
    if 'backend.json' not in os.listdir(base):
        return {}
    fd = os.open('backend.json', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=base)
    with os.fdopen(fd, 'rb') as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > 8192:
            raise ValueError('invalid backend.json')
        data = stream.read(8193)
        if len(data) > 8192:
            raise ValueError('invalid backend.json')
        config = json.loads(data)
    if not isinstance(config, dict) or not isinstance(config.get('wow64', False), bool):
        raise ValueError('invalid backend.json')
    return config


def check_graphics(base, config=None):
    if config is None:
        config = backend_config(base)
    pair = config.get('d3d12', {})
    required = {'dxmt-native', 'd3d12.dll', 'virgl_render_server', 'virgl_test_server'}
    if not isinstance(pair, dict) or (pair and (set(pair) != required or
                                               not all(isinstance(v, str) for v in pair.values()))):
        raise ValueError('invalid D3D12 build record')
    neptune = config.get('neptune')
    if (not isinstance(neptune, dict) or set(neptune) != {*NEPTUNE_CLIENTS, *NEPTUNE_BRIDGE}
            or not all(isinstance(v, str) for v in neptune.values())):
        raise ValueError('invalid Neptune build record')
    for name, arch in NEPTUNE_BRIDGE.items():
        with directory(base, f'{WINE}/lib/wine/{arch}') as folder:
            check_file(folder, name, arch, neptune[name], build='Neptune')
    with directory(base, 'graphics') as graphics:
        if any(name.lower() == 'x86_64' for name in os.listdir(graphics)):
            raise ValueError('unexpected graphics/x86_64')
        with directory(graphics, 'bin') as tools:
            check_file(tools, 'virgl_test_server', 'fex', pair.get('virgl_test_server'))
        with directory(graphics, 'libexec') as tools:
            check_file(tools, 'virgl_render_server', 'fex', pair.get('virgl_render_server'))
        with directory(graphics, 'lib') as libs:
            scan(libs, 'dylib', {'libepoxy.0.dylib', 'libvirglrenderer.1.dylib'})
        with directory(graphics, 'dxmt-native.framework/Versions/A') as framework:
            check_file(framework, 'dxmt-native', 'dylib', pair.get('dxmt-native'))
    with directory(base, 'windows') as windows:
        for name in NEPTUNE_CLIENTS:
            check_file(windows, name, WINDOWS, neptune[name], build='Neptune')
        if pair:
            check_file(windows, 'd3d12.dll', WINDOWS, pair['d3d12.dll'])
            with directory(base, 'probes') as probes:
                check_file(probes, 'fex-x64-d3d12.exe', WINDOWS)
        elif any(name.lower() == 'd3d12.dll' for name in os.listdir(windows)):
            raise ValueError('d3d12.dll without matching native D3D12 build record')
    return bool(pair)


def verify(root, graphics=False):
    base = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        config = backend_config(base)
        with directory(base, 'bin') as tools:
            check_file(tools, 'fexdarwin-run', 'fex')
            if graphics:
                check_file(tools, 'wsd', 'fex')
                check_file(tools, 'FineWineRunnerPlan', 'fex')
        if graphics:
            check_graphics(base, config)
        with directory(base, WINE) as wine, directory(wine, 'lib/wine') as lib:
            windows = scan_windows(lib, config.get('wow64', False))
            with directory(lib, UNIX) as folder:
                with directory(wine, 'bin') as tools:
                    scan(tools, 'wine', {'wine', 'wineserver'}, aliases={
                        'wine': ('../lib/wine/x86_64-unix/wine', folder),
                    })
                unix = scan(folder, UNIX, {'ntdll.so', 'wine', 'wine-preloader'}, aliases={
                    'wine-preloader': ('wine64-preloader', folder),
                    'wine64': ('wine', folder),
                })
            return unix, windows
    finally:
        os.close(base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', metavar='ROOT')
    parser.add_argument('--graphics', action='store_true', help='also check wsd, virgl, DXMT and the Windows graphics DLLs')
    args = parser.parse_args()
    try:
        unix, windows = verify(args.root, graphics=args.graphics)
    except (OSError, ValueError) as error:
        sys.exit(f'verify-images: {error}')
    print(f'Verified macOS ARM64 Mach-O fexdarwin-run, x86_64 wine + wineserver, {unix} Unix ELF, {windows} AMD64 PE')
    if args.graphics:
        extra = ' + d3d12.dll' if os.path.isfile(os.path.join(args.root, 'windows/d3d12.dll')) else ''
        print('Verified ARM64 wsd, virgl servers and graphics libraries, AMD64 d3d11.dll + dxgi.dll' + extra)


if __name__ == '__main__':
    main()
