"""Static Darwin host and Wine image checks. No inspected code is run."""

import hashlib
import importlib.util
import json
import runpy
import os
from pathlib import Path
from struct import pack, pack_into
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('verify_images', REPO / 'scripts/fex-x64/verify-images.py')
images = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(images)


def dylib(path, command=0xc, offset=24):
    size = (offset + len(path) + 1 + 7) & ~7
    header = pack('<III', command, size, offset)
    return (header.ljust(offset, b'\0') + path).ljust(size, b'\0')


def macho(*imports, cpu=0x0100000c, kind=2, platform=1):
    # One executable __TEXT page, LC_BUILD_VERSION and LC_MAIN or LC_ID_DYLIB.
    text = pack('<II16sQQQQIIII', 0x19, 72, b'__TEXT', 0x100000000, 4096, 0, 4096, 5, 5, 0, 0)
    version = pack('<6I', 0x32, 24, platform, 0x0f0000, 0x0f0000, 0)
    identity = dylib(b'@rpath/libtest.dylib', 0xd) if kind == 6 else pack('<IIQQ', 0x80000028, 24, 0x800, 0)
    commands = text + version + identity + b''.join(imports)
    header = pack('<8I', 0xfeedfacf, cpu, 0, kind, 3 + len(imports), len(commands), 0, 0)
    return bytearray(header + commands).ljust(4096, b'\0')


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


def pe32():
    data = pe(0x14c)
    pack_into('<H', data, OPT, 0x10b)
    pack_into('<II', data, OPT + 24, 0x2000, 0x400000)
    pack_into('<I', data, OPT + 92, 16)
    pack_into('<II', data, OPT + 176, 0x1040, 144)
    pack_into('<I', data, CONFIG, 144)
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
    def test_thin_arm64_macos_executable(self):
        data = macho(dylib(b'/usr/lib/libSystem.B.dylib'), dylib(b'@rpath/IOKit.framework/IOKit'))
        data.extend(b'Hypervisor.framework Virtualization.framework')  # not dependencies
        self.assertEqual(images.check_image('fexdarwin-run', 'fex', data), 1)
        for bad in (b'', b'#!/bin/sh', elf(183), macho(cpu=0x01000007), macho(kind=6),
                    macho(platform=2), b'\xca\xfe\xba\xbe' + data[4:], data[:31], data[:150]):
            with self.assertRaises(ValueError):
                images.check_image('fexdarwin-run', 'fex', bad)

    def test_forbidden_macho_imports(self):
        for cmd in (0xc, 0x10, 0x80000018, 0x8000001f, 0x20, 0x80000023):
            for path in (b'/System/Library/Frameworks/Virtualization.framework/Versions/A/Virtualization',
                         b'@rpath/Hypervisor.framework/Hypervisor', b'@loader_path/libHypervisor.dylib'):
                with self.subTest(cmd=cmd, path=path), self.assertRaisesRegex(ValueError, 'Virtualization|Hypervisor'):
                    images.macho(macho(dylib(b'/usr/lib/libSystem.B.dylib'), dylib(path, cmd, 28)))

    def test_invalid_macho_load_commands(self):
        # Bad counts, alignment, lengths, non-executable segment, platform tools and entry point.
        for offset, value in [(16, 2), (16, 4), (20, 0xffffffff), (36, 0), (36, 71), (36, 4096),
                              (32 + 60, 1), (104, 0), (104 + 20, 1), (128, 0), (128 + 8, 4096)]:
            data = macho()
            pack_into('<I', data, offset, value)
            with self.subTest(offset=offset, value=value), self.assertRaises(ValueError):
                images.macho(data)
        for cmd in (pack('<II', 0xc, 8), pack('<III12x', 0xc, 24, 24),
                    pack('<III12x8s', 0xc, 32, 24, b'non-null'), pack('<III12x', 0xc, 24, 8)):
            with self.assertRaises(ValueError):
                images.macho(macho(cmd))

    def test_macho_dylib_needs_its_own_id(self):
        data = macho(kind=6)
        images.macho(data, dylib=True)
        pack_into('<I', data, 128, 0xc)  # an import isn't LC_ID_DYLIB
        with self.assertRaisesRegex(ValueError, 'dylib ID'):
            images.macho(data, dylib=True)

    def test_elf_roles_and_extensionless_loader(self):
        for name, role in [('wine', 'wine'), ('wineserver', 'wine'), ('wine', images.UNIX),
                           ('ntdll.so', images.UNIX), ('wine-preloader', images.UNIX), ('unexpected', images.UNIX)]:
            with self.subTest(name=name):
                self.assertEqual(images.check_image(name, role, elf(62)), 1)
                with self.assertRaisesRegex(ValueError, 'e_machine'):
                    images.check_image(name, role, elf(183))

    def test_truncated_and_non_elf_images(self):
        for data in (b'', b'#!/bin/sh', elf(62)[:64], elf(62)[:-1]):
            with self.assertRaises(ValueError):
                images.check_image('ntdll.so', images.UNIX, data)
        for offset in (4, 5, 6):
            data = elf(62)
            data[offset] = 0
            with self.assertRaises(ValueError):
                images.elf(data)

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

    def test_wow64_machine_load_config_and_relocations(self):
        for data, reason in [(pe(), 'i386'), (pe(0x14c), 'PE32'), (pe32()[:-1], 'section')]:
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, reason):
                images.check_image('extra.dll', images.WOW64, data)
        data = pe32()
        pack_into('<I', data, CONFIG + 124, 0x400100)
        with self.assertRaisesRegex(ValueError, 'CHPE'):
            images.check_image('extra.dll', images.WOW64, data)
        for version in (1, 2):
            data = pe32()
            if version == 1:
                pack_into('<I', data, CONFIG + 120, 0x403020)
                record = pack('<II', 6, 0)
            else:
                pack_into('<IH', data, CONFIG + 136, 0x20, 2)
                record = pack('<IIIII', 20, 0, 6, 0, 0)
            pack_into('<II', data, DVRT, version, len(record))
            data[DVRT + 8:DVRT + 8 + len(record)] = record
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, 'ARM64X'):
                images.check_image('extra.dll', images.WOW64, data)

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

    def test_other_wine_architectures(self):
        for extra in ('aarch64-unix', 'arm64ec-windows', 'arm64-windows', 'i386-unix', 'i386-windows'):
            with self.assertRaisesRegex(ValueError, extra):
                images.check_architectures([images.UNIX, images.WINDOWS, extra])


class LayoutTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fex-darwin-images-')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.host = self.root / 'bin/fexdarwin-run'
        self.host.parent.mkdir()
        self.host.write_bytes(macho())
        self.host.chmod(0o755)
        wine = self.root / 'opt/wine-devel'
        self.bin = wine / 'bin'
        self.unix = wine / 'lib/wine/x86_64-unix'
        self.windows = wine / 'lib/wine/x86_64-windows'
        for folder in (self.bin, self.unix, self.windows):
            folder.mkdir(parents=True)
        for path in (self.bin / 'wine', self.bin / 'wineserver', self.unix / 'wine',
                     self.unix / 'wine-preloader', self.unix / 'ntdll.so'):
            path.write_bytes(elf(62))
            path.chmod(0o755)
        for name in images.SYSTEM_PE:
            (self.windows / name).write_bytes(pe())

    def test_required_images(self):
        self.assertEqual(images.verify(self.root), (3, len(images.SYSTEM_PE)))
        for folder, names in [(self.bin, ['wine', 'wineserver']), (self.unix, ['ntdll.so', 'wine', 'wine-preloader']),
                              (self.windows, ['ntdll.dll', 'kernel32.dll', 'kernelbase.dll', 'wineboot.exe',
                                              'services.exe', 'winedevice.exe', 'ntoskrnl.exe'])]:
            for name in names:
                path = folder / name
                missing = path.rename(self.root / 'missing')
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                    images.verify(self.root)
                missing.rename(path)

    def test_wow64_needs_explicit_build_and_both_windows_architectures(self):
        child = self.windows.parent / 'i386-windows'
        child.mkdir()
        for name in images.WOW64_PE:
            (child / name).write_bytes(pe32())
        with self.assertRaisesRegex(ValueError, 'i386-windows'):
            images.verify(self.root)
        manifest = runpy.run_path(str(REPO / 'scripts/fex-x64/build.py'))['graphics_manifest']
        manifest(self.root, False, wow64=True)
        with self.assertRaisesRegex(ValueError, 'wow64cpu.dll'):
            images.verify(self.root)
        for name in images.WOW64_HOST:
            (self.windows / name).write_bytes(pe())
        images.verify(self.root)
        for name, data, reason in [(child / 'ntdll.dll', pe(), 'i386'),
                                   (self.windows / 'wow64.dll', pe32(), 'AMD64')]:
            original = name.read_bytes()
            name.write_bytes(data)
            with self.subTest(path=name), self.assertRaisesRegex(ValueError, reason):
                images.verify(self.root)
            name.write_bytes(original)
        (child / 'kernel32.dll').unlink()
        with self.assertRaisesRegex(ValueError, 'kernel32.dll'):
            images.verify(self.root)
        (child.parent / 'i386-unix').mkdir()
        with self.assertRaisesRegex(ValueError, 'i386-unix'):
            images.verify(self.root)

    def test_required_files_are_parsed_not_just_present(self):
        for path, bad, reason in [
            (self.host, macho(dylib(b'@rpath/Hypervisor.framework/Hypervisor')), 'Hypervisor'),
            (self.unix / 'wine', b'#!/bin/sh', 'ELF64'),
            (self.unix / 'wine-preloader', elf(183), 'EM_X86_64'),
            (self.windows / 'winedevice.exe', pe(0xaa64), 'AMD64'),
            (self.windows / 'ntoskrnl.exe', relocated(2, 6), 'ARM64X'),
        ]:
            original = path.read_bytes()
            path.write_bytes(bad)
            with self.subTest(name=path.name), self.assertRaisesRegex(ValueError, reason):
                images.verify(self.root)
            path.write_bytes(original)

    def test_host_must_be_a_regular_executable(self):
        self.host.chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'executable'):
            images.verify(self.root)
        self.host.chmod(0o755)
        target = self.host.rename(self.root / 'real-host')
        with self.assertRaisesRegex(ValueError, 'fexdarwin-run'):
            images.verify(self.root)
        self.host.symlink_to(target)
        with self.assertRaises(ValueError):
            images.verify(self.root)

    def voile_aliases(self):
        (self.bin / 'wine').unlink()
        (self.unix / 'wine-preloader').rename(self.unix / 'wine64-preloader')
        aliases = {self.bin / 'wine': '../lib/wine/x86_64-unix/wine',
                   self.unix / 'wine-preloader': 'wine64-preloader', self.unix / 'wine64': 'wine'}
        for path, target in aliases.items():
            path.symlink_to(target)
        return aliases

    def test_only_exact_voile_aliases_in_their_own_directories(self):
        aliases = self.voile_aliases()
        self.assertEqual(images.verify(self.root), (3, len(images.SYSTEM_PE)))
        for path, target in aliases.items():
            # Even equivalent spellings are not on the allowlist.
            path.unlink()
            path.symlink_to('./' + target)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'alias target'):
                images.verify(self.root)
            path.unlink()
            path.symlink_to(target)
        (self.unix / 'nested').mkdir()
        for path in (self.bin / 'wine64', self.unix / 'other', self.unix / 'nested/wine64', self.windows / 'wine64'):
            path.symlink_to('wine')
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'unexpected link'):
                images.verify(self.root)
            path.unlink()

    def test_alias_targets_must_be_real_x64_elf_files(self):
        links = self.voile_aliases()
        for link in links:
            fd = os.open(link.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                with self.assertRaises(OSError):
                    images.check_file(fd, link.name, 'wine')
            finally:
                os.close(fd)
        for name in ('wine', 'wine64-preloader'):
            path = self.unix / name
            original = path.rename(self.root / name)
            with self.assertRaises(ValueError):
                images.verify(self.root)
            path.symlink_to(original)
            with self.assertRaises(ValueError):
                images.verify(self.root)
            path.unlink()
            path.write_bytes(elf(183))
            with self.assertRaisesRegex(ValueError, 'EM_X86_64'):
                images.verify(self.root)
            original.replace(path)

    def graphics(self):
        files = {
            'bin/wsd': macho(), 'bin/FineWineRunnerPlan': macho(),
            'graphics/bin/virgl_test_server': macho(),
            'graphics/libexec/virgl_render_server': macho(),
            'graphics/lib/libepoxy.0.dylib': macho(kind=6),
            'graphics/lib/libvirglrenderer.1.dylib': macho(kind=6),
            'graphics/dxmt-native.framework/Versions/A/dxmt-native': macho(kind=6),
            'windows/d3d11.dll': pe(),
            'windows/dxgi.dll': pe(),
        }
        for name, data in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            if path.name in ('wsd', 'FineWineRunnerPlan', 'virgl_test_server', 'virgl_render_server'):
                path.chmod(0o755)
        (self.unix / 'nptunix.so').write_bytes(elf(62))
        (self.windows / 'nptunix.dll').write_bytes(pe())
        self.build = runpy.run_path(str(REPO / 'scripts/fex-x64/build.py'))
        self.neptune = self.build['neptune_bridge'](self.root)
        self.neptune.update({name: hashlib.sha256(files['windows/' + name]).hexdigest()
                             for name in ('d3d11.dll', 'dxgi.dll')})
        self.build['graphics_manifest'](self.root, False, neptune=self.neptune)
        return files

    def test_graphics_required_files_and_architectures(self):
        files = self.graphics()
        images.verify(self.root, graphics=True)
        for name, data in files.items():
            path = self.root / name
            missing = path.rename(self.root / 'missing')
            with self.subTest(missing=name), self.assertRaisesRegex(ValueError, path.name):
                images.verify(self.root, graphics=True)
            missing.rename(path)
            if name.startswith('windows/'):
                bad, reason = relocated(1, 6), 'ARM64X'
            elif name.startswith(('graphics/lib/', 'graphics/dxmt-native.framework/')):
                bad, reason = macho(cpu=0x01000007, kind=6), 'ARM64'
            else:
                bad, reason = macho(dylib(b'@rpath/Virtualization.framework/Virtualization')), 'Virtualization'
            path.write_bytes(bad)
            with self.subTest(wrong_image=name), self.assertRaisesRegex(ValueError, reason):
                images.verify(self.root, graphics=True)
            path.write_bytes(data)

    def test_neptune_requires_both_verified_clients_and_their_wine_bridge(self):
        self.graphics()
        record = self.root / 'backend.json'
        config = json.loads(record.read_bytes())
        self.assertEqual(config['neptune'], self.neptune)
        for path in (self.root / 'windows/d3d11.dll', self.root / 'windows/dxgi.dll',
                     self.windows / 'nptunix.dll', self.unix / 'nptunix.so'):
            saved = path.read_bytes()
            path.write_bytes(saved + b'old build')
            # Even before packaging, recomputing the manifest must not bless the wrong file.
            self.build['graphics_manifest'](self.root, False, neptune=self.neptune)
            with self.subTest(stale=path), self.assertRaisesRegex(ValueError, path.name + '.*Neptune'):
                images.verify(self.root, graphics=True)
            path.unlink()
            with self.subTest(missing=path), self.assertRaisesRegex(ValueError, path.name):
                images.verify(self.root, graphics=True)
            original = self.root / 'original'
            original.write_bytes(saved)
            path.symlink_to(original)
            with self.subTest(link=path), self.assertRaisesRegex(ValueError, path.name):
                images.verify(self.root, graphics=True)
            path.unlink()
            original.rename(path)
        images.verify(self.root, graphics=True)
        for bad in (None, {}, {**self.neptune, 'nptunix.so': None}, {**self.neptune, 'extra': 'abc'}):
            record.write_text(json.dumps(dict(config, neptune=bad)))
            with self.assertRaisesRegex(ValueError, 'invalid Neptune'):
                images.verify(self.root, graphics=True)
        record.unlink()
        with self.assertRaisesRegex(ValueError, 'invalid Neptune'):
            images.verify(self.root, graphics=True)

    def test_optional_d3d12_requires_a_matched_native_host_and_client(self):
        self.graphics()
        vtest = self.root / 'graphics/bin/virgl_test_server'
        worker = self.root / 'graphics/libexec/virgl_render_server'
        client = self.root / 'windows/d3d12.dll'
        host = self.root / 'graphics/dxmt-native.framework/Versions/A/dxmt-native'
        probe = self.root / 'probes/fex-x64-d3d12.exe'
        probe.parent.mkdir(exist_ok=True)
        probe.write_bytes(pe())
        client.write_bytes(pe())
        with self.assertRaisesRegex(ValueError, 'without matching'):
            images.verify(self.root, graphics=True)
        self.neptune['d3d12.dll'] = hashlib.sha256(pe()).hexdigest()
        manifest = self.build['graphics_manifest']
        client.write_bytes(pe() + b'stale before packaging')
        manifest(self.root, True, neptune=self.neptune)
        with self.assertRaisesRegex(ValueError, 'd3d12.dll.*D3D12 build'):
            images.verify(self.root, graphics=True)
        client.write_bytes(pe())
        images.verify(self.root, graphics=True)
        record = self.root / 'backend.json'
        metadata = json.loads(record.read_bytes())
        del metadata['d3d12']['virgl_render_server']
        record.write_text(json.dumps(metadata))
        with self.assertRaisesRegex(ValueError, 'invalid D3D12 build'):
            images.verify(self.root, graphics=True)
        manifest(self.root, True, neptune=self.neptune)
        for path, replacement, error in ((vtest, macho() + b'older vtest', 'D3D12 build'),
                                          (worker, macho() + b'older worker', 'D3D12 build'),
                                          (host, macho(kind=6) + b'mismatch', 'D3D12 build'),
                                          (client, pe() + b'mismatch', 'D3D12 build'),
                                          (client, relocated(1, 6), 'ARM64X'), (probe, relocated(1, 6), 'ARM64X')):
            saved = path.read_bytes()
            path.write_bytes(replacement)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, error):
                images.verify(self.root, graphics=True)
            path.write_bytes(saved)
        client.unlink()
        with self.assertRaisesRegex(ValueError, 'd3d12.dll'):
            images.verify(self.root, graphics=True)
        record = self.root / 'backend.json'
        for bad in (None, True, {'d3d12.dll': 'wrong'}, {'d3d12.dll': None, 'dxmt-native': None}):
            record.write_text(json.dumps({'d3d12': bad}))
            with self.assertRaisesRegex(ValueError, 'invalid D3D12'):
                images.verify(self.root, graphics=True)
        manifest(self.root, False, neptune=self.neptune)
        images.verify(self.root, graphics=True)

    def test_graphics_rejects_x64_directory_and_wrong_library_type(self):
        self.graphics()
        foreign = self.root / 'graphics/x86_64'
        foreign.mkdir()
        with self.assertRaisesRegex(ValueError, 'graphics/x86_64'):
            images.verify(self.root, graphics=True)
        foreign.rmdir()
        path = self.root / 'graphics/lib/libepoxy.0.dylib'
        path.write_bytes(macho())
        with self.assertRaisesRegex(ValueError, 'dynamic library'):
            images.verify(self.root, graphics=True)
        path.write_bytes(macho(dylib(b'@rpath/Hypervisor.framework/Hypervisor'), kind=6))
        with self.assertRaisesRegex(ValueError, 'Hypervisor'):
            images.verify(self.root, graphics=True)


class DarwinWineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The downloaded build tree is intentionally not in source control.
        explicit = os.environ.get('FEX_X64_TEST_ROOT')
        if not explicit:
            raise unittest.SkipTest('set FEX_X64_TEST_ROOT to a staged Darwin FEX + Wine root')
        cls.root = Path(explicit)

    def test_unmodified_distribution(self):
        unix, windows = images.verify(self.root)
        self.assertGreater(unix, 1)
        self.assertGreater(windows, len(images.SYSTEM_PE))

    def test_staged_graphics(self):
        if not os.path.lexists(self.root / 'graphics'):
            self.skipTest('no graphics tree in the supplied root')
        images.verify(self.root, graphics=True)


if __name__ == '__main__':
    unittest.main()
