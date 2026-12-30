#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline seed CLI contracts: copied runner/run-vm, synthetic HOME and fake mke2fs."""

import fcntl
import json
import os
from pathlib import Path
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import uuid


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
FAKE_MKFS = r'''
import fcntl, json, os, stat, struct, sys
from pathlib import Path

root = Path(__file__).parent
assert sys.argv[1:-2] == ['-q', '-t', 'ext4', '-m', '0', '-b', '4096', '-F', '-d']
payload, image = (Path(p).resolve() for p in sys.argv[-2:])
state = image.parent.parent
assert image.parent == payload.parent and image.name != 'state.raw'
assert not os.path.lexists(state / 'state.raw')
assert (state / 'runner.owner').is_file()
with_lock = os.open(state, os.O_RDONLY | os.O_DIRECTORY)
try:
    fcntl.flock(with_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    pass
else:
    raise AssertionError('mkfs ran outside the runner lock')
os.close(with_lock)
files = {}
for item in payload.rglob('*'):
    info = item.lstat()
    assert stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)
    files[str(item.relative_to(payload))] = [stat.S_IMODE(info.st_mode),
        None if item.is_dir() else item.read_bytes().hex()]
(root / 'record').write_text(json.dumps([image.stat().st_size, files]))
mode = (root / 'mode').read_text()
if mode == 'fail':
    sys.exit(42)
if mode == 'empty':
    sys.exit(0)
# A sparse synthetic superblock only, never a real filesystem.
sb = bytearray(1024)
struct.pack_into('<I', sb, 4, image.stat().st_size // 4096)
struct.pack_into('<I', sb, 24, 2)
struct.pack_into('<H', sb, 56, 0xef53)
struct.pack_into('<I', sb, 96, 0x40)
with image.open('r+b') as f:
    f.seek(1024)
    f.write(sb)
if mode == 'race':
    (state / 'state.raw').write_bytes(b'other initializer')
if mode == 'owner':
    (state / 'runner.owner').write_bytes(b'changed owner')
if mode == 'wrong-size':
    with image.open('r+b') as f:
        f.truncate(2048)
'''


class SeedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.home = self.base / 'home'
        self.root = self.base / 'Installed FEX'
        self.prefix = self.base / 'new prefix'
        self.source = self.base / 'apps' / 'Orchard 示例'
        for directory in (self.home, self.root, self.prefix, self.source):
            directory.mkdir(parents=True)
        for name in ('seed.py', 'runner.py', 'run-vm'):
            shutil.copy(SCRIPTS / name, self.root)
        self.tool = self.root / 'fake mke2fs'
        self.tool.write_text('#!' + sys.executable + ' -IB\n' + FAKE_MKFS)
        self.tool.chmod(0o700)
        self.configure()
        self.mode = self.root / 'mode'
        self.mode.write_text('ok')
        self.record = self.root / 'record'
        self.metadata = dict(id=str(uuid.uuid4()).upper(), runtimeID='fex-linux-x64', runnerTarget='x64')
        (self.prefix / 'finewine.json').write_text(json.dumps(self.metadata))
        self.states = self.home / 'Library/Application Support/FineWine-FEX'
        self.state = self.states / self.metadata['id'].lower()
        self.disk = self.state / 'state.raw'
        self.exe = self.source / 'app.EXE'
        self.exe.write_bytes(b'synthetic\x00\xff')
        self.exe.chmod(0o600)

    def configure(self, **changes):
        config = dict({'mke2fs': str(self.tool), 'diskGiB': 4}, **changes)
        (self.root / 'backend.json').write_text(json.dumps(config))

    def call(self, *, source=None, prefix=None, ok=False):
        p = subprocess.run([sys.executable, '-IB', self.root / 'seed.py', '--prefix', prefix or self.prefix,
                            '--source', source or self.source], cwd=self.base, capture_output=True, timeout=12,
                           env={'HOME': str(self.home), 'TMPDIR': str(self.base), 'PATH': '/usr/bin:/bin'})
        self.assertEqual(p.returncode == 0, ok, (p.stdout, p.stderr))
        self.assertNotIn(b'Traceback', p.stderr)
        if not ok:
            self.assertIn(b'seed failed', p.stderr)
        self.assertFalse(list(self.state.glob('.seed-*')))
        return p

    def refused(self, **args):
        self.call(**args)
        self.assertFalse(os.path.lexists(self.disk))
        self.assertFalse(self.record.exists())

    def test_layout_permissions_uuid_and_single_publication(self):
        (self.source.parent / 'other.exe').write_bytes(b'not selected')
        (self.source / 'Data').mkdir()
        (self.source / 'Data' / 'hidden.dat').write_bytes(b'\1\2')
        (self.source / 'empty').mkdir()
        (self.source / '.flag').touch()
        self.call(prefix=self.prefix.name, ok=True)
        size, files = json.loads(self.record.read_text())
        app = 'import/' + self.source.name
        self.assertEqual(files, {
            'import': [0o755, None], app: [0o755, None], app + '/app.EXE': [0o644, '73796e74686574696300ff'],
            app + '/empty': [0o755, None], app + '/Data': [0o755, None],
            app + '/Data/hidden.dat': [0o644, '0102'], app + '/.flag': [0o644, '']})
        self.assertEqual(size, 4 * 1024 ** 3)
        info = self.disk.lstat()
        self.assertEqual((info.st_size, info.st_nlink, stat.S_IMODE(info.st_mode)), (size, 1, 0o600))
        self.assertLess(info.st_blocks * 512, size)
        self.assertEqual((self.state / 'runner.owner').read_bytes(), os.fsencode(self.prefix))
        self.assertEqual(stat.S_IMODE(self.exe.stat().st_mode), 0o600)
        self.assertEqual(self.exe.read_bytes(), b'synthetic\x00\xff')
        self.record.unlink()
        self.call()
        self.assertFalse(self.record.exists())
        self.assertEqual(self.disk.stat().st_ino, info.st_ino)

    def test_no_existing_disk_or_dangling_link_is_replaced(self):
        self.state.mkdir(parents=True)
        self.disk.write_bytes(b'existing')
        self.call()
        self.assertEqual(self.disk.read_bytes(), b'existing')
        self.disk.unlink()
        self.disk.symlink_to(self.base / 'missing')
        self.call()
        self.assertTrue(self.disk.is_symlink())
        self.assertFalse((self.state / 'runner.owner').exists())
        self.assertFalse(self.record.exists())

    def test_lock_and_owner_are_shared_with_runner(self):
        self.state.mkdir(parents=True)
        fd = os.open(self.state, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.refused()
        finally:
            os.close(fd)
        owner = self.state / 'runner.owner'
        owner.write_bytes(b'not this prefix')
        self.refused()
        self.assertEqual(owner.read_bytes(), b'not this prefix')

    def test_failed_format_or_revalidation_never_publishes(self):
        for mode in ('fail', 'empty', 'wrong-size', 'owner'):
            with self.subTest(mode=mode):
                self.mode.write_text(mode)
                self.call()
                self.assertTrue(self.record.exists())
                self.record.unlink()
                self.assertFalse(os.path.lexists(self.disk))
                self.assertEqual(list(self.state.iterdir()), [self.state / 'runner.owner'])

    def test_concurrent_creator_wins(self):
        self.mode.write_text('race')
        self.call()
        self.assertEqual(self.disk.read_bytes(), b'other initializer')

    def test_wrong_prefix_and_backend(self):
        metadata = self.prefix / 'finewine.json'
        for change in (dict(runtimeID='other'), dict(runnerTarget='arm'), dict(id='../outside')):
            metadata.write_text(json.dumps(dict(self.metadata, **change)))
            self.refused()
        metadata.write_text(json.dumps(self.metadata))
        (self.prefix / 'drive_c').mkdir()
        self.refused()
        (self.prefix / 'drive_c').rmdir()
        for value in (True, 0, '32', 513):
            self.configure(diskGiB=value)
            self.refused()
        self.configure(mke2fs='relative')
        self.refused()
        (self.root / 'backend.json').write_text('[]')
        self.refused()
        (self.root / 'backend.json').unlink()
        os.mkfifo(self.root / 'backend.json')
        self.refused()

    def test_no_prefix_state_or_source_aliases(self):
        for target in (self.source, self.prefix):
            alias = self.base / 'alias'
            alias.symlink_to(target, target_is_directory=True)
            self.refused(**{'source' if target == self.source else 'prefix': alias})
            alias.unlink()
        self.states.mkdir(parents=True)
        self.state.symlink_to(self.source, target_is_directory=True)
        self.refused()
        self.assertEqual(list(self.source.iterdir()), [self.exe])

    def test_source_replacement_between_checks(self):
        seed = runpy.run_path(str(self.root / 'seed.py'))
        stage = self.base / 'stage'
        stage.mkdir()
        with seed['opened'](self.source, seed['DIRECTORY']) as folder:
            entries, _ = seed['inventory'](folder, 4 * 1024 ** 3)
            self.exe.rename(self.base / 'old.exe')
            self.exe.write_bytes(b'replacement')
            with self.assertRaisesRegex(ValueError, 'changed'):
                seed['stage'](folder, stage, entries)
            entries, _ = seed['inventory'](folder, 4 * 1024 ** 3)
            self.exe.unlink()
            self.exe.symlink_to(self.base / 'old.exe')
            with self.assertRaisesRegex(ValueError, 'links'):
                seed['stage'](folder, stage, entries)
        self.assertEqual(list(stage.iterdir()), [])

    def test_windows_name_collisions(self):
        # These can also be distinct on a case-sensitive source volume.
        seed = runpy.run_path(str(self.root / 'seed.py'))
        key = seed['windows_name']
        self.assertEqual(key('App.EXE'), key('app.exe'))
        self.assertEqual(key('e\u0301.dll'), key('É.DLL'))
        for name in ('..', 'one/two', 'CON.abc', 'a' * 256, '演' * 86):
            with self.assertRaises(ValueError):
                key(name)

    def test_refuse_overlap_and_implicit_or_non_app_sources(self):
        self.state.mkdir(parents=True)
        other = self.base / 'other' / 'state'
        other.mkdir(parents=True)
        (other / 'runner.owner').touch()
        for parent in (self.state, self.prefix, other):
            (parent / 'app').mkdir()
            (parent / 'app' / 'probe.exe').touch()
        for path in (self.home, self.state, self.prefix, self.prefix / 'app', self.state / 'app',
                     other / 'app', self.base, self.exe, self.source.relative_to(self.base),
                     self.source / '..' / self.source.name):
            with self.subTest(path=path):
                self.refused(source=path)
        self.exe.unlink()
        self.refused()

    def test_links_special_files_and_nested_prefixes(self):
        alias = self.base / 'alias'
        alias.symlink_to(self.source.parent, target_is_directory=True)
        self.refused(source=alias / self.source.name)
        link = self.source / 'nested'
        for target in (self.exe, self.source.parent, self.base / 'missing'):
            link.symlink_to(target)
            self.refused()
            link.unlink()
        os.link(self.exe, link)
        self.refused()
        link.unlink()
        os.mkfifo(link)
        self.refused()
        link.unlink()
        link.mkdir()
        (link / 'finewine.json').touch()
        self.refused()

    def test_illegal_components_and_device_aliases(self):
        for name in ('NUL.txt', 'lPt³.ext', 'COM¹', 'cOm² .bin', 'prn...x', 'aux .exe', 'CONIN$.txt',
                     'conOUT$', 'CLOCK$.dll', 'ends.', 'ends ', 'a:b', 'a\\b', 'bad?', 'a\x01b'):
            with self.subTest(name=name):
                path = self.source / name
                path.touch()
                self.refused()
                path.unlink()
        invalid_root = self.source.with_name('COM1.foo')
        self.source.rename(invalid_root)
        self.refused(source=invalid_root)

    def test_logical_capacity_not_allocated_blocks(self):
        with (self.source / 'large.bin').open('wb') as f:
            f.truncate(4 * 1024 ** 3)
        self.refused()


if __name__ == '__main__':
    unittest.main()
