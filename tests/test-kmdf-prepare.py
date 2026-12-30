# SPDX-License-Identifier: LGPL-2.1-or-later
import hashlib
from io import StringIO
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


prepare = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/prepare-finewine-kmdf.py'))
HEADER = ('Format: COFF-ARM64\n  Magic: 0x20B\n  Subsystem: IMAGE_SUBSYSTEM_NATIVE (0x1)\n'
          'Import {\n  Name: WDFLDR.SYS\n  Symbol: WdfRegisterLibrary (0)\n}\n')
FEX = ('lib/wine/aarch64-windows/xtajit64.dll', 'lib/wine/aarch64-windows/xtajit64.dll.winestub')


class FrameworkInf(unittest.TestCase):
    render = staticmethod(runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/lib/kmdf-inf.py'))['render'])
    base = (b'[DefaultInstall.ntarm64]\nNeeds=BaseInstall\n[DefaultInstall.ntarm64.Services]\n'
            b'[DefaultInstall.ntamd64]\nNeeds=BaseInstall\n[DefaultInstall.ntamd64.Services]\n'
            b'[WineSourceDirs]\n[DestinationDirs]\n')

    def test_only_the_selected_architecture_gets_the_demand_service(self):
        for arch in ('arm64', 'amd64'):
            with self.subTest(arch=arch):
                data = self.render(self.base, arch)
                section = b'DefaultInstall.nt' + arch.encode()
                self.assertIn(b'[' + section + b']\nNeeds=BaseInstall,KmdfInstall\n', data)
                self.assertIn(b'[' + section + b'.Services]\nAddService=Wdf01000,0,KmdfService\n', data)
                self.assertEqual(data.count(b'AddService=Wdf01000'), 1)
                self.assertIn(b'ServiceType=1\nStartType=3\nErrorControl=1\n', data)
                self.assertIn(b'KmdfFiles = 12\n', data)
                self.assertIn(rb'KmdfLibrary\Versions\1,"Service",,"Wdf01000"', data)
                with self.assertRaises(ValueError):
                    self.render(data, arch)

    def test_refuse_incomplete_duplicate_or_wrong_architecture(self):
        for broken in (self.base + self.base, self.base.replace(b'ntamd64', b'ntx86'),
                       self.base.replace(b'WineSourceDirs', b'Other'), self.base + b'WdF01000'):
            with self.assertRaises(ValueError):
                self.render(broken, 'amd64')
        with self.assertRaises(ValueError):
            self.render(self.base, 'x64')


class PrepareKMDF(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.rt = self.root / 'Runtime'
        self.rt.mkdir()

    def fake_runtime(self, fex=False):
        files = {
            'runtime.json': b'{"architecture":"arm64", "id":"orchard"}\n',
            'bin/wine': b'launcher',
            'bin/wineserver': b'server',
            'share/wine/wine.inf': b'[DefaultInstall.ntarm64]\nNeeds=BaseInstall\n',
            'lib/wine/aarch64-unix/ntdll.so': b'unix ntdll',
            'lib/wine/aarch64-unix/wine': b'loader',
            'lib/wine/aarch64-windows/ntdll.dll': b'windows ntdll',
            'lib/wine/aarch64-windows/ntoskrnl.exe': b'kernel',
            'lib/wine/aarch64-windows/services.exe': b'services',
            'lib/wine/aarch64-windows/winedevice.exe': b'device',
            'lib/wine/aarch64-windows/wdfldr.sys': b'wdfldr',
        }
        if fex:
            files[FEX[0]] = b'FEX\x00\xff'
            files[FEX[1]] = b'stub'
        for name, contents in files.items():
            path = self.rt / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
            if name.startswith('bin/'):
                path.chmod(0o700)
        return {name: hashlib.sha256(contents).hexdigest() for name, contents in files.items()}

    def run_prepare(self, arch, out, provision):
        provider = self.root / 'Orchard.sys'
        provider.write_bytes(b'Orchard input')
        digest = hashlib.sha256(provider.read_bytes()).hexdigest()
        argv = ['prepare', str(self.rt), str(provider), str(out), '--arch', arch, '--sha256', digest]
        main = prepare['main']
        with patch('sys.argv', argv), patch.dict(main.__globals__, provision=provision), \
                patch('subprocess.run') as inspect, patch('sys.stdout', new_callable=StringIO), \
                patch('sys.stderr', new_callable=StringIO) as errors:
            header = HEADER if arch == 'arm64' else HEADER.replace('COFF-ARM64', 'COFF-x86-64')
            inspect.return_value.stdout = header.encode()
            return main(), errors.getvalue()

    def test_new_workspace_only(self):
        create = prepare['create_workspace']
        existing = self.root / 'Orchard'
        existing.mkdir()
        marker = existing / 'system.reg'
        marker.write_bytes(b'keep')
        link = self.root / 'Alias'
        link.symlink_to(existing)
        dangling = self.root / 'Broken'
        dangling.symlink_to(self.root / 'Missing')
        runtime_link = self.root / 'Data'
        runtime_link.symlink_to(self.rt)
        for path in (existing, existing / 'Child', link, link / 'Child', dangling, marker,
                     self.rt / 'Bad', runtime_link / 'Bad'):
            with self.subTest(path=path), self.assertRaises(ValueError):
                create(self.rt, path)
        self.assertEqual(marker.read_bytes(), b'keep')
        self.assertFalse((self.rt / 'Bad').exists())
        workspace = create(self.rt, self.root / 'Orchard Lab')
        self.assertEqual((workspace / 'pfx/dosdevices/c:').resolve(), workspace / 'pfx/drive_c')
        self.assertFalse(os.path.lexists(workspace / 'pfx/dosdevices/z:'))
        with self.assertRaises(ValueError):
            create(self.rt, workspace)

    def test_validate_bytes_before_wine(self):
        provider = self.root / 'Orchard.sys'
        payload = b'Orchard input'
        provider.write_bytes(payload)
        digest = hashlib.sha256(payload).hexdigest()
        inspect = prepare['provider_bytes']
        with patch('subprocess.run') as run:
            with self.assertRaises(ValueError):
                inspect(provider, 'arm64', '0' * 64)
            run.assert_not_called()
            run.return_value.stdout = HEADER.encode()
            self.assertEqual(inspect(provider, 'arm64', digest), payload)
            self.assertEqual(run.call_args.kwargs['input'], payload)
            with self.assertRaises(ValueError):
                inspect(provider, 'amd64', digest)
            for invalid in (HEADER.replace('0x20B', '0x10B'), HEADER.replace('NATIVE', 'WINDOWS_CUI'),
                            HEADER.replace('WDFLDR.SYS', 'Orchard.sys'), HEADER.replace('WdfRegisterLibrary', 'Other')):
                run.return_value.stdout = invalid.encode()
                with self.assertRaises(ValueError):
                    inspect(provider, 'arm64', digest)

    def test_preprovisioned_runtime_and_missing_fex(self):
        rt = self.rt
        hashes = self.fake_runtime()
        check = prepare['check_runtime']
        self.assertEqual(check(rt, 'arm64'), ('orchard', hashes))
        for name in FEX:
            (rt / name).touch()
            with self.subTest(only=name), self.assertRaises(ValueError):
                check(rt, 'amd64')
            (rt / name).unlink()
        for name in ('share/wine/kmdf', 'lib/wine/aarch64-windows/Wdf01000.sys', 'lib/wine/i386-windows/Wdf01000.sys'):
            path = rt / name
            path.parent.mkdir(exist_ok=True)
            path.symlink_to('missing')
            with self.subTest(name=name), self.assertRaises(ValueError):
                check(rt, 'arm64')
            path.unlink()
        with (rt / 'share/wine/wine.inf').open('ab') as f:
            f.write(b'AddService=wDf01000,0,Orchard\n')
        with self.assertRaises(ValueError):
            check(rt, 'arm64')

    def test_requires_regular_contained_files(self):
        self.fake_runtime(fex=True)
        check = prepare['check_runtime']
        for name in ('runtime.json', 'bin/wine', 'share/wine/wine.inf', 'lib/wine/aarch64-unix', *FEX):
            path = self.rt / name
            outside = self.root / 'Outside'
            path.rename(outside)
            path.symlink_to(outside)
            with self.subTest(name=name), self.assertRaises(ValueError):
                check(self.rt, 'amd64')
            path.unlink()
            outside.rename(path)
        (self.rt / 'bin/wineserver').chmod(0o600)
        with self.assertRaises(ValueError):
            check(self.rt, 'arm64')
        (self.rt / 'bin/wineserver').chmod(0o700)
        path = self.rt / 'lib/wine/aarch64-windows/winedevice.exe'
        path.unlink()
        with self.assertRaises(ValueError):
            check(self.rt, 'arm64')
        path.mkdir()
        with self.assertRaises(ValueError):
            check(self.rt, 'arm64')

    def test_provision_uses_the_selected_loader_without_per_program_bundles(self):
        self.fake_runtime()
        out = prepare['create_workspace'](self.rt, self.root / 'Pinned loader')
        overrides = dict(WINELOADER='other', FINEWINE_LOADER='other.app/Contents/MacOS/wine',
                         FINEWINE_DOCK_NAMES='1', FINEWINE_GAME_PRESENCE='1', WINESERVER='other')
        # Stop on the first child; the same private environment is used for
        # wineboot, service registration, readback and server shutdown.
        with patch.dict(os.environ, overrides), patch('subprocess.run', side_effect=OSError('stop')) as run:
            with self.assertRaisesRegex(OSError, 'stop'):
                prepare['provision'](self.rt, out, b'input')
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0], [self.rt / 'bin/wine', 'wineboot', '--init'])
        env = run.call_args.kwargs['env']
        self.assertEqual(env['WINESERVER'], str(self.rt / 'bin/wineserver'))
        for key in ('WINELOADER', 'FINEWINE_LOADER'):
            self.assertNotIn(key, env)
        for key in ('FINEWINE_DOCK_NAMES', 'FINEWINE_GAME_PRESENCE'):
            self.assertEqual(env[key], '0')

    def test_workspace_runtime_binding(self):
        hashes = self.fake_runtime(fex=True)
        (self.rt / 'lib/wine/aarch64-windows/other.dll').write_bytes(b'unrelated')

        def provision(rt, out, data):
            self.assertEqual(rt, self.rt)
            self.assertEqual(data, b'Orchard input')
            self.assertFalse(os.path.lexists(out / 'kmdf.json'))

        for arch in ('arm64', 'amd64'):
            with self.subTest(arch=arch):
                out = self.root / f'Orchard Lab {arch}'
                result, errors = self.run_prepare(arch, out, provision)
                self.assertEqual(result, 0, errors)
                record = json.loads((out / 'kmdf.json').read_bytes())
                self.assertIs(type(record['formatVersion']), int)
                expected = {k: v for k, v in hashes.items() if arch == 'amd64' or k not in FEX}
                self.assertEqual(record, dict(runtime='orchard', arch=arch, formatVersion=1,
                                              sha256=hashlib.sha256(b'Orchard input').hexdigest(), runtimeFiles=expected))

    def test_changed_runtime_keeps_unpublished_workspace(self):
        hashes = self.fake_runtime(fex=True)
        for i, name in enumerate(hashes):
            with self.subTest(name=name):
                def provision(rt, out, data):
                    # Even whitespace in runtime.json changes the binding without changing the ID.
                    with (rt / name).open('ab') as f:
                        f.write(b'\n')

                out = self.root / f'Lab {i}'
                result, errors = self.run_prepare('amd64' if name in FEX else 'arm64', out, provision)
                self.assertEqual(result, 1)
                self.assertIn('runtime changed during setup', errors)
                self.assertTrue((out / 'pfx/drive_c').is_dir())
                self.assertFalse(os.path.lexists(out / 'kmdf.json'))

    def test_revalidates_runtime_before_publication(self):
        self.fake_runtime()

        def provision(rt, out, data):
            (rt / 'share/wine/kmdf').mkdir()

        out = self.root / 'Lab'
        result, errors = self.run_prepare('arm64', out, provision)
        self.assertEqual(result, 1)
        self.assertIn('unprovisioned', errors)
        self.assertTrue((out / 'pfx').is_dir())
        self.assertFalse(os.path.lexists(out / 'kmdf.json'))

    def test_failed_write_does_not_publish_partial_marker(self):
        self.fake_runtime()
        out = self.root / 'Lab'

        def fail_write(record, f, **kwargs):
            f.write('{')
            raise OSError('write interrupted')

        with patch('json.dump', fail_write):
            result, errors = self.run_prepare('arm64', out, lambda *args: None)
        self.assertEqual(result, 1)
        self.assertIn('write interrupted', errors)
        self.assertTrue((out / 'pfx').is_dir())
        self.assertFalse(os.path.lexists(out / 'kmdf.json'))

    def test_does_not_replace_existing_marker(self):
        self.fake_runtime()
        out = self.root / 'Lab'

        def provision(rt, workspace, data):
            (workspace / 'kmdf.json').write_bytes(b'keep')

        result, errors = self.run_prepare('arm64', out, provision)
        self.assertEqual(result, 1, errors)
        self.assertEqual((out / 'kmdf.json').read_bytes(), b'keep')

    def test_persisted_settings(self):
        status = 'TYPE : 1\nSTATE : 1 STOPPED\nWIN32_EXIT_CODE : 1077 (0x435)\nSERVICE_EXIT_CODE : 0\n'
        service = ('Type REG_DWORD 0x1\nStart REG_DWORD 0x3\nErrorControl REG_DWORD 0x1\n'
                   'ImagePath REG_EXPAND_SZ C:\\windows\\system32\\drivers\\Wdf01000.sys\n')
        mapping = 'Service REG_SZ Wdf01000\n'
        check = prepare['readback']
        check(status, service, mapping)
        for bad in (status.replace('1077', '0'), status.replace('TYPE : 1', 'TYPE : 10'),
                    status.replace('STATE : 1', 'STATE : 4')):
            with self.assertRaises(ValueError):
                check(bad, service, mapping)
        for bad in (service.replace('0x3', '0x2'), service.replace('Wdf01000.sys', 'Other.sys'),
                    service + service, 'Start REG_DWORD 0x2\n' + service, service + 'Type\n'):
            with self.assertRaises(ValueError):
                check(status, bad, mapping)
        for bad in ('', mapping.replace('REG_SZ', 'REG_EXPAND_SZ'), mapping.replace('Wdf01000', 'Other'), mapping * 2):
            with self.assertRaises(ValueError):
                check(status, service, bad)


if __name__ == '__main__':
    unittest.main()
