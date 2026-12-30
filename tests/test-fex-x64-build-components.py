# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline build contracts. Inspect the cross-built PEs; never execute them."""

import argparse
import os
from pathlib import Path
import platform
import runpy
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
HERE = REPO / 'scripts/fex-x64'
BUILD = runpy.run_path(str(HERE / 'build-components.py'))
LOCAL = BUILD['LOCAL']
LLVM = LOCAL / 'pe-lab/llvm-mingw'
VENV = LOCAL / 'pe-lab/py'
APPLE = (platform.system(), platform.machine()) == ('Darwin', 'arm64')


@unittest.skipUnless(APPLE, 'native Apple Silicon required')
class Components(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='component-test.', dir=REPO / 'build' if LOCAL.exists() else None)
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name).resolve()
        self.out = self.work / 'new output'

    def command(self, target, *flags, error=None):
        # Use the public script from an unrelated cwd, with deliberately bad
        # inherited settings. None may affect Git, Meson, make or compilation.
        env = dict(os.environ, GIT_DIR=str(self.work / 'absent'), GIT_ALTERNATE_OBJECT_DIRECTORIES='/dev/null',
                   GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='core.bare', GIT_CONFIG_VALUE_0='true',
                   CFLAGS='-invalid-flag', CC='/no/compiler', MAKEFLAGS='--just-print', JOBS='3', LLVM_MINGW=str(LLVM))
        result = subprocess.run([HERE / f'build-{target}.sh', '--output', self.out, *flags], cwd=self.work,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env, timeout=900)
        log = result.stdout
        self.assertEqual(list(self.work.glob(f'.{target}-*')), [], log[-3000:])
        if error:
            self.assertNotEqual(result.returncode, 0, log[-3000:])
            self.assertIn(error, log)
        else:
            self.assertEqual(result.returncode, 0, log[-3000:])
        return log

    def inputs(self, *paths):
        for path in paths:
            if not path.exists():
                self.skipTest(f'local build input missing: {path}')

    def check_pe(self, names):
        self.assertEqual({p.name for p in self.out.iterdir()}, set(names))
        for name in names:
            file = self.out / name
            self.assertFalse(file.is_symlink())
            data = file.read_bytes()
            pe, = struct.unpack_from('<I', data, 60)
            self.assertEqual(data[pe:pe+6], b'PE\0\0\x64\x86')
            self.assertEqual(struct.unpack_from('<I', data, pe + 8)[0], 0)
            self.assertEqual(struct.unpack_from('<H', data, pe + 24)[0], 0x20b)

    def test_neptune_baseline(self):
        self.inputs(LOCAL / 'voile/neptune/.git', LLVM, VENV / 'bin/python3')
        if not shutil.which('ninja', path=f"{VENV / 'bin'}:{os.environ.get('PATH', '')}"):
            self.skipTest('local Ninja missing')
        log = self.command('neptune', '--python', VENV / 'bin/python3')
        self.assertIn('d3d11.dll  (3 exports)', log)
        self.assertIn('dxgi.dll  (5 exports)', log)
        self.assertIn('d3d12.dll  (8 exports)', log)
        self.check_pe(('d3d11.dll', 'd3d12.dll', 'dxgi.dll'))

    def test_pinned_public_names_and_ordinals(self):
        parse = BUILD['neptune_exports']
        exports = parse('LIBRARY d3d12.dll\nEXPORTS\n; comment\nCreate @101\nSerialize = internal ; alias')
        self.assertEqual(exports, {'Create': 101, 'Serialize': None})
        for definition in ('', 'EXPORTS\nCreate @bad', 'EXPORTS\nCreate\nCreate @101'):
            with self.assertRaises(ValueError):
                parse(definition)
        header = 'IMAGE_FILE_MACHINE_AMD64 IMAGE_FILE_DLL Magic: 0x20B TimeDateStamp: Thu (0x0)\n'
        info = header + '  Ordinal: 9\n  Name: Serialize\n  Ordinal: 101\n  Name: Create\n'
        dll = self.work / 'd3d12.dll'
        dll.write_bytes(b'dll')
        for value in (info.replace('101', '100'), info.replace('Serialize', 'internal'),
                      info + '  Ordinal: 103\n  Name: Unchecked\n'):
            with patch.object(subprocess, 'check_output', return_value=value), self.assertRaisesRegex(ValueError, 'exports'):
                BUILD['verify_neptune'](self.work, dll, exports)
        with patch.object(subprocess, 'check_output', return_value=info):
            BUILD['verify_neptune'](self.work, dll, exports)

    def test_cli_guards(self):
        self.command('neptune', '--jobs', '4', error='--jobs / JOBS')
        self.command('neptune', '--venv', self.work, '--python', self.work, error='not allowed with argument')
        self.assertFalse(self.out.exists())
        self.out.symlink_to(self.work / 'absent')
        self.command('neptune', error='output already exists')
        self.assertTrue(self.out.is_symlink())

    def test_patches_and_source_output_boundaries(self):
        args = argparse.Namespace(target='neptune', source=self.work / 'src', patch_dir=[self.work / 'patches'],
                                  output=self.out)
        for path in (args.source, *args.patch_dir):
            args.output = path / 'new' / 'output'
            with self.assertRaisesRegex(ValueError, 'output inside input'), BUILD['workspace'](args, ('one',)):
                self.fail('entered workspace')
            self.assertFalse(path.exists())
        args.output = self.out
        with self.assertRaisesRegex(ValueError, 'not a regular patch'), BUILD['workspace'](args, ('one',)) as work:
            args.patch_dir[0].mkdir()
            (args.patch_dir[0] / '01.diff').symlink_to(HERE / 'build-components.py')
            BUILD['apply_patches'](work / 'src', args.patch_dir)
        self.assertFalse(self.out.exists())

    def test_snapshot_checks_tree_and_limits_export_before_patching(self):
        pin = BUILD['NEPTUNE']
        repo = LOCAL / pin.path
        self.inputs(repo / '.git')
        args = argparse.Namespace(target='neptune', source=repo, patch_dir=[], output=self.out,
                                  pin=pin._replace(tree='0' * 40))
        with self.assertRaisesRegex(ValueError, 'wrong tree'), BUILD['workspace'](args, ('one',)) as work:
            BUILD['snapshot'](args, work / 'src')
        self.assertFalse(self.out.exists())
        args.pin = pin
        with BUILD['workspace'](args, ('one',)) as work:
            src = work / 'src'
            BUILD['snapshot'](args, src)
            self.assertEqual({p.name for p in src.iterdir()}, {'mesa'})
            self.assertTrue((src / 'mesa/src/virtio/neptune').is_dir())
            self.assertTrue(os.environ['SOURCE_DATE_EPOCH'].isdigit())
            (work / 'result/one').write_bytes(b'ok')
        self.assertEqual((self.out / 'one').read_bytes(), b'ok')

    def test_workspace_is_offline_and_never_replaces_racing_output(self):
        args = argparse.Namespace(target='neptune', source=self.work / 'src', patch_dir=[], output=self.out)
        with patch.dict(os.environ, {'GIT_DIR': 'bad', 'ZIG_LIB_DIR': 'bad', 'PYTHONPATH': 'bad'}):
            with self.assertRaises(FileExistsError), BUILD['workspace'](args, ('one',)) as work:
                for key in ('GIT_DIR', 'ZIG_LIB_DIR', 'PYTHONPATH'):
                    self.assertNotIn(key, os.environ)
                self.assertEqual(os.environ['GIT_ALLOW_PROTOCOL'], '')
                self.assertEqual(os.environ['GIT_NO_LAZY_FETCH'], '1')
                self.assertEqual(os.environ['GIT_NO_REPLACE_OBJECTS'], '1')
                self.assertEqual(os.environ['GIT_OPTIONAL_LOCKS'], '0')
                (work / 'result/one').write_bytes(b'build')
                self.out.mkdir()
            self.assertEqual(os.environ['GIT_DIR'], 'bad')
        self.assertEqual(list(self.out.iterdir()), [])
        self.assertFalse(work.exists())

    def test_unverified_or_linked_outputs_never_published(self):
        args = argparse.Namespace(target='neptune', source=self.work / 'src', patch_dir=[], output=self.out)
        with self.assertRaisesRegex(ValueError, 'unexpected build outputs'), BUILD['workspace'](args, ('one',)) as work:
            (work / 'result/extra').write_bytes(b'not wanted')
        with self.assertRaisesRegex(ValueError, 'not a regular build output'), BUILD['workspace'](args, ('one',)) as work:
            (work / 'result/one').symlink_to(HERE / 'build-components.py')
        self.assertFalse(self.out.exists())


if __name__ == '__main__':
    unittest.main()
