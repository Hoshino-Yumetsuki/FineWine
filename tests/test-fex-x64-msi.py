# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline MSI format and argument checks. No Wine, msiexec or third-party documents."""

from contextlib import nullcontext, redirect_stderr
import hashlib
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import runpy
import shutil
from struct import pack, pack_into
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import uuid


HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent / 'scripts/fex-x64'
MSI = runpy.run_path(str(SCRIPTS / 'msi.py'))
verify = MSI['verify_msi']
arguments = MSI['msi_arguments']
FREE, END, FAT = 0xffffffff, 0xfffffffe, 0xfffffffd
CODE = b'{FB50C2CF-AE78-49DA-ACB1-D3178599ACF2}'


def fixture(block=512, width=2):
    """Small synthetic CFB layout for deterministic corruption tests, never executed.

    Sector 0: FAT; 1..n: directory; then miniFAT, root mini-stream and regular
    _StringData. The independent Wine API fixture covers actual MSI serialization.
    """
    def refs(*numbers):
        return b''.join(n.to_bytes(width, 'little') for n in numbers)

    fields = [b'Property', b'Value', b'InstallExecuteSequence', b'Action', b'Condition', b'Sequence',
              b'ProductCode', b'ProductName', b'ProductVersion', b'Manufacturer', CODE, b'Test',
              b'1.0', b'Fixture', b'LaunchConditions', b'x' * 4100]
    summary = (pack('<HHI16xI', 0xfffe, 0, 0, 1) + uuid.UUID('f29f85e0-4ff9-1068-ab91-08002b27b3d9').bytes_le +
               pack('<I6I', 48, 80, 2, 9, 24, 14, 72) + pack('<II', 30, 39) + CODE + b'\0\0' + pack('<II', 3, 200))
    pool = pack('<I', 0x80000000 if width == 3 else 0) + b''.join(pack('<HH', len(v), 1) for v in fields)
    columns = (refs(1, 1, 3, 3, 3) + pack('<5H', 0x8001, 0x8002, 0x8001, 0x8002, 0x8003) +
               refs(1, 2, 4, 5, 6) + pack('<5H', 0xa948, 0x9900, 0xa948, 0x99ff, 0x9102))
    small = [('\x05SummaryInformation', summary),
             ('\u4840\u3f3f\u4577\u446c\u3e6a\u44b2\u482f', pool),
             ('\u4840\u3f7f\u4164\u422f\u4836', refs(1, 3)),
             ('\u4840\u3b3f\u43f2\u4438\u45b1', columns),
             ('\u4840\u4559\u44f2\u4568\u4737', refs(7, 8, 9, 10, 11, 12, 13, 14)),
             ('\u4840\u4452\u45f6\u43e4\u3baf\u423b\u4626\u4237\u421c\u4634\u4468\u4226', refs(15, 0) + pack('<H', 0x8064))]
    directory = bytearray(max(block, 1024))
    n_dir = len(directory) // block
    index = 1 + n_dir
    mini_fat, mini = [], bytearray()

    def entry(i, name, start, size):
        raw = (name + '\0').encode('utf-16le')
        pack_into('<64sHBBIII', directory, i * 128, raw, len(raw), 2 if i else 5, 1,
                  FREE, i + 1 if 0 < i < 7 else FREE, FREE if i else 1)
        pack_into('<IQ', directory, i * 128 + 116, start, size)

    for i, (name, contents) in enumerate(small, 1):
        entry(i, name, len(mini_fat), len(contents))
        mini.extend(contents.ljust((len(contents) + 63) // 64 * 64, b'\0'))
        mini_fat.extend(range(len(mini_fat) + 1, len(mini) // 64))
        mini_fat.append(END)
    entry(0, 'Root Entry', index + 1, len(mini))
    directory[80:96] = uuid.UUID('000c1084-0000-0000-c000-000000000046').bytes_le
    large = b''.join(fields)
    first = index + 1 + (len(mini) + block - 1) // block
    entry(7, '\u4840\u3f3f\u4577\u446c\u3b6a\u45e4\u4824', first, len(large))
    count = first + (len(large) + block - 1) // block
    fat = [FAT, *range(2, index), END, END, *range(index + 2, first), END, *range(first + 1, count), END]
    header = bytearray(block)
    header[:8] = bytes.fromhex('d0cf11e0a1b11ae1')
    pack_into('<5H', header, 24, 0x3e, 3 if block == 512 else 4, 0xfffe, 9 if block == 512 else 12, 6)
    pack_into('<9I', header, 40, 0 if block == 512 else n_dir, 1, 1, 0, 4096, index, 1, END, 0)
    pack_into('<109I', header, 76, 0, *([FREE] * 108))

    def allocation(entries):
        return pack(f'<{len(entries)}I', *entries).ljust(block, b'\xff')

    return (header + allocation(fat) + directory + allocation(mini_fat) + mini.ljust((first - index - 1) * block, b'\0')
            + large.ljust((count - first) * block, b'\0'))


class InstallerTests(unittest.TestCase):
    def test_only_the_fixed_read_only_request_and_silent_mode(self):
        launch = [r'C:\windows\system32\msiexec.exe', '/i', r'Z:\request\input.msi']
        self.assertEqual(arguments([]), launch)
        for flag in ('/qn', '/Quiet', '/QN'):
            self.assertEqual(arguments([flag]), launch + ['/qn'])
        for bad in (None, '', '/qn', [None], [''], ['/qn', '/quiet'], ['/i', 'other.msi'], ['/uninstall'],
                    ['/quiet '], ['/qn\0'], ['-qn'], ['TRANSFORMS=other.mst'], ['APP=value'], ['/log', 'file'],
                    ['/qn', '/x'], [r'C:\windows\system32\cmd.exe']):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                arguments(bad)

    def test_cfb_and_msi_index_widths_and_position_are_independent(self):
        for block in (512, 4096):
            for width in (2, 3):
                with self.subTest(block=block, width=width):
                    stream = BytesIO(fixture(block, width))
                    stream.seek(13)
                    self.assertIsNone(verify(stream))
                    self.assertEqual(stream.tell(), 13)

    def test_large_compound_file_uses_the_extension_chain_without_reading_payload(self):
        # First 109 FAT sectors indexed by the header, one more via DIFAT.
        data = fixture()
        data.extend(b'\xff' * (512 * (109 * 128 + 2) - len(data)))
        pack_into('<I', data, 44, 110)
        pack_into('<II', data, 68, 125, 1)
        pack_into('<109I', data, 76, 0, *range(16, 124))
        pack_into('<109I', data, 512 + 16 * 4, *([FAT] * 109))
        pack_into('<I', data, 512 + 125 * 4, 0xfffffffc)
        pack_into('<I', data, 126 * 512, 124)
        pack_into('<I', data, 127 * 512 - 4, END)
        stream = BytesIO(data)
        with patch.object(stream, 'read', wraps=stream.read) as read:
            verify(stream)
        self.assertLess(sum(c.args[0] for c in read.call_args_list), 128 * 1024)
        for offset, value in [(72, 2), (68, 0), (126 * 512, 16), (127 * 512 - 4, 125)]:
            broken = data.copy()
            pack_into('<I', broken, offset, value)
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                verify(BytesIO(broken))

    def test_oversize_and_short_reads_fail_before_parsing(self):
        stream = BytesIO(fixture())
        with patch.object(stream, 'tell', side_effect=[0, MSI['MAX_MSI_BYTES'] + 1]), \
             patch.object(stream, 'read', side_effect=AssertionError('read oversized package')), self.assertRaises(ValueError):
            verify(stream)
        stream.seek(7)
        with patch.object(stream, 'read', return_value=b''), self.assertRaises(ValueError):
            verify(stream)
        self.assertEqual(stream.tell(), 7)

    def test_extension_or_ole_signature_does_not_make_a_package(self):
        valid = fixture()
        for fake in (b'', b'MZ' + bytes(4094), b'PK\x03\x04' + bytes(4092), valid[:8] + bytes(4088),
                     valid[:512], valid[:-1], valid[:-512], valid[:512] + bytes(len(valid) - 512)):
            with self.subTest(length=len(fake)), self.assertRaises(ValueError):
                verify(BytesIO(fake))
        for kind in ('000c1082', '000c1086', '00000000'):
            data = fixture()
            data[1024 + 80:1024 + 96] = uuid.UUID(kind + '-0000-0000-c000-000000000046').bytes_le
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                verify(BytesIO(data))

    def test_broken_allocation_or_unreachable_metadata_fails_closed(self):
        for offset, value in [(44, 0), (48, 99), (56, 0), (64, FREE), (72, FREE), (76, 1), (512, FREE),
                              (516, 1), (520, 0), (528, 4), (532, 5), (1024 + 76, FREE),
                              (1024 + 128 + 72, 1), (1024 + 128 + 116, 200), (1024 + 128 + 120, FREE),
                              (1024 + 256 + 116, 0), (2048, 0), (2048, END), (2048, 500)]:
            data = fixture()
            pack_into('<I', data, offset, value)
            with self.subTest(offset=offset, value=value), self.assertRaises(ValueError):
                verify(BytesIO(data))

    def test_summary_schema_and_product_are_required_not_just_stream_names(self):
        data = fixture()
        for marker in (MSI['SUMMARY'], b'ProductCode', b'InstallExecuteSequence', b'Property', b'Value', b'Manufacturer'):
            with self.subTest(marker=marker), self.assertRaises(ValueError):
                verify(BytesIO(data.replace(marker, b'!' * len(marker))))
        for index in (data.index(CODE), data.rindex(CODE)):
            broken = data.copy()
            broken[index] = ord('x')
            with self.subTest(index=index), self.assertRaises(ValueError):
                verify(BytesIO(broken))

    def test_structurally_invalid_summary_or_string_pool_is_not_a_package(self):
        # Fixture's mini-stream begins in sector 4. Summary uses the first two
        # mini-sectors, string pool the next two, then tables, columns and properties.
        base = 5 * 512
        for offset, value in [(44, FREE), (48, 127), (52, 200), (64, 9), (72, 31), (76, 33),
                              (124, 0), (128 + 4, 0x0001ffff), (256, 0), (320 + 10, 0), (384, 0)]:
            data = fixture()
            pack_into('<I', data, base + offset, value)
            with self.subTest(offset=offset), self.assertRaises(ValueError):
                verify(BytesIO(data))


class RunnerMSITests(unittest.TestCase):
    """Exercise the real CLI and supervisor with the existing offline runner harness."""
    def setUp(self):
        self.case = runpy.run_path(str(HERE / 'test-fex-x64-runner.py'))['RunnerTests']()
        self.addCleanup(self.case.doCleanups)
        self.case.setUp()
        root = self.case.root
        shutil.copyfile(SCRIPTS / 'msi.py', root / 'msi.py')
        self.source = self.case.base / 'local files' / '私有 $HOME & setup.MSI'
        self.source.parent.mkdir()
        self.source.write_bytes(fixture())
        self.source.chmod(0o400)
        (self.source.parent / 'sidecar.cab').write_bytes(b'not shared')
        # Inspect the request while the supervisor owns it, not the source path.
        (root / 'run-fex').write_text('#!' + sys.executable + '\n' + r'''
import json, os, sys
from pathlib import Path
state, request = map(Path, sys.argv[1:])
package = request / 'input.msi'
info = package.lstat()
assert info.st_nlink == 1 and not info.st_mode & 0o077 and not package.is_symlink()
record = dict(request=str(request), files=sorted(p.name for p in request.iterdir()),
              content=package.read_bytes().hex(), argv=(request / 'argv').read_bytes().decode(),
              options=json.loads((request / 'options').read_bytes()))
with (Path(__file__).parent / 'calls').open('a') as out:
    print(json.dumps(record), file=out)
(state / 'exit-code').write_text('1603\n')
''')
        # Use the actual hello receipt gate, including both copies of the display,
        # so a refusal test cannot pass just because no MSI runner was installed.
        runner = runpy.run_path(str(self.case.runner))
        display = root / 'bin/wsd'
        display.write_bytes(b'fake display')
        app = root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        shutil.copy(display, app)
        self.consumers = runner['INSTALLER_CONSUMERS']
        self.components = set(runner['SETTINGS_COMMON']).union(self.consumers)
        for name in self.components:
            item = root / name
            if not item.exists() or not item.stat().st_size:
                item.parent.mkdir(parents=True, exist_ok=True)
                item.write_bytes(b'fake test component')

        def digest(name):
            return hashlib.sha256((root / name).read_bytes()).hexdigest()

        plan = dict(plan=digest('bin/FineWineRunnerPlan'), settings={name: digest(name) for name in sorted(self.components)})
        self.receipt = root / 'backend.json'
        self.receipt.write_text(json.dumps(dict(fullscreen=digest('bin/wsd'), presentation=plan)))
        self.assertEqual(self.case.query('hello')['features'].count('fex.msi.v1'), 1)

    def test_shared_and_installer_digests_are_all_required(self):
        original = self.receipt.read_bytes()
        for name in sorted(self.components):
            for missing in (True, False):
                with self.subTest(name=name, missing=missing):
                    record = json.loads(original)
                    hashes = record['presentation']['settings']
                    if missing:
                        del hashes[name]
                    else:
                        hashes[name] = '0' * 64
                    self.receipt.write_text(json.dumps(record))
                    self.assertNotIn('fex.msi.v1', self.case.query('hello')['features'])
        self.receipt.write_bytes(original)
        self.assertIn('fex.msi.v1', self.case.query('hello')['features'])

    def test_missing_or_modified_installer_components_cannot_advertise_or_launch(self):
        for name in self.consumers:
            with self.subTest(name=name):
                file = self.case.root / name
                saved = file.read_bytes()
                file.write_bytes(saved + b'changed')
                self.assertNotIn('fex.msi.v1', self.case.query('hello')['features'])
                self.case.call('run-file', '--file', self.source, status=126)
                file.write_bytes(saved)
        self.receipt.unlink()
        self.case.call('run-file', '--file', self.source, status=126)
        self.assertFalse((self.case.root / 'calls').exists())

    def test_single_private_copy_fixed_guest_path_cleanup_and_full_dword(self):
        before = self.source.stat()
        for flags in ([], ['--arg', '/quiet'], ['--arg', '/qn']):
            with self.subTest(flags=flags):
                self.case.call('run-file', '--file', self.source, *flags, '--wait', 'tree',
                               '--result', self.case.result, status=1603 & 0xff)
                call = self.case.calls()[-1]
                self.assertEqual(call['files'], ['argv', 'cwd', 'input.msi', 'options'])
                self.assertEqual(call['argv'], '\0'.join(arguments(flags[1:])) + '\0')
                self.assertEqual(call['content'], fixture().hex())
                self.assertNotIn(str(self.source.parent), str(call['options']))
                self.assertFalse(call['options'].get('gameCandidate', False))
                self.assertFalse(Path(call['request']).exists())
                result = json.loads(self.case.result.read_bytes())
                self.assertEqual((result['status'], result['exitCode'], result['exitCodeHex']),
                                 ('exited', 1603, '0x00000643'))
                self.assertEqual(self.source.read_bytes(), fixture())
                self.assertEqual(self.source.stat().st_mtime_ns, before.st_mtime_ns)

    def test_unsafe_sources_and_second_verbs_never_reach_backend(self):
        base = self.source.parent
        (base / 'link.msi').symlink_to(self.source)
        (base / 'directory.msi').mkdir()
        os.mkfifo(base / 'pipe.msi')
        (base / 'renamed.msi').write_bytes(b'MZ' + bytes(4094))
        (base / 'truncated.msi').write_bytes(fixture()[:2048])
        (base / 'setup.mst').write_bytes(fixture())
        for name in ('link.msi', 'directory.msi', 'pipe.msi', 'renamed.msi', 'truncated.msi', 'setup.mst'):
            with self.subTest(name=name):
                self.case.call('run-file', '--file', base / name, status=126)
        self.case.call('run-file', '--file', 'relative.msi', status=126)
        self.case.call('run-file', '--file', self.source, '--arg', '/x', status=126)
        self.case.call('launch', '--path', r'C:\other.msi', status=126)
        policy = self.case.base / f'finewine-fex-launch-{uuid.uuid4()}.json'
        policy.write_text(json.dumps(dict(isCommand=False, arguments=[], environment=[])))
        policy.chmod(0o600)
        self.case.call('run-file', '--file', self.source, '--launch-policy', policy, status=126)
        self.assertFalse((self.case.root / 'calls').exists())
        self.assertFalse(list(self.case.state.glob('request-*')))

    def test_installer_capability_does_not_add_a_general_msiexec_tool(self):
        for key in ('msiexec', 'msiexec.exe', MSI['MSIEXEC'], MSI['PACKAGE']):
            with self.subTest(key=key):
                self.case.call('tool', '--tool', key, status=126)
        self.case.call('tool', '--tool', 'settings', '--file', self.source, status=127)
        self.case.call('tool', '--tool', 'appsfeatures', '--arg', '/i', status=127)
        self.assertFalse((self.case.root / 'calls').exists())


class ReadOnlyMountTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.session = runpy.run_path(str(SCRIPTS / 'run-fex'))['session']
        self.state, self.request, self.scratch = [self.root / s for s in ('state', 'request', 'scratch')]
        for folder in (self.state, self.request, self.scratch):
            folder.mkdir(mode=0o700)
        shutil.copyfile(SCRIPTS / 'msi.py', self.root / 'msi.py')
        (self.root / 'verify-images.py').write_text('def verify(*a, **kw): pass\ndef pe(*a, **kw): pass\n')
        (self.request / 'input.msi').write_bytes(fixture())
        (self.request / 'argv').write_bytes(('\0'.join(arguments(['/qn'])) + '\0').encode())
        (self.request / 'options').write_text(json.dumps(dict(graphics=False, registry='', fex=[], dpi=96,
            retinaMode=False, renderPercent=100, debugChannels='-all', probe=False, locale={'LANG': 'en_US.UTF-8'})))
        self.process = Mock(return_value=nullcontext(SimpleNamespace(poll=lambda: 0, returncode=0)))

    def launch(self):
        with patch.dict(self.session.__globals__, ROOT=self.root, process=self.process, prepare_fonts=Mock(),
                        publish_exit=Mock(), prepare_locale=Mock(return_value={}), prepare_timezone=Mock(return_value={})), \
             redirect_stderr(StringIO()):
            self.session(self.state, self.request, self.scratch, 0)

    def test_request_is_read_only_and_no_guest_exe_copy_is_planned(self):
        self.launch()
        self.process.assert_called_once()
        command, env = self.process.call_args.args[:2]
        self.assertEqual([s for s in env['FEXDARWIN_BIND'].split(';') if s.startswith('/request=')],
                         [f'/request={self.request}:ro'])
        self.assertNotIn('input.msi', str(command))
        self.assertFalse((self.state / 'home/prefix/drive_c/FineWineInput').exists())

    def test_backend_rechecks_the_staged_package(self):
        (self.request / 'input.msi').write_bytes(b'not a database')
        with self.assertRaises(ValueError):
            self.launch()
        self.process.assert_not_called()

    def test_backend_rejects_conflicting_files_before_launch(self):
        for name in ('input.exe', 'driver', 'architecture', 'windows.env'):
            extra = self.request / name
            extra.write_bytes(b'MZ')
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.launch()
            extra.unlink()
        self.process.assert_not_called()

    def test_backend_rejects_linked_packages_even_with_valid_contents(self):
        package = self.request / 'input.msi'
        other = self.root / 'sibling.msi'
        os.link(package, other)
        with self.assertRaises(ValueError):
            self.launch()
        package.unlink()
        package.symlink_to(other)
        with self.assertRaises((ValueError, OSError)):
            self.launch()
        self.process.assert_not_called()

    def test_backend_rejects_changed_argv_instead_of_reinterpreting_it(self):
        argv = self.request / 'argv'
        good = argv.read_bytes()
        for bad in (good[:-1], good + b'\0', good + b'TRANSFORMS=other.mst\0', good.replace(b'/i', b'/x'),
                    good.replace(b'input.msi', b'other.msi'), good.replace(b'msiexec.exe', b'cmd.exe'), bytes(1025)):
            argv.write_bytes(bad)
            with self.subTest(length=len(bad)), self.assertRaises(ValueError):
                self.launch()
        self.process.assert_not_called()


if __name__ == '__main__':
    unittest.main()
