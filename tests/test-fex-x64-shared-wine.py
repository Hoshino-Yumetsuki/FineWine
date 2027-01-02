# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test the shared Wine profile. Set WINE_SRC_DIR for a full offline replay."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
MODULE = runpy.run_path(str(ROOT / 'scripts/fex-x64/shared-wine.py'))
profile = MODULE['profile']


class WineSources(unittest.TestCase):
    def test_neptune_wsi_pacing(self):
        # Exercise the patched unixlib itself, not a model of the event protocol.
        bridge = MODULE['BRIDGE']
        pin = bridge['VOILE']
        repo = bridge['PREP']['ROOT'] / pin.path
        if not (repo / '.git').exists():
            self.skipTest('requires the pinned offline Voile Wine source')
        git = bridge['git']
        with tempfile.TemporaryDirectory(prefix='pacing-') as tmp:
            work = Path(tmp)
            git(work, 'init', '-q', '--template=')
            git(repo, 'archive', '--format=tar', f'--output={work}/wsi.tar', pin.commit, 'dlls/nptunix')
            subprocess.run(['tar', '-xf', 'wsi.tar'], cwd=work, check=True)
            for name in bridge['PATCHES']:
                git(work, 'apply', '--whitespace=error', '--include=dlls/nptunix/*', MODULE['DARWIN'] / name)
            subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2', '-pthread', '-Idlls/nptunix',
                            ROOT / 'tests/runtime/fex-x64-wsipacing.c', '-o', 'wsipacing'], cwd=work, check=True)
            for mode in ('default', 'latch', 'off', 'before', 'after', 'isolation', 'wake', 'cancel', 'reuse',
                         'stop', 'stop-before', 'stop-after'):
                with self.subTest(mode=mode):
                    run = subprocess.run(['./wsipacing', mode], cwd=work, capture_output=True, text=True, timeout=20)
                    self.assertEqual(run.returncode, 0, run.stderr)
                    if mode == 'default':
                        self.assertIn('in flight 0, 512 dropped, 0 zero-time events', run.stderr)
                        self.assertIn('fence timeouts 1, in flight 1', run.stderr)
                        self.assertIn('fence timeouts 0, in flight 1, 1 dropped, 0 zero-time events, total fence timeouts 1', run.stderr)
                    if mode == 'after':
                        self.assertIn('2 presents (0 shown events)', run.stderr)
                        self.assertIn('1 dropped, 1 zero-time events', run.stderr)

    def test_uses_native_lock_and_order(self):
        with patch.dict(os.environ, WINE_COMMIT='f' * 40, FINEWINE_LOCK_FILE='/dev/null'):
            commit, chosen = profile()
        self.assertIn('WINE_COMMIT=' + commit, (ROOT / 'finewine-sources.lock').read_text().splitlines())
        queue = list(map(Path, MODULE['common']('patch_series')))
        self.assertEqual(chosen, [p for p in queue if p in chosen])
        self.assertEqual(len(chosen), len(set(chosen)))
        groups = {p.name[:4] for p in chosen if p.parent == MODULE['RUNTIME']}
        self.assertTrue({'0029', '0062', '0063', '0078', '0161', '0185', '0191', '0218', '0223', '0256', '0298'} <= groups)
        self.assertFalse({'0001', '0014', '0099', '0150', '0155'} & groups)
        self.assertEqual(MODULE['FILES']['0058'], MODULE['HEAP']['FILES']['0058'])
        self.assertEqual(MODULE['FILES']['0184'], 'dlls/win32u/window.c')
        self.assertEqual(MODULE['FILES']['0192'], ('dlls/win32u/window.c', 'include/wine/gdi_driver.h'))
        self.assertEqual(MODULE['BRIDGE']['DRIVERS'], ('dlls/wineobelisk.drv', 'dlls/wineobeliskaudio.drv', 'dlls/nptunix'))

    def test_missing_duplicate_or_unreviewed_filenames_fail_closed(self):
        commit, queue = profile()
        for broken in (queue[:-1], queue + queue[:1], queue + queue[-1:], queue[1:]):
            with patch.dict(profile.__globals__, common=lambda script: [commit, *broken]):
                with self.assertRaises(ValueError):
                    profile()

    def test_never_clobbers_an_existing_path(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / 'source'
            out.symlink_to('missing')
            with self.assertRaises(ValueError):
                MODULE['prepare'](ROOT, out)
            self.assertEqual(os.readlink(out), 'missing')

    @unittest.skipUnless(os.getenv('WINE_SRC_DIR'), 'set WINE_SRC_DIR to replay the actual shared series')
    def test_export_and_provenance(self):
        repo = Path(os.environ['WINE_SRC_DIR']).resolve(strict=True)
        git = MODULE['git']
        before = git(repo, 'status', '--porcelain')
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as temp:
            src = Path(temp) / 'export'
            MODULE['prepare'](repo, src)
            self.assertFalse((src / '.git').exists())
            info = json.loads((src / 'finewine-source.json').read_bytes())
            commit, chosen = profile()
            self.assertEqual(commit, info['wine'])
            self.assertEqual(info['inputs'], {name: hashlib.sha256((MODULE['HERE'] / name).read_bytes()).hexdigest()
                                               for name in (*MODULE['ADAPTERS'], *MODULE['BUS_HEADERS'], *MODULE['BRIDGE']['DRIVER_HEADERS'])})
            self.assertEqual(len(info['shared']), len(chosen))
            for rec, path in zip(info['shared'], chosen):
                self.assertEqual(ROOT / 'patches' / rec['path'], path)
                self.assertEqual(rec['sha256'], hashlib.sha256(path.read_bytes()).hexdigest())
            # Inspect the resulting sources, not just the file list. Excluded
            # loader policy must not leak in through the LFH prerequisite.
            self.assertNotIn('hide_wine_exports', (src / 'dlls/ntdll/loader.c').read_text())
            self.assertIn('finewine_heap_init();', (src / 'dlls/ntdll/loader.c').read_text())
            self.assertIn('cpu_count_limit = finewine_cpu_limit();', (src / 'dlls/ntdll/unix/system.c').read_text())
            self.assertIn('struct heap_lfh', (src / 'dlls/ntdll/heap.c').read_text())
            self.assertIn('KeTryToAcquireGuardedMutex', (src / 'dlls/ntoskrnl.exe/sync.c').read_text())
            process = (src / 'dlls/kernelbase/process.c').read_text()
            defaults = process.split('static const WCHAR *webview_defaults(', 1)[1].split('void finewine_check_chromium(', 1)[0]
            self.assertNotIn('L"--in-process-gpu', defaults)
            self.assertIn('L"--js-flags=--disable-optimizing-compilers"', defaults)
            self.assertIn('child_presenter( pid )', (src / 'dlls/wineobelisk.drv/obelisk.c').read_text())
            kernel = (src / 'dlls/ntoskrnl.exe/ntoskrnl.c').read_text()
            self.assertIn('driver_object->DriverInit( driver_object, keyname )', kernel)
            self.assertIn('call_driver_init( driver_object, keyname, driver_object->DriverInit )', kernel)
            self.assertIn('context->Rip &= 0x00007FFFFFFFFFFF', (src / 'dlls/ntoskrnl.exe/instr.c').read_text())
            self.assertNotIn('ace_callbacks_enabled', kernel)
            self.assertIn('ob_pre_open(', kernel)
            self.assertIn('NTSTATUS WINAPI ZwOpenProcess(', kernel)
            self.assertIn('ObOpenObjectByPointer( process,', kernel)
            self.assertIn('__ASM_GLOBAL_FUNC( PsGetContextThread,', kernel)
            self.assertIn('thread->process = PsInitialSystemProcess;', kernel)
            spec = (src / 'dlls/ntoskrnl.exe/ntoskrnl.exe.spec').read_text()
            self.assertIn('@ stdcall -private ZwOpenProcess(ptr long ptr ptr)\n', spec)
            self.assertNotIn('@ stdcall -private ZwOpenProcess(ptr long ptr ptr) NtOpenProcess', spec)
            self.assertIn('__wine_wdf_bind(', (src / 'dlls/wdfldr.sys/main.c').read_text())
            self.assertNotIn('wdf_function_stub', (src / 'dlls/wdfldr.sys/main.c').read_text())
            self.assertIn('#define SERVER_PROTOCOL_VERSION 1013',
                          (src / 'include/wine/server_protocol.h').read_text().splitlines())
            for path in info['modules']:
                self.assertTrue((src / path / 'Makefile.in').is_file())
            self.assertTrue((src / 'dlls/wineobelisk.drv/finewine-surface.h').is_file())
            alpha = next(rec for rec in info['shared'] if rec['path'].startswith('runtime/0192-'))
            self.assertEqual(alpha['only'], list(MODULE['FILES']['0192']))
            for flag in ('WINE_ULW_SRC_ALPHA', 'WINE_ULW_KEEP_ALPHA'):
                self.assertIn(flag, (src / 'include/wine/gdi_driver.h').read_text())
                self.assertIn(flag, (src / 'dlls/win32u/window.c').read_text())
                self.assertNotIn(flag, (src / 'dlls/winemac.drv/window.c').read_text())
        self.assertEqual(before, git(repo, 'status', '--porcelain'))


if __name__ == '__main__':
    unittest.main()
