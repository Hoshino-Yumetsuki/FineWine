# SPDX-License-Identifier: LGPL-2.1-or-later
"""Build handoff and backend.json size boundary. Never run a guest image."""

from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'


class NeptunePair(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_producer_receipt_is_the_verified_output_not_a_separate_log(self):
        tools = runpy.run_path(str(SCRIPTS / 'build-components.py'))
        build = tools['build_neptune']
        out = self.root / 'neptune'
        patches = self.root / 'patches'
        patches.mkdir()
        change = patches / '01.patch'
        change.write_bytes(b'--- /dev/null\n+++ b/input.txt\n@@ -0,0 +1 @@\n+sample\n')
        args = tools['arguments'](['--output', str(out), '--receipt', '--python', sys.executable,
                                   '--patch-dir', str(patches)])
        driver = tools['DRIVER']
        dlls = tools['DLLS']

        def snapshot(args, src):
            folder = src / 'mesa' / driver
            folder.mkdir(parents=True)
            for dll in dlls:
                (folder / dll).with_suffix('.def').write_text('EXPORTS\nExample @1\n')

        def compile_clients(work, *args):
            self.assertEqual((work / 'src/input.txt').read_bytes(), b'sample\n')
            folder = work / 'client' / driver
            folder.mkdir(parents=True)
            for dll in dlls:
                (folder / dll).write_bytes(dll.encode())

        # Keep the real workspace, export checks, digest, hard link and publication list.
        readobj = ('IMAGE_FILE_MACHINE_AMD64 IMAGE_FILE_DLL Magic: 0x20B TimeDateStamp: Thu (0x0)\n'
                   '  Ordinal: 1\n  Name: Example\n')
        log = io.StringIO()
        with patch.dict(build.__globals__, snapshot=snapshot, compile_neptune=compile_clients,
                        arm64=lambda path: None, check_compilers=lambda *a: None, publish=Path.rename), \
             patch.object(shutil, 'which', return_value='/bin/ninja'), \
             patch.object(subprocess, 'check_output', return_value=readobj), redirect_stdout(log):
            build(args)
        receipt = json.loads((out / 'neptune-source.json').read_bytes())
        self.assertEqual(receipt['commit'], args.pin.commit)
        self.assertEqual(receipt['patches'], [dict(name=change.name, sha256=hashlib.sha256(change.read_bytes()).hexdigest())])
        self.assertEqual(set(receipt['sha256']), set(dlls))
        for dll in dlls:
            digest = hashlib.sha256((out / dll).read_bytes()).hexdigest()
            self.assertEqual(receipt['sha256'][dll], digest)
            self.assertIn(f'{digest}  {dll}  (1 exports)', log.getvalue())

    def test_backend_byte_limit_matches_writer_hello_and_launch(self):
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        read = runpy.run_path(str(SCRIPTS / 'verify-images.py'))['backend_config']
        display = runpy.run_path(str(SCRIPTS / 'runner.py'))['verified_display']
        display.__globals__['ROOT'] = self.root
        for name in ('bin/wsd', 'FineWine FEX Display.app/Contents/MacOS/wsd', 'bin/FineWineRunnerPlan'):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'host')
            path.chmod(0o700)
        record = self.root / 'backend.json'
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        dumps = json.dumps
        for size in (4097, 8192, 8193):
            # Whitespace is valid JSON; the writer adds one final newline.
            with patch.object(json, 'dumps', lambda *a, **kw: dumps(*a, **kw).ljust(size - 1)):
                if size > 8192:
                    with self.assertRaisesRegex(ValueError, 'backend receipt'):
                        manifest(self.root, False, signed_display=self.root / 'bin/wsd')
                    self.assertEqual(record.stat().st_size, 8192)
                    record.write_bytes(record.read_bytes() + b' ')
                else:
                    manifest(self.root, False, signed_display=self.root / 'bin/wsd')
            self.assertEqual(record.stat().st_size, size)
            if size <= 8192:
                self.assertTrue(display())
                self.assertEqual(read(fd), display())
            else:
                self.assertEqual(display(), {})
                with self.assertRaisesRegex(ValueError, 'backend.json'):
                    read(fd)


if __name__ == '__main__':
    unittest.main()
