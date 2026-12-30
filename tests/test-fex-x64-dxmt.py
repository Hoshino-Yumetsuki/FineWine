# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline native DXMT build contracts. Never compile or load a graphics library."""

import argparse
import importlib.util
import os
from pathlib import Path
import platform
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts/fex-x64/build-dxmt-native.py'
SPEC = importlib.util.spec_from_file_location('dxmt', SCRIPT)
dxmt = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(dxmt)
APPLE = (platform.system(), platform.machine()) == ('Darwin', 'arm64')


class NativeDXMT(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='dxmt test ')
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name).resolve()
        self.out = self.work / 'new output'

    def test_only_the_two_tested_patches_in_cache_version_order(self):
        self.assertEqual(dxmt.DXMT[0], 'e72883437251eda589dffc15208b43637513227c')
        self.assertEqual(dxmt.DIRECTX[0], '9df86f2341616ef1888ae59919feaa6d4fad693d')
        self.assertEqual([dxmt.PREP['sha256'](REPO / 'patches/dxmt' / name) for name in dxmt.PATCHES], [
            'c9ab1ab78b908c03406aa91ea80c1da7dc50c9c92e4f90334e1a3554adfd0f84',
            '396c91f62400b012400253f2298e0094175c27a7a26c50d05fc58cfd4302812f',
        ])

    def test_cli_never_replaces_existing_or_linked_output(self):
        for kind in ('jobs', 'directory', 'dangling'):
            out = self.work / kind
            if kind == 'directory':
                out.mkdir()
            if kind == 'dangling':
                out.symlink_to(self.out)
            cmd = [sys.executable, '-IB', SCRIPT, '--output', out, '--source', self.work / 'absent']
            result = subprocess.run(cmd + (['--jobs', '3'] if kind == 'jobs' else []),
                                    cwd=self.work, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('invalid choice' if kind == 'jobs' else 'output already exists', result.stderr)
        self.assertTrue(out.is_symlink())
        self.assertFalse(self.out.exists())

    @unittest.skipUnless(APPLE, 'native Apple Silicon required')
    def test_failed_build_never_publishes_or_writes_inside_source(self):
        src = self.work / 'repo'
        src.mkdir()
        argv = [str(SCRIPT), '--source', str(src), '--directx', str(src), '--output', str(self.out)]
        with patch.object(sys, 'argv', argv), patch.object(dxmt, 'compile_native') as compiler:
            with self.assertRaisesRegex(ValueError, 'pinned checkout'):
                dxmt.main()
            argv[-1] = str(src / 'nested' / 'out')
            with patch('sys.stderr'), self.assertRaises(SystemExit):
                dxmt.main()
            compiler.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [src])
        self.assertEqual(list(src.iterdir()), [])

    def test_only_native_target_no_inherited_flags(self):
        args = argparse.Namespace(python=self.work / 'python3', jobs=2)
        with patch.dict(os.environ, CC='wrong', LDFLAGS='-lwrong', PYTHONPATH='wrong'), \
                patch.dict(dxmt.PREP, native=lambda _: None), patch.object(shutil, 'which', return_value='/bin/ninja'), \
                patch.object(subprocess, 'run') as run:
            dxmt.compile_native(args, self.work, self.work / 'llvm', ['/libzstd.a', '/libunwind.a'])
        setup, ninja = run.call_args_list
        flags = setup.args[0]
        self.assertIn('--wrap-mode=nodownload', flags)
        self.assertNotIn('--cross-file', flags)
        for option in ('nvapi', 'nvngx', 'd3d12', 'tests'):
            self.assertIn(f'-Denable_{option}=false', flags)
        self.assertEqual(ninja.args[0][1:], ['-j', '2', '-C', 'obj', 'src/dxmt-native/libdxmt-native.dylib'])
        for call in (setup, ninja):
            env = call.kwargs['env']
            self.assertEqual(env['MACOSX_DEPLOYMENT_TARGET'], '26.0')
            self.assertEqual(env['CC'], '/usr/bin/clang')
            self.assertFalse({'LDFLAGS', 'PYTHONPATH'} & env.keys())

    def test_reject_wrong_image_identity_external_dependency_or_export(self):
        macho = runpy.run_path(str(REPO / 'tests/test-fex-x64-images.py'))['macho']
        self.out.write_bytes(macho(cpu=0x01000007, kind=6))
        with self.assertRaisesRegex(ValueError, 'ARM64'):
            dxmt.verify(self.out, [])
        self.out.write_bytes(macho(kind=6))
        system = '/usr/lib/libSystem.B.dylib'
        for identity, dep, error in [('@rpath/libdxmt-native.dylib', system, 'install name'),
                                     (dxmt.IDENTITY, '/opt/homebrew/lib/libLLVM.dylib', 'dependencies'),
                                     (dxmt.IDENTITY, system, 'exports')]:
            info = f'file:\n\t{identity} (compatibility version 0)\n\t{dep} (compatibility version 1)\n'
            with patch.object(subprocess, 'check_output', side_effect=[info, '_D3D11CreateDevice\n']), \
                    self.assertRaisesRegex(ValueError, error):
                dxmt.verify(self.out, ['_D3D11CreateDevice', '_dxmt_event_create'])

    @unittest.skipUnless(APPLE, 'native Apple Silicon required')
    def test_local_lab_restage_and_sign_without_recompiling(self):
        lab = dxmt.LOCAL
        raw = lab / 'artifacts/0010-0011/libdxmt-native.dylib'
        if not raw.exists():
            self.skipTest('optional local DXMT experiment not present')
        original = dxmt.PREP['sha256'](raw)

        def reuse_object(args, work, llvm, link):
            src = work / 'dxmt/src'
            self.assertIn('workloads_written', (src / 'airconv/dxbc_converter_ts.cpp').read_text())
            self.assertIn('ReadTextureBufferThreeComponents', (src / 'airconv/nt/dxbc_converter_base.cpp').read_text())
            self.assertIn('AIRCONV_VERSION * 100 + 2;', (src / 'dxmt/dxmt_shader_cache.hpp').read_text())
            self.assertNotIn('DSVLeftOut', (src / 'd3d11/d3d11_context_impl.cpp').read_text())
            self.assertTrue((work / 'dxmt/include/native/directx/d3d11.h').is_file())
            self.assertTrue((llvm / 'lib/libLLVMCore.a').is_file())
            target = work / 'obj' / dxmt.TARGET
            target.parent.mkdir(parents=True)
            shutil.copy(raw, target)

        with patch.object(sys, 'argv', [str(SCRIPT), '--output', str(self.out)]), \
                patch.object(dxmt, 'compile_native', side_effect=reuse_object) as compiler:
            dxmt.main()
        compiler.assert_called_once()
        self.assertEqual(list(self.work.iterdir()), [self.out])
        self.assertEqual(list(self.out.iterdir()), [self.out / 'dxmt-native'])
        binary = self.out / 'dxmt-native'
        self.assertFalse(binary.is_symlink())
        self.assertEqual(subprocess.check_output(['/usr/bin/otool', '-D', binary], text=True).splitlines()[1:],
                         ['@rpath/dxmt-native.framework/dxmt-native'])
        self.assertEqual(dxmt.PREP['sha256'](raw), original)


if __name__ == '__main__':
    unittest.main()
