# SPDX-License-Identifier: LGPL-2.1-or-later
"""Opt-in local cross-build checks. No Wine, guest, or display process runs."""

import difflib
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts/fex-x64/build-display-drivers.sh'
LOCAL = REPO / 'build/fex-darwin'
SOURCE = LOCAL / 'voile/wine'
RUNTIME = LOCAL / 'package2'
ZIG = LOCAL / 'tool/zig/zig'
EXPERIMENT = LOCAL / 'driver-build-experiment'
PIN = '35c9bb332fc299335d6cb3d551096b831c48848d'
OBELISK = 'dlls/wineobelisk.drv/obelisk.c'
NPT = 'dlls/nptunix/npt_unix.c'
WSI = 'dlls/nptunix/npt_unix_wsi_wsd.c'


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64', 'native Apple Silicon required')
class DisplayDrivers(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for item in (SOURCE / '.git', RUNTIME / 'licenses/voile/source.json', ZIG):
            if not item.exists():
                raise unittest.SkipTest(f'local build inputs missing: {item}')
        EXPERIMENT.mkdir(exist_ok=True)

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='drivers-test.', dir=EXPERIMENT)
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)
        self.out = self.work / 'test output'
        self.patches = self.work / 'patches'

    def build(self, *extra, failure=None, script=SCRIPT):
        cmd = [script, '--runtime', RUNTIME, '--source', SOURCE, '--zig', ZIG, '--output', self.out, *extra]
        result = subprocess.run(cmd, cwd=self.work, capture_output=True, text=True, timeout=120)
        log = result.stdout + result.stderr
        self.assertEqual(list(self.work.glob('.display-*')), [], log)
        if failure:
            self.assertNotEqual(result.returncode, 0, log)
            self.assertIn(failure, log)
            return
        self.assertEqual(result.returncode, 0, log)
        self.assertEqual({p.name for p in self.out.iterdir()}, {'wineobelisk.so', 'nptunix.so'})
        for path in self.out.iterdir():
            self.assertFalse(path.is_symlink())
            header = path.read_bytes()[:20]
            self.assertEqual(header[:7], b'\x7fELF\x02\x01\x01')
            self.assertEqual(header[16:20], b'\x03\x00\x3e\x00')
        return log

    def patch(self, directory, name, path, old, new, original=None):
        if original is None:
            original = subprocess.check_output(['/usr/bin/git', '--no-optional-locks', '-C', SOURCE,
                                                'cat-file', 'blob', PIN + ':' + path], text=True,
                                               env={**os.environ, 'GIT_NO_LAZY_FETCH': '1', 'GIT_ALLOW_PROTOCOL': ''})
        self.assertEqual(original.count(old), 1)
        changed = original.replace(old, new)
        diff = difflib.unified_diff(original.splitlines(True), changed.splitlines(True), 'a/' + path, 'b/' + path)
        directory.mkdir(exist_ok=True)
        (directory / name).write_text(''.join(diff))
        return changed

    def test_unmodified_release(self):
        log = self.build()
        self.assertEqual(log.count('all 20 allocated sections identical'), 2)
        self.assertIn('10 exports, slots [3, 3]', log)
        self.assertIn('1 exports, slots [27]', log)

    def test_runtime_is_required(self):
        result = subprocess.run([SCRIPT, '--output', self.out], cwd=self.work, text=True, capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn('--runtime', result.stderr)
        self.assertFalse(self.out.exists())

    def test_private_protocol_header_next_to_script(self):
        # A copy keeps the fixture independent of the developer's actual header.
        local = self.work / 'script dir'
        local.mkdir()
        script = local / SCRIPT.name
        shutil.copy(SCRIPT, script)
        (local / 'finewine-surface.h').write_text('#define TEST_SURFACE_VERSION 42\n')
        self.patch(self.patches, 'surface.patch', OBELISK, '#include "wsd_protocol.h"',
                   '#include "wsd_protocol.h"\n#include "finewine-surface.h"\n'
                   '_Static_assert(TEST_SURFACE_VERSION == 42, "shared extension");')
        self.build('--patch-dir', self.patches, script=script)

    def test_ordered_wine_and_neptune_patches_do_not_touch_inputs(self):
        wine = self.work / 'wine patches'
        neptune = self.work / 'neptune patches'
        first = self.patch(wine, '01.patch', OBELISK, 'wsd rejected request', 'test stage one')
        self.patch(wine, '02.diff', OBELISK, 'test stage one', 'display-harness-marker', first)
        self.patch(neptune, '01.patch', WSI, 'no wsd window supplied', 'neptune-harness-marker')
        inputs = [SOURCE / OBELISK, SOURCE / WSI, *(RUNTIME / 'opt/wine-devel/lib/wine/x86_64-unix').glob('*.so')]
        before = [hashlib.sha256(p.read_bytes()).digest() for p in inputs]
        log = self.build('--patch-dir', wine, '--patch-dir', neptune)
        self.assertEqual(log.count('changed sections'), 2)
        self.assertIn(b'display-harness-marker', (self.out / 'wineobelisk.so').read_bytes())
        self.assertIn(b'neptune-harness-marker', (self.out / 'nptunix.so').read_bytes())
        self.assertEqual(before, [hashlib.sha256(p.read_bytes()).digest() for p in inputs])

    def test_reordered_dispatch_table_is_rejected(self):
        self.patch(self.patches, 'order.patch', NPT, '   npt_do_read,\n   npt_do_write,',
                   '   npt_do_write,\n   npt_do_read,')
        self.build('--patch-dir', self.patches, failure='slots mismatch')
        self.assertFalse(self.out.exists())

    def test_unexpected_export_is_rejected(self):
        self.patch(self.patches, 'export.patch', OBELISK, 'OBELISK_EXPORT BOOL obelisk_wsd_send(',
                   'OBELISK_EXPORT int unexpected_export(void) { return 0; }\nOBELISK_EXPORT BOOL obelisk_wsd_send(')
        self.build('--patch-dir', self.patches, failure='exports mismatch')
        self.assertFalse(self.out.exists())

    def test_bad_source_scope_is_rejected(self):
        self.patch(self.patches, 'outside.patch', 'dlls/wineobelisk.drv/Makefile.in',
                   'UNIXLIB = wineobelisk.so', 'UNIXLIB = unused.so')
        self.build('--patch-dir', self.patches, failure='only the five Unix C sources')
        self.assertFalse(self.out.exists())

    def test_existing_output_and_non_pinned_compiler_are_refused(self):
        bad = self.work / 'tool/not-zig'
        bad.parent.mkdir()
        bad.write_bytes(b'corrupt')
        self.build('--zig', bad, failure='expected official Zig')
        self.assertFalse(self.out.exists())
        self.out.mkdir()
        marker = self.out / 'keep'
        marker.write_text('keep')
        self.build(failure='already exists')
        self.assertEqual(marker.read_text(), 'keep')


if __name__ == '__main__':
    unittest.main()
