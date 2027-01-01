# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the real runner placement guard with disposable state only."""
import json
import os
from pathlib import Path
import runpy
import shutil
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid


RUNNER = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/runner.py'


@unittest.skipUnless(sys.platform == 'darwin', 'the moved guest uses a Darwin volume UUID')
class MovedGuest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        self.base = Path(temp.name).resolve()
        self.runner = runpy.run_path(str(RUNNER))
        self.root = self.base / 'local'
        self.runner['prefix_state'].__globals__['STATE_ROOT'] = self.root
        self.id = str(uuid.uuid4())
        self.prefix = self.base / 'External' / '标题 1'
        self.anchor = self.root / self.id
        self.state = self.prefix / 'Library/Application Support/FineWine-FEX-Darwin' / self.id
        self.args = SimpleNamespace(prefix=self.prefix, target='x64')
        for path in (self.root, self.anchor, self.prefix.parent, self.prefix,
                     self.state.parent.parent.parent, self.state.parent.parent, self.state.parent,
                     self.state, self.state / 'home', self.state / 'home/prefix', self.state / 'home/prefix/drive_c'):
            path.mkdir(mode=0o700)
        meta = dict(id=self.id, runtimeID=self.runner['RUNTIME'], runnerTarget='x64')
        (self.prefix / 'finewine.json').write_text(json.dumps(meta))
        self.receipt = self.runner['moved_receipt'](self.prefix, self.state)
        self.records = [self.prefix / '.finewine-placement', self.anchor / 'runner.owner', self.state / 'runner.owner']
        for path in self.records:
            path.write_bytes(self.receipt)
            path.chmod(0o600)

    def current(self):
        return self.runner['prefix_state'](self.args)[1]

    def refused(self):
        with self.assertRaises(self.runner['Failure']):
            self.current()

    def test_real_volume_and_renamed_mount_are_still_one_guest(self):
        self.assertEqual(self.current(), self.state)
        self.assertNotEqual(self.receipt, os.fsencode(self.prefix))  # old runner refuses
        new = self.prefix.parent.rename(self.base / 'Different Name') / self.prefix.name
        self.args.prefix = new
        selected = self.current()
        self.assertEqual(selected, new / self.state.relative_to(self.prefix))
        with self.runner['claim'](new, selected) as fd:
            self.assertTrue(os.path.samestat(os.fstat(fd), selected.stat()))
        self.assertFalse((self.anchor / 'home').exists())

    def test_stale_copy_mismatched_marker_and_missing_volume_do_not_adopt(self):
        copy = self.base / 'copy'
        shutil.copytree(self.prefix, copy)
        self.args.prefix = copy
        self.refused()
        self.args.prefix = self.prefix
        for path in self.records:
            path.write_bytes(b'old')
            self.refused()
            path.write_bytes(self.receipt)
        old = self.state.rename(self.base / 'gone')
        self.refused()
        self.assertFalse(self.state.exists())
        self.state.symlink_to(old)
        self.refused()
        self.assertFalse((self.anchor / 'home').exists())

    def test_missing_anchor_and_marker_never_create_a_fresh_guest(self):
        self.records[0].unlink()
        self.anchor.rename(self.base / 'missing-anchor')
        self.refused()
        self.assertFalse(self.anchor.exists())
        self.assertTrue((self.state / 'home/prefix/drive_c').is_dir())

    def test_journal_is_checked_before_use_and_again_under_lock(self):
        journal = self.anchor / '.finewine-move'
        journal.symlink_to('absent')
        self.refused()
        journal.unlink()
        self.assertEqual(self.current(), self.state)
        real = self.runner['fcntl'].flock
        def change(fd, op):
            real(fd, op)
            journal.touch()
        with patch.object(self.runner['fcntl'], 'flock', change), self.assertRaises(self.runner['Failure']):
            with self.runner['claim'](self.prefix, self.state):
                self.fail('claimed a moving guest')
        self.assertTrue(journal.exists())


if __name__ == '__main__':
    unittest.main()
