# SPDX-License-Identifier: LGPL-2.1-or-later
"""Read-only Windows Installer preflight. Accept a package, not a renamed PE,
OLE document, patch or transform. This checks format, not trust or signatures.
The directory containing the user's file is never a Wine mount or an argument.
"""

from array import array
import re
import struct
import uuid


MSIEXEC = r'C:\windows\system32\msiexec.exe'
PACKAGE = r'Z:\request\input.msi'
MAX_MSI_BYTES = 2 << 30
FREE, END, FAT, DIFAT = 0xffffffff, 0xfffffffe, 0xfffffffd, 0xfffffffc
DATABASE = uuid.UUID('000c1084-0000-0000-c000-000000000046').bytes_le
SUMMARY = uuid.UUID('f29f85e0-4ff9-1068-ab91-08002b27b3d9').bytes_le
GUID = re.compile(rb'\{[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}')


def msi_arguments(arguments):
    """Never append untrusted msiexec verbs, paths, transforms, logs or properties."""
    if isinstance(arguments, (list, tuple)):
        if not arguments:
            return [MSIEXEC, '/i', PACKAGE]
        if len(arguments) == 1 and isinstance(arguments[0], str) and arguments[0].lower() in ('/qn', '/quiet'):
            return [MSIEXEC, '/i', PACKAGE, '/qn']
    raise ValueError('unsupported MSI arguments')


def require(condition):
    if not condition:
        raise ValueError('invalid or unsupported Windows Installer database')


def u32(data, offset):
    return struct.unpack_from('<I', data, offset)[0]


class Storage:
    """Bounded MS-CFB reader for the top-level MSI database streams only.

    Read FAT sectors and selected metadata, never extract cabinets or nested storage.
    Reject references outside the file, cycles, and overlapping metadata chains.
    """
    def __init__(self, stream):
        self.stream = stream
        stream.seek(0, 2)
        size = stream.tell()
        require(1536 <= size <= MAX_MSI_BYTES)
        stream.seek(0)
        h = stream.read(512)
        require(len(h) == 512 and h[:8] == bytes.fromhex('d0cf11e0a1b11ae1') and not any(h[8:24]))
        major, endian, shift, mini = struct.unpack_from('<4H', h, 26)
        require((major, shift) in ((3, 9), (4, 12)) and endian == 0xfffe and mini == 6 and not any(h[34:40]))
        self.block = 1 << shift
        self.count = size // self.block - 1
        require(size % self.block == 0 and self.count > 0)
        ndir, nfat, directory, _, cutoff, mini_start, nmini, extra, nextra = struct.unpack_from('<9I', h, 40)
        width = self.block // 4
        require(cutoff == 4096 and 0 < nfat <= min(self.count, (MAX_MSI_BYTES // self.block + width - 1) // width))
        require(nfat * width >= self.count and nextra == (max(0, nfat - 109) + width - 2) // (width - 1))
        require(nmini * self.block <= 4 << 20 and (ndir == 0 if major == 3 else ndir > 0))

        # The first 109 FAT indices are inline. The last word of each DIFAT sector
        # links to the next. Check counts before allocating anything from the file.
        indices = list(struct.unpack_from('<109I', h, 76))
        extensions = set()
        for _ in range(nextra):
            require(extra not in extensions)
            extensions.add(extra)
            words = struct.unpack(f'<{width}I', self.sector(extra))
            indices.extend(words[:-1])
            extra = words[-1]
        require(extra == END and all(i == FREE for i in indices[nfat:]))
        indices = indices[:nfat]
        self.used = set(indices) | extensions
        require(len(self.used) == nfat + nextra)
        self.fat = b''.join(self.sector(i) for i in indices)
        require(all(u32(self.fat, i * 4) == FAT for i in indices))
        require(all(u32(self.fat, i * 4) == DIFAT for i in extensions))

        entries = self.chain(directory, None, 8 << 20)
        require(len(entries) >= 128 and (not ndir or ndir * self.block == len(entries)))
        require(entries[66] == 5 and entries[80:96] == DATABASE and entries[:22] == 'Root Entry\0'.encode('utf-16le'))
        require(entries[64:66] == b'\x16\x00' and u32(entries, 68) == u32(entries, 72) == FREE)
        self.streams = {}
        # Only streams reachable from the root's sibling tree count. Unallocated
        # directory entries and streams inside embedded files cannot satisfy a check.
        pending, seen = [u32(entries, 76)], {0}
        while pending:
            index = pending.pop()
            if index == FREE:
                continue
            require(index < len(entries) // 128 and index not in seen)
            seen.add(index)
            entry = entries[index * 128:(index + 1) * 128]
            length, kind = struct.unpack_from('<HB', entry, 64)
            require(kind in (1, 2) and 4 <= length <= 64 and not length % 2 and entry[length - 2:length] == b'\0\0')
            pending.extend(struct.unpack_from('<II', entry, 68))
            if kind == 2:
                name = entry[:length - 2].decode('utf-16le')
                require('\0' not in name and name not in self.streams and u32(entry, 76) == FREE)
                self.streams[name] = struct.unpack_from('<IQ', entry, 116)
        self.mini_fat = self.chain(mini_start, nmini * self.block, 4 << 20)
        start, length = struct.unpack_from('<IQ', entries, 116)
        self.mini_data = self.chain(start, length, 64 << 20)
        self.mini_used = set()

    def sector(self, index):
        require(index < self.count)
        self.stream.seek((index + 1) * self.block)
        data = self.stream.read(self.block)
        require(len(data) == self.block)
        return data

    def chain(self, start, size, limit, small=False):
        require(size is None or size <= limit)
        table, used, block = (self.mini_fat, self.mini_used, 64) if small else (self.fat, self.used, self.block)
        data = bytearray()
        while start != END:
            require(start < len(table) // 4 and start not in used and len(data) < (limit if size is None else size))
            used.add(start)
            if small:
                require((start + 1) * block <= len(self.mini_data))
                data.extend(self.mini_data[start * block:(start + 1) * block])
            else:
                data.extend(self.sector(start))
            start = u32(table, start * 4)
        require(size is None or len(data) >= size)
        return bytes(memoryview(data)[:size])

    def read(self, name, limit):
        require(name in self.streams)
        start, size = self.streams[name]
        require(0 < size <= limit)
        return self.chain(start, size, limit, small=size < 4096)

    def table(self, name, limit):
        # MSI table names have a marker followed by packed pairs from a 64-character alphabet.
        alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._'
        ids = [alphabet.index(c) for c in name]
        encoded = ''.join(chr(0x3800 + a + 64 * b) for a, b in zip(ids[::2], ids[1::2]))
        if len(ids) % 2:
            encoded += chr(0x4800 + ids[-1])
        return self.read('\u4840' + encoded, limit)


def check_summary(data):
    require(data[:2] == b'\xfe\xff' and u32(data, 24) == 1 and data[28:44] == SUMMARY)
    pos = u32(data, 44)
    size, count = struct.unpack_from('<II', data, pos)
    require(48 <= pos and pos + size <= len(data) and 0 < count <= 20 and 8 + 8 * count <= size)
    props = {}
    for i in range(count):
        key, offset = struct.unpack_from('<II', data, pos + 8 + i * 8)
        require(key not in props and 8 + 8 * count <= offset <= size - 8)
        props[key] = pos + offset
    # PID_REVNUMBER is the package GUID, PID_PAGECOUNT the minimum MSI version.
    require(9 in props and 14 in props)
    guid, version = props[9], props[14]
    require(u32(data, guid) == 30 and u32(data, guid + 4) == 39 and guid + 47 <= pos + size)
    require(GUID.fullmatch(data[guid + 8:guid + 46]) and data[guid + 46] == 0)
    require(u32(data, version) == 3 and 100 <= u32(data, version + 4) <= 500)


def check_tables(storage):
    pool = storage.table('_StringPool', 4 << 20)
    data = storage.table('_StringData', 32 << 20)
    require(len(pool) >= 8 and not len(pool) % 4)
    width = 3 if u32(pool, 0) & 0x80000000 else 2
    # Validate all string lengths, but retain only offsets. MSI keys and GUIDs
    # are ASCII, so the package's choice of text code page is irrelevant here.
    offsets = array('I', [0])
    pos = 4
    while pos < len(pool):
        length, refs = struct.unpack_from('<HH', pool, pos)
        pos += 4
        if not length and refs:
            length = u32(pool, pos)
            pos += 4
        require(length <= len(data) - offsets[-1])
        offsets.append(offsets[-1] + length)
    require(offsets[-1] == len(data))

    def string(raw, pos):
        index = int.from_bytes(raw[pos:pos + width], 'little')
        require(0 < index < len(offsets))
        # Repeated references to a very long value must not repeatedly copy it.
        return memoryview(data)[offsets[index - 1]:offsets[index]]

    tables = storage.table('_Tables', 128 << 10)
    columns = storage.table('_Columns', 1 << 20)
    props = storage.table('Property', 256 << 10)
    require(not len(tables) % width and not len(columns) % (2 * width + 4) and not len(props) % (2 * width))
    names = set()
    for i in range(0, len(tables), width):
        name = string(tables, i)
        require(0 < len(name) <= 128 and name not in names)
        names.add(name)
    require(b'Property' in names and b'InstallExecuteSequence' in names)
    # MSI stores columns, not rows, contiguously. Require the actual Property
    # schema and records, not just strings found somewhere in the document.
    rows = len(columns) // (2 * width + 4)
    schemas = {b'Property': {}, b'InstallExecuteSequence': {}}
    for i in range(rows):
        table = string(columns, i * width)
        require(len(table) <= 128 and table in names)
        if table not in schemas:
            continue
        number = struct.unpack_from('<H', columns, rows * width + 2 * i)[0] ^ 0x8000
        require(number in (1, 2, 3) and number not in schemas[table])
        schemas[table][number] = string(columns, rows * (width + 2) + i * width)
    require(schemas[b'Property'] == {1: b'Property', 2: b'Value'})
    require(schemas[b'InstallExecuteSequence'] == {1: b'Action', 2: b'Condition', 3: b'Sequence'})
    sequence = storage.table('InstallExecuteSequence', 1 << 20)
    require(not len(sequence) % (2 * width + 2))
    for row in range(len(sequence) // (2 * width + 2)):
        require(0 < len(string(sequence, row * width)) <= 72)
    half = len(props) // 2
    values = {}
    for i in range(0, half, width):
        key = string(props, i)
        if key in (b'ProductCode', b'ProductName', b'ProductVersion', b'Manufacturer'):
            require(key not in values)
            values[key] = string(props, half + i)
    require(len(values) == 4 and all(values.values()) and GUID.fullmatch(values[b'ProductCode']))


def verify_msi(stream):
    """Validate an already-open, seekable private copy. Never reopen the source by name."""
    original = stream.tell()
    try:
        storage = Storage(stream)
        check_summary(storage.read('\x05SummaryInformation', 1 << 20))
        check_tables(storage)
    except (struct.error, UnicodeError, OverflowError) as exc:
        raise ValueError('invalid Windows Installer database') from exc
    finally:
        stream.seek(original)
