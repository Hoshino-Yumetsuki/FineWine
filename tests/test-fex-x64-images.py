"""Static image checks. Synthetic images stay in memory; no guest code is run."""

import importlib.util
import os
from pathlib import Path
from struct import pack, pack_into
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('verify_images', REPO / 'scripts/fex-x64/verify-images.py')
images = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(images)


def elf(machine):
    data = bytearray(120)
    data[:7] = b'\x7fELF\x02\x01\x01'
    pack_into('<HHIQQ', data, 16, 3, machine, 1, 0, 64)
    pack_into('<HHH', data, 52, 64, 56, 1)
    pack_into('<IIQQQQQQ', data, 64, 1, 5, 0, 0, 0, 120, 120, 4096)
    return data


BASE = 0x180000000
OPT = 0x98
CONFIG = 0x240  # RVA 0x1040 in section 1
DVRT = 0x420    # RVA 0x3020 in section 2


def pe(machine=0x8664):
    data = bytearray(0x600)
    data[:2] = b'MZ'
    pack_into('<I', data, 60, 0x80)
    pack_into('<4sHH12xHH', data, 0x80, b'PE\0\0', machine, 2, 240, 0x2022)
    pack_into('<H', data, OPT, 0x20b)
    pack_into('<Q', data, OPT + 24, BASE)
    pack_into('<II', data, OPT + 56, 0x4000, 0x200)
    pack_into('<I', data, OPT + 108, 16)
    pack_into('<II', data, OPT + 192, 0x1040, 232)
    pack_into('<8sIIII', data, OPT + 240, b'.rdata', 512, 0x1000, 512, 0x200)
    pack_into('<8sIIII', data, OPT + 280, b'.reloc', 512, 0x3000, 512, 0x400)
    pack_into('<I', data, CONFIG, 232)
    return data


def relocated(version, symbol, by_va=False):
    data = pe()
    if by_va:
        pack_into('<Q', data, CONFIG + 192, BASE + 0x3020)
    else:
        pack_into('<IH', data, CONFIG + 224, 0x20, 2)
    # An unrelated record with a payload precedes the one under test.
    body = b''
    for code in (3, symbol):
        if version == 1:
            body += pack('<QI', code, 8)
        else:
            body += pack('<IIQII4x', 28, 8, code, 0, 0)
        body += pack('<II', 0x1000, 8)
    pack_into('<II', data, DVRT, version, len(body))
    data[DVRT + 8:DVRT + 8 + len(body)] = body
    return data


class ImageTests(unittest.TestCase):
    def test_elf_roles_and_extensionless_loader(self):
        for name, role, machine in [('FEX', 'fex', 183), ('FEXServer', 'fex', 183),
                                    ('wine', 'wine', 62), ('wineserver', 'wine', 62),
                                    ('ntdll.so', images.UNIX, 62), ('wine-preloader', images.UNIX, 62),
                                    ('unexpected', images.UNIX, 62)]:
            with self.subTest(name=name):
                self.assertEqual(images.check_image(name, role, elf(machine)), 1)
                with self.assertRaisesRegex(ValueError, 'e_machine'):
                    images.check_image(name, role, elf(62 if machine == 183 else 183))

    def test_truncated_and_non_elf_images(self):
        for data in (b'', b'#!/bin/sh', elf(62)[:64], elf(62)[:-1]):
            with self.assertRaises(ValueError):
                images.check_image('ntdll.so', images.UNIX, data)
        for offset in (4, 5, 6):
            data = elf(62)
            data[offset] = 0
            with self.assertRaises(ValueError):
                images.elf(data, 62)

    def test_archives_are_not_images(self):
        for role in (images.UNIX, images.WINDOWS):
            self.assertEqual(images.check_image('libwine.a', role, b'!<arch>\n'), 0)

    def test_pe_machine_magic_and_suffixes(self):
        for suffix in ('dll', 'EXE', 'sYs', 'drv'):
            with self.subTest(suffix=suffix):
                self.assertEqual(images.check_image('a.' + suffix, images.WINDOWS, pe()), 1)
                with self.assertRaises(ValueError):
                    images.check_image('a.' + suffix, images.WINDOWS, b'not an image')
        for machine in (0x14c, 0xaa64, 0xa641, 0xa64e):
            with self.assertRaisesRegex(ValueError, 'AMD64'):
                images.check_image('extra.ocx', images.WINDOWS, pe(machine))
        data = pe()
        pack_into('<H', data, OPT, 0x10b)
        with self.assertRaisesRegex(ValueError, 'PE32'):
            images.pe(data)

    def test_chpe_even_with_amd64_header(self):
        data = pe()
        pack_into('<Q', data, CONFIG + 200, 1 << 32)
        with self.assertRaisesRegex(ValueError, 'CHPE'):
            images.pe(data)

    def test_arm64x_in_later_record_both_locators_and_versions(self):
        for version in (1, 2):
            for by_va in (False, True):
                with self.subTest(version=version, by_va=by_va):
                    images.pe(relocated(version, 4, by_va))
                    with self.assertRaisesRegex(ValueError, 'ARM64X'):
                        images.pe(relocated(version, 6, by_va))

    def test_malformed_directories_and_records_fail_closed(self):
        for offset, value in [(60, 0xffffffff), (OPT + 108, 17), (OPT + 192, 0x11ff),
                              (CONFIG, 4096), (CONFIG + 224, 511), (CONFIG + 228, 3),
                              (DVRT, 3), (DVRT + 4, 0xffffffff), (DVRT + 8, 0),
                              (DVRT + 12, 0xffffffff)]:
            data = relocated(2, 4)
            pack_into('<I', data, offset, value)
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                images.pe(data)
        for end in (0, 63, OPT, OPT + 240, DVRT, 0x5ff):
            with self.assertRaises(ValueError):
                images.pe(pe()[:end])

    def test_other_wine_architectures_and_missing_system_images(self):
        for extra in ('aarch64-unix', 'arm64ec-windows', 'arm64-windows', 'i386-unix', 'i386-windows'):
            with self.assertRaisesRegex(ValueError, extra):
                images.check_architectures([images.UNIX, images.WINDOWS, extra])
        for name in ('ntdll.dll', 'kernel32.dll', 'kernelbase.dll', 'wineboot.exe',
                     'services.exe', 'winedevice.exe', 'ntoskrnl.exe'):
            with patch('os.listdir', return_value=list(images.SYSTEM_PE - {name})):
                with self.assertRaisesRegex(ValueError, name):
                    images.scan(-1, images.WINDOWS, images.SYSTEM_PE)


class UbuntuWineHQTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The downloaded build tree is intentionally not in source control.
        explicit = os.environ.get('FEX_X64_TEST_ROOT')
        if not explicit:
            raise unittest.SkipTest('set FEX_X64_TEST_ROOT to an unpacked Ubuntu/WineHQ data tree')
        cls.root = Path(explicit)

    def test_unmodified_distribution(self):
        unix, windows = images.verify(self.root)
        self.assertGreater(unix, 1)
        self.assertGreater(windows, len(images.SYSTEM_PE))

    def test_link_to_valid_elf_is_not_followed(self):
        # Even this harmless WineHQ alias must not be opened as an image.
        root = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.addCleanup(os.close, root)
        with images.directory(root, 'opt/wine-devel/bin') as folder:
            self.assertEqual(os.readlink('wineboot', dir_fd=folder), 'wine')
            with self.assertRaises(OSError):
                images.check_file(folder, 'wineboot', 'wine')


if __name__ == '__main__':
    unittest.main()
