#!/usr/bin/env python3
"""Offline runner tests. Use dummy process helpers, never FEX or Wine."""

import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import uuid


RUNNER = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/runner.py'
RUNTIME = 'fex-darwin-x64'
FAKE_BACKEND = r'''
import json, os, signal, subprocess, sys, time
from pathlib import Path

if len(sys.argv) == 2:
    # The wrapper exits immediately on TERM, but its guest takes time to stop.
    state = Path(sys.argv[1])
    def shutdown(*args):
        (state / 'draining').touch()
        deadline = time.monotonic() + 10
        while not (state / 'release').exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        (state / 'drained').touch()
        sys.exit(0)
    signal.signal(signal.SIGTERM, shutdown)
    if (state / 'stubborn').exists():
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    (state / 'ready').touch()
    time.sleep(20)
    sys.exit(0)

root = Path(__file__).parent
state, request = map(Path, sys.argv[1:])
assert state.is_absolute() and request.is_absolute()
assert 'WINEPREFIX' not in os.environ
assert 'FINEWINE_FEX_LAUNCH_ID' not in os.environ
assert os.path.samestat(state.stat(), os.fstat(int(os.environ['FINEWINE_FEX_LOCK_FD'])))
assert not (state / 'exit-code').exists()
config = json.loads((root / 'behavior').read_text())
if config.get('ignore_term'):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
record = dict(state=str(state), request=str(request), files=sorted(p.name for p in request.iterdir()),
              scratch=os.environ.get('TMPDIR'), launch=os.environ['FINEWINE_FEX_SUPERVISED_LAUNCH'],
              argv=(request / 'argv').read_bytes().decode('utf-8'),
              cwd=(request / 'cwd').read_bytes().decode('utf-8'),
              settings=json.loads((request / 'options').read_bytes()))
if (request / 'input.exe').exists():
    record['input'] = (request / 'input.exe').read_bytes().hex()
with (root / 'calls').open('a') as f:
    print(json.dumps(record), file=f)
sys.stdout.buffer.write(b'guest\x00\xffoutput')
sys.stderr.write(config.get('diagnostic', 'backend diagnostic\n'))
if config.get('crash'):
    if config.get('stubborn'):
        (state / 'stubborn').touch()
    worker = subprocess.Popen([sys.executable, __file__, state], close_fds=True,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    while not (state / 'ready').exists() and worker.poll() is None:
        time.sleep(0.01)
    (state / 'release').touch()
    os._exit(23)
elif config.get('wrapper'):
    # Do not rely on inheriting the lock FD or a pipe to detect the slow child.
    subprocess.run([sys.executable, __file__, state], close_fds=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
elif config.get('wait'):
    (state / 'ready').touch()
    time.sleep(30)
if config.get('code', '0\n') is not None:
    (state / 'exit-code').write_bytes(config.get('code', '0\n').encode())
sys.exit(config.get('status', 0))
'''


class RunnerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / 'Installed FEX'
        self.home = self.base / ('Long home ' * 10 + '用户')
        self.root.mkdir()
        self.home.mkdir()
        self.runner = self.root / 'runner.py'
        shutil.copy(RUNNER, self.runner)
        self.assets = ('bin/fexdarwin-run', 'bin/wsd', 'bin/FineWineRunnerPlan', 'probes/wine-session.sh', 'verify-images.py',
                       'sysroot/bin/sh', 'opt/wine-devel/bin/wine', 'opt/wine-devel/bin/wineserver')
        for name in self.assets:
            item = self.root / name
            item.parent.mkdir(parents=True, exist_ok=True)
            item.touch(mode=0o700)
        plan = self.root / 'bin/FineWineRunnerPlan'
        plan.write_text('#!' + sys.executable + '\n' + r'''
import json, sys, os
settings = json.load(sys.stdin)
assert set(os.environ).isdisjoint({'WINEPREFIX','WINEDEBUG','DYLD_LIBRARY_PATH','PATH'})
if settings.get('bad'):
    print('invalid FineWine prefix settings', file=sys.stderr)
    sys.exit(126)
print(json.dumps({'plan': settings.get('testID', 'default')}))
''')
        backend = self.root / 'run-fex'
        backend.write_text('#!' + sys.executable + '\n' + FAKE_BACKEND)
        backend.chmod(0o700)
        self.behavior()
        self.prefix = self.base / 'FineWine prefix'
        self.metadata = dict(id=str(uuid.uuid4()).upper(), runtimeID=RUNTIME, runnerTarget='x64')
        self.state_root = self.home / 'Library/Application Support/FineWine-FEX-Darwin'
        self.state = self.state_root / self.metadata['id'].lower()
        self.write_prefix(self.prefix)
        self.result = self.base / 'run.result.json'
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.base), PATH=str(self.root),
                        WINEPREFIX=str(self.base / 'must not inherit'))

    def write_prefix(self, directory, **changes):
        directory.mkdir(exist_ok=True)
        (directory / 'finewine.json').write_text(json.dumps(dict(self.metadata, **changes)))

    def behavior(self, **kwargs):
        (self.root / 'behavior').write_text(json.dumps(kwargs))

    def calls(self):
        return [json.loads(line) for line in (self.root / 'calls').read_text().splitlines()]

    def argv(self, command, *args, prefix=None, target='x64'):
        argv = [sys.executable, '-B', self.runner, command]
        if command not in ('hello', 'targets'):
            argv.extend(['--prefix', prefix or self.prefix])
            if command != 'running':
                argv.extend(['--target', target])
        return [*argv, *args]

    def call(self, *args, status=0, **kwargs):
        p = subprocess.run(self.argv(*args, **kwargs), env=self.env, cwd=self.prefix,
                           capture_output=True, timeout=8)
        self.assertEqual(p.returncode, status, (args, p.stdout, p.stderr))
        self.assertNotIn(b'Traceback', p.stderr)
        return p

    def query(self, *args, **kwargs):
        return json.loads(self.call(*args, **kwargs).stdout)

    def test_queries_are_offline(self):
        hello = self.query('hello')
        self.assertEqual((hello['protocol'], hello['runner'], hello['features']),
                         (1, RUNTIME, ['fex.darwin.v1', 'fex.display.v1', 'fex.metal-hud.v1', 'fex.rounded-windows.v1', 'fex.locale.v1']))
        self.assertEqual([t['id'] for t in self.query('targets')['targets']], ['x64'])
        self.assertTrue(self.query('check')['ok'])
        programs = self.query('programs', '--icons', self.base / 'icons')['programs']
        self.assertEqual({p['key']: p['path'] for p in programs}, {
            'architecture': r'C:\windows\system32\fex-x64-guest.exe',
            'driver': r'C:\windows\system32\fex-x64-driver.exe',
            'display': r'C:\windows\system32\fex-x64-window.exe',
            'd3d11': r'C:\windows\system32\fex-x64-d3d.exe',
        })
        for program in programs:
            self.assertTrue(program['path'].startswith('C:\\windows\\'))
            self.assertEqual(program['source'], 'start_menu')
        self.assertEqual(self.query('running'), {'running': []})
        self.assertEqual(self.query('stop', '--force'), {'stopped': 0})
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def assert_invalid_prefix(self, **kwargs):
        answer = self.query('check', status=1, **kwargs)
        self.assertFalse(answer['ok'])
        self.assertTrue(answer['reason'])
        self.call('launch', '--app-key', 'architecture', status=126, **kwargs)

    def test_display_label_uses_only_the_unique_saved_program(self):
        path = r'C:\Programs\launcher.exe'
        saved = dict(windowsPath=path.upper(), name='测试 · Game')
        for rows, expected in (([saved], saved['name']), ([saved, saved], 'launcher'),
                               ([dict(saved, name='bad\\name')], 'launcher'),
                               ([dict(saved, name='bad\nname')], 'launcher'),
                               ([dict(saved, isCommand=True)], 'launcher'),
                               ([dict(saved, runnerKey='demo')], 'launcher'),
                               ([None, dict(saved, windowsPath=r'C:\Other\launcher.exe')], 'launcher')):
            self.write_prefix(self.prefix, programs=rows)
            self.call('launch', '--path', path, '--arg', 'invisible argument')
            self.assertEqual(self.calls()[-1]['settings']['programName'], expected)

    def test_display_label_is_not_a_window_title_path_or_command_line(self):
        self.call('launch', '--path', r'C:\Programs\示例 App.exe', '--arg', 'not part of the name')
        self.call('tool', '--tool', 'notepad')
        app, tool = self.calls()
        self.assertEqual(app['settings']['programName'], '示例 App')
        self.assertEqual(tool['settings']['programName'], 'notepad')

    def test_fullscreen_requires_signed_display_digest_and_matching_app(self):
        feature = 'fex.fullscreen.v1'
        record = self.root / 'backend.json'
        original = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        original.write_bytes(b'A' * 65536 + b'B')
        digest = hashlib.sha256(original.read_bytes()).hexdigest()
        os.link(original, app)
        self.assertNotIn(feature, self.query('hello')['features'])
        # Exercise malformed records in-process; use the real hello CLI for
        # positive cases and byte mismatches between the two display paths.
        supported = runpy.run_path(str(self.runner))['supports_fullscreen']
        for value in ({}, {'fullscreen': None}, {'fullscreen': True}, {'fullscreen': digest.upper()},
                      {'fullscreen': digest[:-1]}, {'fullscreen': '0' * 64}):
            with self.subTest(record=value):
                record.write_text(json.dumps(value))
                self.assertFalse(supported())
        record.write_text('{')
        self.assertFalse(supported())
        record.write_text(json.dumps({'fullscreen': digest}))
        self.assertEqual(self.query('hello')['features'].count(feature), 1)
        app.unlink()
        self.assertNotIn(feature, self.query('hello')['features'])
        shutil.copy(original, app)
        self.assertIn(feature, self.query('hello')['features'])
        app.chmod(0o600)
        self.assertFalse(supported())
        app.chmod(0o700)
        app.write_bytes(b'A' * 65536 + b'C')
        self.assertNotIn(feature, self.query('hello')['features'])
        record.write_text(json.dumps({'fullscreen': hashlib.sha256(app.read_bytes()).hexdigest()}))
        self.assertNotIn(feature, self.query('hello')['features'])
        app.unlink()
        app.symlink_to(original)
        record.write_text(json.dumps({'fullscreen': digest}))
        self.assertNotIn(feature, self.query('hello')['features'])
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def test_presentation_capabilities_require_matched_helpers(self):
        def component(path, data):
            f = self.root / path
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(data)
            f.chmod(0o700)
            return hashlib.sha256(data).hexdigest()

        def active():
            return set(self.query('hello')['features']) & {'fex.metalfx.v1', 'fex.shader-overlay.v1'}

        app = 'FineWine FEX Display.app/Contents/MacOS/wsd'
        renderer = 'graphics/dxmt-native.framework/Versions/A/dxmt-native'
        release = dict(fullscreen=component('bin/wsd', b'signed'))
        component(app, b'signed')
        record = self.root / 'backend.json'
        record.write_text(json.dumps(release))
        self.assertEqual(active(), set())
        release['presentation'] = dict(metalFX=True, plan=component('bin/FineWineRunnerPlan', b'plan'),
                                       shaderIPC=component(renderer, b'counters'))
        record.write_text(json.dumps(release))
        self.assertEqual(active(), {'fex.metalfx.v1', 'fex.shader-overlay.v1'})
        component(renderer, b'stock')
        self.assertEqual(active(), {'fex.metalfx.v1'})
        component(renderer, b'counters')
        component('bin/FineWineRunnerPlan', b'old plan')
        self.assertEqual(active(), set())
        component('bin/FineWineRunnerPlan', b'plan')
        component(app, b'old app')
        self.assertEqual(active(), set())

    def test_native_ui_requires_the_correct_display_plan_and_wine_clients(self):
        release = runpy.run_path(str(RUNNER.with_name('build.py')))
        metadata = runpy.run_path(str(RUNNER))
        menu, progress, font = 'fex.native-menus.v1', 'fex.native-progress.v1', 'fex.native-font.v1'
        wine = self.root / metadata['WINE_LIB']
        for group in metadata['NATIVE_UI'].values():
            for path in group:
                (wine / path).parent.mkdir(exist_ok=True, parents=True)
                (wine / path).write_bytes(path.encode())
                (wine / path).chmod(0o644)
        host = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        host.write_bytes(b'signed')
        shutil.copy(host, app)
        release['graphics_manifest'](self.root, False, signed_display=host)
        record = self.root / 'backend.json'
        info = json.loads(record.read_text())
        info['presentation']['shaderIPC'] = 'a' * 64  # missing renderer must not drop independent capabilities
        record.write_text(json.dumps(info))

        def active():
            return set(self.query('hello')['features']) & {menu, progress, font}

        self.assertEqual(active(), {menu, progress, font})
        for path, expected in [('x86_64-windows/browseui.dll', {menu, font}), ('x86_64-windows/wineboot.exe', {menu, font}),
                               ('x86_64-unix/win32u.so', {progress}), ('x86_64-windows/user32.dll', {progress}),
                               ('x86_64-windows/comctl32_v6.dll', {progress, font}), ('x86_64-unix/wineobelisk.so', {font})]:
            client = wine / path
            client.write_bytes(b'unmatched')
            self.assertEqual(active(), expected)
            client.unlink()
            self.assertEqual(active(), expected)
            client.write_bytes(path.encode())
        app.write_bytes(b'old')
        self.assertEqual(active(), set())
        shutil.copy(host, app)
        (self.root / 'bin/FineWineRunnerPlan').write_bytes(b'old')
        self.assertEqual(active(), set())
        self.assertFalse(self.state_root.exists())

    def test_native_controls_require_all_drawing_clients_and_the_policy(self):
        build = runpy.run_path(str(RUNNER.with_name('build.py')))
        runner = runpy.run_path(str(RUNNER))
        wine = self.root / runner['WINE_LIB']
        for paths in runner['NATIVE_UI'].values():
            for name in paths:
                file = wine / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b'old')
        host = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        for group in (*runner['SETTINGS_CONSUMERS'].values(), runner['INSTALLER_CONSUMERS'], runner['SETTINGS_COMMON']):
            for path in group:
                file = self.root / path
                if not file.exists() or not file.stat().st_size:
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.write_bytes(path.encode())
                    file.chmod(0o700)
        feature = 'fex.native-controls.v1'
        modules = {host: b'FineWine.Controls.WSD.v1\0',
                   wine / 'x86_64-unix/wineobelisk.so': b'FineWine.Controls.Unix.v1\0',
                   wine / 'x86_64-unix/win32u.so': b'FINEWINE_FEX_GRAY_TEXT\0',
                   self.root / 'run-fex': b'drawMacControls FINEWINE_FEX_GRAY_TEXT',
                   self.root / 'bin/FineWineRunnerPlan': b'drawMacControls'}
        for name in ('user32', 'comctl32', 'comctl32_v6', 'uxtheme'):
            modules[wine / f'x86_64-windows/{name}.dll'] = b'FineWine.Controls.PE.v1\0'
        for skip in (*modules, None):
            for file, marker in modules.items():
                file.write_bytes(b'old' if file == skip else marker)
            shutil.copy(host, app)
            build['graphics_manifest'](self.root, False, signed_display=host, settings=True)
            self.assertEqual(feature in self.query('hello')['features'], skip is None, str(skip))
        for token in (b'drawMacControls', b'FINEWINE_FEX_GRAY_TEXT'):
            (self.root / 'run-fex').write_bytes(token)
            build['graphics_manifest'](self.root, False, signed_display=host, settings=True)
            self.assertNotIn(feature, self.query('hello')['features'])
        (self.root / 'run-fex').write_bytes(modules[self.root / 'run-fex'])
        build['graphics_manifest'](self.root, False, signed_display=host, settings=True)
        gdi = wine / 'x86_64-unix/win32u.so'
        gdi.write_bytes(b'old')
        self.assertNotIn(feature, self.query('hello')['features'])
        gdi.write_bytes(modules[gdi])
        relay = self.root / 'run-fex'
        relay.write_bytes(b'old')
        self.assertNotIn(feature, self.query('hello')['features'])
        relay.write_bytes(modules[relay])
        self.assertIn(feature, self.query('hello')['features'])
        (wine / 'x86_64-windows/comctl32.dll').write_bytes(b'other')
        self.assertNotIn(feature, self.query('hello')['features'])

    def test_native_tray_requires_both_endpoints_and_the_actual_explorer(self):
        build = runpy.run_path(str(RUNNER.with_name('build.py')))
        runner = runpy.run_path(str(RUNNER))
        wine = self.root / runner['WINE_LIB']
        for paths in runner['NATIVE_UI'].values():
            for name in paths:
                file = wine / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b'old')
        host = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        feature = 'fex.native-tray.v1'
        for skip in ('WSD', 'Unix', None):
            for file, kind in ((host, 'WSD'), (wine / 'x86_64-unix/wineobelisk.so', 'Unix')):
                file.write_bytes(b'old' if kind == skip else f'FineWine.Tray.{kind}.v1\0'.encode())
            shutil.copy(host, app)
            build['graphics_manifest'](self.root, False, signed_display=host)
            self.assertEqual(feature in self.query('hello')['features'], skip is None)
        (wine / 'x86_64-windows/explorer.exe').write_bytes(b'changed')
        self.assertNotIn(feature, self.query('hello')['features'])

    def test_pickers_are_independent_of_each_other_and_the_file_dialog_modules(self):
        build = runpy.run_path(str(RUNNER.with_name('build.py')))
        runner = runpy.run_path(str(RUNNER))
        wine = self.root / runner['WINE_LIB']
        for paths in runner['NATIVE_UI'].values():
            for name in paths:
                file = wine / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b'old')
        host = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        modules = [(host, 'WSD'), (wine / 'x86_64-unix/wineobelisk.so', 'Unix'),
                   (wine / 'x86_64-windows/comdlg32.dll', 'PE')]
        features = {'Color': 'fex.native-color.v1', 'Font': 'fex.native-font-picker.v1'}
        for contract, feature in features.items():
            other = next(key for key in features if key != contract)
            for skip in ('WSD', 'Unix', 'PE', None):
                for file, kind in modules:
                    data = f'FineWine.{other}.{kind}.v1\0'.encode()
                    if kind != skip:
                        data += f'FineWine.{contract}.{kind}.v1\0'.encode()
                    file.write_bytes(data)
                shutil.copy(host, app)
                build['graphics_manifest'](self.root, False, signed_display=host)
                reported = self.query('hello')['features']
                self.assertIn('fex.native-files.v1', reported)
                self.assertIn(features[other], reported)
                self.assertEqual(feature in reported, skip is None)
        record = self.root / 'backend.json'
        spec = json.loads(record.read_bytes())
        del spec['presentation']['nativeExtensions']
        record.write_text(json.dumps(spec))
        self.assertTrue(set(features.values()).isdisjoint(self.query('hello')['features']))
        for module in [modules[-1][0], wine / 'x86_64-windows/wineobelisk.drv']:
            original = module.read_bytes()
            build['graphics_manifest'](self.root, False, signed_display=host)
            module.write_bytes(b'changed')
            self.assertTrue(set(features.values()).isdisjoint(self.query('hello')['features']))
            module.write_bytes(original)

    def staged_settings(self):
        runner = runpy.run_path(str(self.runner))
        host = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        for groups in (runner['NATIVE_UI'].values(), runner['SETTINGS_CONSUMERS'].values(),
                       (runner['INSTALLER_CONSUMERS'], runner['SETTINGS_COMMON'])):
            for group in groups:
                for name in group:
                    path = self.root / (runner['WINE_LIB'] if name.startswith('x86_64-') else '') / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    if not path.exists() or not path.stat().st_size:
                        path.write_bytes(name.encode())
                        path.chmod(0o700)
        return runner, host, app

    def test_shared_native_digests_are_explicit_path_bound_and_cached_only_for_this_call(self):
        runner, host, app = self.staged_settings()
        shutil.copy(host, app)
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        manifest(self.root, False, signed_display=host, settings=True)
        record = json.loads((self.root / 'backend.json').read_bytes())['presentation']
        name = 'x86_64-windows/user32.dll'
        path = runner['WINE_LIB'] + name
        self.assertEqual(record['nativeUI'][name], 'settings')
        expected = record['settings'][path]
        features = runner['presentation_features']
        check = Mock(wraps=runner['component_matches'])
        font = 'fex.native-font.v1'
        with patch.dict(features.__globals__, ROOT=self.root, component_matches=check):
            self.assertIn(font, features(record))
            self.assertEqual(sum(c.args[0] == path for c in check.call_args_list), 1)
            del record['settings'][path]
            self.assertNotIn(font, features(record))
            record['settings'][path] = expected
            for bad in (None, True, [], 'x86_64-windows/kernelbase.dll', '0' * 64):
                record['nativeUI'][name] = bad
                self.assertNotIn(font, features(record))
            record['nativeUI'][name] = expected
            self.assertIn(font, features(record))
            record['nativeUI'][name] = 'settings'
            (self.root / path).write_bytes(b'replaced')
            self.assertNotIn(font, features(record))

    def test_shader_receipt_reuses_only_the_fixed_renderer_and_rechecks_each_hello(self):
        runner, host, app = self.staged_settings()
        shutil.copy(host, app)
        relay = self.root / 'run-fex'
        shutil.copy(RUNNER.with_name('run-fex'), relay)
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        path = runner['RENDERER']
        image = self.root / path
        image.write_bytes(b'FW_DXMT_RECIPES_DIR\0.dxmtrecipe\0')
        image.chmod(0o755)
        overlay, replay = 'fex.shader-overlay.v1', 'fex.dxmt-recipes.v1'

        def seal(settings):
            manifest(self.root, False, signed_display=host, shader_activity=True, settings=settings)
            return json.loads((self.root / 'backend.json').read_bytes())['presentation']

        legacy = seal(False)
        current = seal(True)
        self.assertEqual(current['shaderIPC'], 'settings')
        self.assertEqual(current['settings'][path], legacy['shaderIPC'])
        features = runner['presentation_features']
        checked = Mock(wraps=runner['component_matches'])
        with patch.dict(features.__globals__, ROOT=self.root, component_matches=checked):
            self.assertTrue({overlay, replay}.issubset(features(current)))
            self.assertEqual(sum(c.args[0] == path for c in checked.call_args_list), 1)
            self.assertIn(overlay, features(legacy))
            self.assertNotIn(replay, features(legacy))
            for bad in (None, True, [], 'settings/' + path, '0' * 64):
                self.assertNotIn(overlay, features(dict(current, shaderIPC=bad)))
            del current['settings'][path]
            self.assertNotIn(overlay, features(current))
            current['settings'][path] = legacy['shaderIPC']
            image.chmod(0o644)
            self.assertNotIn(overlay, features(current))
            image.chmod(0o755)
            image.write_bytes(b'stale')
            self.assertTrue({overlay, replay}.isdisjoint(features(current)))
        relay.write_bytes(b'previous release')
        old_relay = seal(True)
        self.assertEqual(old_relay['shaderIPC'], old_relay['settings'][path])

    def test_live_metalfx_requires_signed_marker_plan_and_both_supervisors(self):
        _, host, app = self.staged_settings()
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        base, live = 'fex.metalfx.v1', 'fex.live-metalfx.v1'
        plan, relay = self.root / 'bin/FineWineRunnerPlan', self.root / 'run-fex'
        receipt = self.root / 'backend.json'
        host.write_bytes(b'signed\0FineWine.LiveMetalFX.WSD.v1\0')
        plan.write_bytes(b'metalFXUpscaling')
        shutil.copy(RUNNER.with_name('run-fex'), relay)

        def seal():
            shutil.copy(host, app)
            manifest(self.root, False, signed_display=host, settings=True)

        def check(expected, *, scaling=True):
            features = self.query('hello')['features']
            self.assertEqual(features.count(base), int(scaling))
            self.assertEqual(features.count(live), int(expected))

        seal()
        check(True)
        live_digest = json.loads(receipt.read_bytes())['presentation']['liveMetalFX']
        # Neither re-sealing legacy components nor copying just the live
        # receipt from a modern installation should grant the feature.
        for path, old in ((host, b'FineWine.LiveMetalFX.WSD.v10\0'), (plan, b'old'),
                          (relay, b'old'), (self.runner, self.runner.read_bytes() + b'\n')):
            with self.subTest(staged=path.name):
                saved = path.read_bytes()
                path.write_bytes(old)
                seal()
                check(False)
                mixed = json.loads(receipt.read_bytes())
                mixed['presentation']['liveMetalFX'] = live_digest
                receipt.write_text(json.dumps(mixed))
                check(False)
                path.write_bytes(saved)
        seal()
        check(True)
        for path in (self.runner, relay, plan, app, host):
            with self.subTest(replaced=path):
                saved = path.read_bytes()
                path.write_bytes(saved + b'\n')
                check(False, scaling=path in (self.runner, relay))
                path.write_bytes(saved)
        saved = receipt.read_bytes()
        for key in ('metalFX', 'liveMetalFX', 'plan', 'settings', 'runner.py', 'run-fex'):
            with self.subTest(missing=key):
                config = json.loads(saved)
                record = config['presentation']
                del (record if key in record else record['settings'])[key]
                receipt.write_text(json.dumps(config))
                check(False, scaling=key not in ('metalFX', 'plan'))
        receipt.write_bytes(saved)
        (self.root / 'probes/wine-session.sh').write_bytes(b'changed guest script')
        check(True)  # No dependency on Wine settings receipts or DXMT.

    def test_chromium_defaults_require_the_typed_plan_exact_relay_and_wide_consumer(self):
        runner, host, app = self.staged_settings()
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        feature, key = 'fex.chromium-defaults.v1', 'FINEWINE_CHROMIUM_FLAGS'
        plan, relay = self.root / 'bin/FineWineRunnerPlan', self.root / 'run-fex'
        consumer = self.root / runner['WINE_LIB'] / 'x86_64-windows/kernelbase.dll'
        receipt = self.root / 'backend.json'
        host.write_bytes(b'display')
        shutil.copy(host, app)
        shutil.copy(RUNNER.with_name('run-fex'), relay)
        plan.write_bytes(key.encode() + b' disableChromiumDefaults')
        consumer.write_bytes((key + '\0none\0').encode('utf-16le'))
        consumer.chmod(0o644)

        def seal():
            manifest(self.root, False, signed_display=host, settings=True)

        seal()
        features = self.query('hello')['features']
        self.assertEqual(features.count(feature), 1)
        self.assertNotIn('fex.compatibility-options.v1', features)
        marker = json.loads(receipt.read_bytes())['presentation']['chromiumDefaults']
        for path, old in [(plan, key.encode()), (plan, b'disableChromiumDefaults'),
                          (consumer, key.encode() + b'\0none\0'), (consumer, (key + '_OLD\0none\0').encode('utf-16le')),
                          (consumer, (key + '\0').encode('utf-16le')), (relay, relay.read_bytes() + b'\n'),
                          (self.runner, self.runner.read_bytes() + b'\n')]:
            with self.subTest(old=path.name):
                saved = path.read_bytes()
                path.write_bytes(old)
                self.assertNotIn(feature, self.query('hello')['features'])
                seal()
                self.assertNotIn(feature, self.query('hello')['features'])
                mixed = json.loads(receipt.read_bytes())
                mixed['presentation']['chromiumDefaults'] = marker
                receipt.write_text(json.dumps(mixed))
                self.assertNotIn(feature, self.query('hello')['features'])
                path.write_bytes(saved)
                seal()
        self.assertIn(feature, self.query('hello')['features'])
        consumer.unlink()
        self.assertNotIn(feature, self.query('hello')['features'])
        for name in (key, key.lower()):
            with self.assertRaises(runner['Failure']):
                runner['stage_windows_environment'](self.root, {name: 'none'})
        self.assertFalse((self.root / 'windows.env').exists())

    def staged_file_memory(self):
        runner, host, app = self.staged_settings()
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        keys = (b'WINE_DISABLE_SFN', b'WINE_RAM_REPORTING_BIAS')
        plan, relay = self.root / 'bin/FineWineRunnerPlan', self.root / 'run-fex'
        consumer = self.root / runner['WINE_LIB'] / 'x86_64-unix/ntdll.so'
        receipt = self.root / 'backend.json'
        host.write_bytes(b'display')
        shutil.copy(host, app)
        shutil.copy(RUNNER.with_name('run-fex'), relay)
        plan.write_bytes(b' '.join((*keys, b'fileMemoryOptions')))
        consumer.write_bytes(b'\0'.join((*keys, *(key + b'=' for key in keys), b'')))
        kernelbase = self.root / runner['WINE_LIB'] / 'x86_64-windows/kernelbase.dll'
        kernelbase.write_bytes(b'FineWine.MemoryLoad.Pages.v1\0')
        consumer.chmod(0o644)

        def seal():
            manifest(self.root, False, signed_display=host, settings=True)

        return runner, keys, plan, relay, consumer, receipt, seal

    def test_file_memory_requires_typed_plan_matching_relay_and_both_unix_literals(self):
        runner, keys, plan, relay, consumer, receipt, seal = self.staged_file_memory()
        feature = 'fex.file-memory-options.v1'

        def check(expected):
            features = self.query('hello')['features']
            self.assertEqual(features.count(feature), int(expected))
            self.assertNotIn('fex.compatibility-options.v1', features)

        seal()
        check(True)
        marker = json.loads(receipt.read_bytes())['presentation']['fileMemoryOptions']
        kernelbase = self.root / runner['WINE_LIB'] / 'x86_64-windows/kernelbase.dll'
        old = [(kernelbase, b'legacy'), (consumer, b'\0'.join((*keys, b''))),
               (plan, b' '.join(keys)), (relay, relay.read_bytes() + b'\n'),
               (self.runner, self.runner.read_bytes() + b'\n')]
        for key in keys:
            old.extend([(plan, b'fileMemoryOptions ' + key), (consumer, key + b'\0'),
                        (consumer, consumer.read_bytes().replace(key, key + b'_OLD')),
                        (consumer, consumer.read_bytes().replace(key, b'OLD_' + key))])
            for name in (key.decode(), key.decode().lower()):
                with self.assertRaises(runner['Failure']):
                    runner['stage_windows_environment'](self.root, {name: '1'})
        self.assertFalse((self.root / 'windows.env').exists())
        for path, data in old:
            with self.subTest(old=path.name, data=data[:48]):
                saved = path.read_bytes()
                path.write_bytes(data)
                check(False)
                seal()
                check(False)
                mixed = json.loads(receipt.read_bytes())
                mixed['presentation']['fileMemoryOptions'] = marker
                receipt.write_text(json.dumps(mixed))
                check(False)
                path.write_bytes(saved)
                seal()
        check(True)

    def test_file_memory_launch_rechecks_the_receipt_without_affecting_other_settings(self):
        runner, _, plan, _, consumer, receipt, seal = self.staged_file_memory()
        kernelbase = self.root / runner['WINE_LIB'] / 'x86_64-windows/kernelbase.dll'
        plan.write_bytes(plan.read_bytes() + b' FINEWINE_CHROMIUM_FLAGS disableChromiumDefaults')
        kernelbase.write_bytes(kernelbase.read_bytes() + 'FINEWINE_CHROMIUM_FLAGS\0none\0'.encode('utf-16le'))
        seal()
        run = runner['run']
        args = SimpleNamespace(app_key='architecture', path=None, share_downloads=False, launch_policy=None)

        def launch(**settings):
            with patch.dict(run.__globals__, options=Mock(return_value=dict(graphics=False, **settings)),
                            launch=lambda *args: args[5]):
                return run('launch', args, self.prefix, self.state, self.metadata)

        with patch.dict(run.__globals__, verified_display=Mock(side_effect=AssertionError('unexpected verification'))):
            self.assertEqual(launch(fileMemoryOptions={}), dict(graphics=False, fileMemoryOptions={}))
        options = dict(disableChromiumDefaults=True, fileMemoryOptions={'WINE_DISABLE_SFN': 1})
        check = Mock(wraps=runner['component_matches'])
        with patch.dict(run.__globals__, component_matches=check):
            file_only = dict(fileMemoryOptions=options['fileMemoryOptions'])
            self.assertEqual(launch(**file_only), dict(graphics=False, **file_only))
        checked = [call.args[0] for call in check.call_args_list]
        self.assertEqual(checked.count(str(consumer.relative_to(self.root))), 1)
        self.assertEqual(checked.count(str(kernelbase.relative_to(self.root))), 1)
        self.assertNotIn(runner['RENDERER'], checked)
        self.assertEqual(launch(**options), dict(graphics=False, **options))
        saved = receipt.read_bytes()
        for bad in (None, True, '0' * 64):
            config = json.loads(saved)
            record = config['presentation']
            if bad is None:
                del record['fileMemoryOptions']
            else:
                record['fileMemoryOptions'] = bad
            receipt.write_text(json.dumps(config))
            self.assertEqual(launch(**options), dict(graphics=False, disableChromiumDefaults=True))
        receipt.write_bytes(saved)
        original = kernelbase.read_bytes()
        kernelbase.write_bytes(b'replaced')
        self.assertEqual(launch(**options), dict(graphics=False))
        kernelbase.write_bytes(original)
        consumer.unlink()
        self.assertEqual(launch(**options), dict(graphics=False, disableChromiumDefaults=True))
        self.assertFalse(self.state_root.exists())

    def test_compatibility_options_require_consumer_and_relay_markers(self):
        runner, host, app = self.staged_settings()
        build = runpy.run_path(str(RUNNER.with_name('build.py')))
        feature = 'fex.compatibility-options.v1'
        display = b'FINEWINE_COMMAND_SHORTCUTS FINEWINE_KEEP_CAMERA_ROWS'
        socket = b'FINEWINE_DUALSTACK_IPV4_OPTIONS'
        plan = display + b' ' + socket + b' compatibilityOptions'
        inputs = {host: display, self.root / 'bin/FineWineRunnerPlan': plan, self.root / 'run-fex': plan,
                  self.root / runner['WINE_LIB'] / 'x86_64-unix/ntdll.so': socket}
        for missing in (*inputs, None):
            for path, markers in inputs.items():
                path.write_bytes(b'old' if path == missing else markers)
            shutil.copy(host, app)
            build['graphics_manifest'](self.root, False, signed_display=host, settings=True)
            self.assertEqual(feature in self.query('hello')['features'], missing is None)
        for path, markers in inputs.items():
            path.write_bytes(b'changed')
            self.assertNotIn(feature, self.query('hello')['features'])
            path.write_bytes(markers)

    def test_local_dxmt_recording_requires_opt_in_archive_and_verified_writer(self):
        runner = runpy.run_path(str(self.runner))
        manifest = runpy.run_path(str(RUNNER.with_name('build.py')))['graphics_manifest']
        feature = 'fex.dxmt-recipes.v1'
        host = self.root / 'bin/wsd'
        host.write_bytes(b'signed')
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        app.parent.mkdir(parents=True)
        shutil.copy(host, app)
        for groups in (runner['NATIVE_UI'].values(), runner['SETTINGS_CONSUMERS'].values(),
                       (runner['INSTALLER_CONSUMERS'], runner['SETTINGS_COMMON'])):
            for paths in groups:
                for name in paths:
                    if name.startswith(('x86_64-windows/', 'x86_64-unix/')):
                        name = runner['WINE_LIB'] + name
                    path = self.root / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    if not path.exists() or not path.stat().st_size:
                        path.write_bytes(name.encode())
                        path.chmod(0o700)
        image = self.root / runner['RENDERER']
        def enabled(value, *, graphics=True, archive=True):
            config = dict(graphics=graphics, tuneShaderCompilation=False, recordDXMT=True,
                          dxmt={'pipelineArchiveMiB': 0} if archive else {})
            with patch.dict(os.environ, FINEWINE_FEX_PREPARE_SHADERS=value, FINEWINE_SHADER_OVERLAY='off'), \
                    runner['shader_session'](self.home, config):
                self.assertNotIn('shaderFile', config)
                return config.get('recordDXMT') is True

        for data in (b'old', b'FW_DXMT_RECIPES_DIR\0', b'FW_DXMT_RECIPES_DIR\0.dxmtrecipe\0'):
            image.write_bytes(data)
            manifest(self.root, False, signed_display=host, shader_activity=True, settings=True)
            features = self.query('hello')['features']
            self.assertIn('fex.pipeline-archive.v1', features)
            self.assertIn('fex.shader-overlay.v1', features)
            self.assertEqual(feature in features, b'.dxmtrecipe' in data)
            self.assertEqual(enabled('1'), feature in features)
        self.assertFalse(enabled('1', archive=False))
        self.assertFalse(enabled('1', graphics=False))
        for false in ('', '0', 'yes', '/tmp'):
            self.assertFalse(enabled(false))
        image.write_bytes(b'unmatched')
        self.assertNotIn(feature, self.query('hello')['features'])
        self.assertFalse(enabled('1'))
        self.assertFalse(self.state_root.exists())

    def test_shader_counters_are_fresh_private_and_supervised(self):
        from unittest.mock import patch
        import struct
        session = runpy.run_path(str(self.runner))['shader_session']
        settings = dict(graphics=True, tuneShaderCompilation=False)
        with patch.dict(os.environ, FINEWINE_SHADER_OVERLAY='detailed',
                        FINEWINE_SHADER_NOTIFY='finewine.shaderoverlay.DualDev'):
            a, b = settings.copy(), settings.copy()
            with session(self.home, a), session(self.home, b):
                x, y = self.home / a['shaderFile'], self.home / b['shaderFile']
                self.assertNotEqual(x, y)
                self.assertEqual(x.stat().st_mode & 0o777, 0o600)
                self.assertEqual(a['shaderNotify'], 'finewine.shaderoverlay.DualDev')
                self.assertEqual(a['shaderOverlay'], 'detailed')
                x.write_bytes(b'x' * 48)
                self.assertEqual(struct.unpack('<II5Q', y.read_bytes()), (1, 48, 0, 0, 0, 0, 0))
            self.assertFalse(x.exists() or y.exists())
        for level, expected in [('off', 'off'), ('bad', 'compact')]:
            opts = settings.copy()
            with patch.dict(os.environ, FINEWINE_SHADER_OVERLAY=level, FINEWINE_SHADER_NOTIFY='not.ours'), \
                    session(self.home, opts):
                self.assertEqual(opts['shaderOverlay'], expected)
                self.assertNotIn('shaderNotify', opts)
                self.assertEqual('shaderFile' in opts, expected != 'off')

    def test_optional_direct3d12_probe(self):
        self.call('launch', '--app-key', 'd3d12', status=126)
        (self.root / 'windows').mkdir(exist_ok=True)
        (self.root / 'windows/d3d12.dll').touch()
        self.assertNotIn('d3d12', [p['key'] for p in self.query('programs')['programs']])
        (self.root / 'probes/fex-x64-d3d12.exe').touch()
        self.assertNotIn('fex.d3d12.v1', self.query('hello')['features'])
        verifier = self.root / 'verify-images.py'
        verifier.write_text("def check_graphics(base): raise ValueError('wrong pair')\n")
        self.assertNotIn('fex.d3d12.v1', self.query('hello')['features'])
        verifier.write_text('def check_graphics(base): return True\n')
        self.assertIn('fex.d3d12.v1', self.query('hello')['features'])
        self.assertIn('d3d12', [p['key'] for p in self.query('programs')['programs']])
        self.call('launch', '--app-key', 'd3d12')
        call, = self.calls()
        self.assertEqual(call['argv'], r'C:\windows\system32\fex-x64-d3d12.exe' + '\0rate\0')
        self.assertTrue(call['settings']['graphics'] and call['settings']['probe'])

    def test_dedicated_runner_prefix_only(self):
        self.assert_invalid_prefix(target='other')
        metadata = self.prefix / 'finewine.json'
        metadata.unlink()
        self.assert_invalid_prefix()
        for data in ('{', '[]', '{}', 'null'):
            metadata.write_text(data)
            self.assert_invalid_prefix()
        for changes in [dict(id=None), dict(id='../../x'), dict(id='0' * 32),
                        dict(runtimeID='wine'), dict(runnerTarget=None), dict(runnerTarget='arm64')]:
            with self.subTest(changes=changes):
                self.write_prefix(self.prefix, **changes)
                self.assert_invalid_prefix()
        self.write_prefix(self.prefix)
        for marker in ('system.reg', 'drive_c', 'dosdevices'):
            path = self.prefix / marker
            if marker == 'dosdevices':
                path.symlink_to('missing')
            else:
                path.touch()
            self.assert_invalid_prefix()
            path.unlink()
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def test_snapshot_prefix_cannot_bootstrap_missing_uuid_state(self):
        marker = self.prefix / '.finewine-snapshot'
        marker.touch()
        self.assert_invalid_prefix()
        marker.unlink()
        marker.symlink_to('missing')
        self.assert_invalid_prefix()
        self.assertTrue(marker.is_symlink())
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def test_incomplete_installation(self):
        for name in (*self.assets, 'run-fex'):
            with self.subTest(name=name):
                component = self.root / name
                missing = component.rename(self.root / 'missing')
                self.assertIn(name, self.query('check', status=1)['reason'])
                self.call('tool', '--tool', 'cmd', '--result', self.result, status=125)
                self.assertEqual(json.loads(self.result.read_text())['failure'], 'runner')
                missing.rename(component)
        (self.root / 'run-fex').chmod(0o600)
        self.call('launch', '--app-key', 'architecture', status=125)
        self.assertFalse((self.root / 'calls').exists())

    def test_result_refuses_collisions_even_on_failure(self):
        exe = self.base / 'selected.exe'
        exe.write_bytes(b'MZ example')
        notes = self.base / 'unrelated.json'
        notes.write_text('{"keep": true}')
        link = self.base / 'alias.json'
        link.symlink_to(notes)
        linked_dir = self.base / 'linked logs'
        linked_dir.symlink_to(self.prefix)
        self.state_root.mkdir(parents=True)
        for dest in (self.prefix / 'finewine.json', self.prefix / 'new.json', self.root / 'behavior',
                     self.state_root / 'report.json', exe, notes, link, linked_dir / 'new.json'):
            with self.subTest(dest=dest.name):
                before = dest.read_bytes() if dest.exists() else None
                self.call('run-file', '--file', exe, '--result', dest, status=126)
                self.assertEqual(dest.read_bytes() if dest.exists() else None, before)
        self.call('launch', '--app-key', 'missing', '--result', self.prefix / 'finewine.json', status=126)
        self.assertEqual(json.loads((self.prefix / 'finewine.json').read_text()), self.metadata)
        self.assertTrue(link.is_symlink())
        self.assertFalse((self.root / 'calls').exists())

    def test_swift_log_result_and_reuse(self):
        logs = self.base / 'Support/Logs/FEX x64 独立'
        logs.mkdir(parents=True)
        path = logs / '2026-12-30 11.00.00 Verify x64.result.json'
        self.call('launch', '--app-key', 'driver', '--result', path)
        self.assertEqual(json.loads(path.read_text())['exitCode'], 0)
        self.behavior(code='4294967295\n')
        self.call('launch', '--app-key', 'driver', '--result', path, status=255)
        self.assertEqual(json.loads(path.read_text())['exitCodeHex'], '0xFFFFFFFF')
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_unclaimed_state_and_redirected_parent_are_not_adopted(self):
        self.state.mkdir(parents=True)
        original = self.state / 'exit-code'
        original.write_text('not ours')
        self.assert_invalid_prefix()
        self.assertEqual(original.read_text(), 'not ours')
        self.assertFalse((self.state / 'runner.owner').exists())
        support = self.state_root.parent
        moved = support.rename(self.base / 'elsewhere')
        support.symlink_to(moved)
        self.write_prefix(self.prefix, id=str(uuid.uuid4()))
        self.assert_invalid_prefix()
        self.assertFalse((self.root / 'calls').exists())

    def test_incomplete_restore_blocks_all_prefix_commands(self):
        self.call('launch', '--app-key', 'driver')
        marker = self.state / '.finewine-restore'
        marker.mkdir()
        journal = marker / 'journal'
        journal.write_bytes(b'pending')
        output = self.state / 'exit-code'
        output.write_bytes(b'42\n')
        exe = self.base / 'setup.exe'
        exe.write_bytes(b'MZ')

        check = self.query('check', status=1)
        self.assertFalse(check['ok'])
        self.assertIn('restore', check['reason'])
        self.assertIn('FineWine', check['reason'])
        for command in ('programs', 'running', 'stop'):
            with self.subTest(command=command):
                self.assertIn(check['reason'].encode(), self.call(command, status=126).stderr)
        for args in (('launch', '--app-key', 'driver'), ('tool', '--tool', 'cmd'), ('run-file', '--file', exe)):
            with self.subTest(command=args[0]):
                self.call(*args, '--result', self.result, status=126)
                result = json.loads(self.result.read_bytes())
                self.assertEqual((result['failure'], result['reason']), ('refused', check['reason']))
        self.assertEqual(len(self.calls()), 1)
        self.assertEqual(journal.read_bytes(), b'pending')
        self.assertEqual(output.read_bytes(), b'42\n')
        self.assertEqual((self.state / 'runner.owner').read_bytes(), os.fsencode(self.prefix))
        marker.rename(self.base / 'recovered')
        self.assertTrue(self.query('check')['ok'])

    def test_claim_rechecks_restore_after_taking_uuid_lock(self):
        self.call('launch', '--app-key', 'driver')
        runner = runpy.run_path(str(self.runner))
        flock = fcntl.flock

        def lock_and_mark(fd, operation):
            flock(fd, operation)
            os.symlink('missing', '.finewine-restore', dir_fd=fd)

        self.addCleanup(os.chdir, Path.cwd())  # claim changes the working directory to the locked UUID.
        with patch.object(fcntl, 'flock', lock_and_mark), self.assertRaises(runner['Failure']) as error:
            with runner['claim'](self.prefix, self.state):
                self.fail('claimed a state with a pending restore')
        self.assertEqual(error.exception.kind, 'refused')
        self.assertIn('FineWine', str(error.exception))
        self.assert_invalid_prefix()  # Preflight must also notice the dangling link.
        self.assertEqual(os.readlink(self.state / '.finewine-restore'), 'missing')

    def test_claim_does_not_unlink_unexpected_control_entries(self):
        self.call('launch', '--app-key', 'driver')
        control = self.state / 'runner.sock'
        control.write_bytes(b'keep')
        self.call('launch', '--app-key', 'driver', status=126)
        self.assertEqual(control.read_bytes(), b'keep')
        control.unlink()
        output = self.state / 'exit-code'
        output.unlink(missing_ok=True)
        output.symlink_to(self.prefix / 'finewine.json')
        self.call('launch', '--app-key', 'driver', status=126)
        self.assertTrue(output.is_symlink())
        self.assertEqual(len(self.calls()), 1)

    def test_usage_errors_cannot_replace_prefix_metadata(self):
        path = self.prefix / 'finewine.json'
        self.call('launch', '--result', path, status=126)
        self.assertEqual(json.loads(path.read_bytes()), self.metadata)
        self.call('launch', '--result', self.result, status=127)
        self.assertEqual(json.loads(self.result.read_bytes())['failure'], 'usage')

    def test_result_created_during_launch_is_not_overwritten(self):
        p = self.start(self.prefix, self.state, self.result)
        self.result.write_text('different writer')
        self.assertEqual(self.query('stop'), {'stopped': 1})
        _, err = p.communicate(timeout=5)
        self.assertEqual(p.returncode, 125, err)
        self.assertEqual(self.result.read_text(), 'different writer')

    def test_stop_while_staging_input_prevents_backend_start(self):
        # A control connection queued during copy must be serviced before Popen.
        runner = runpy.run_path(str(self.runner))
        waiters = []
        with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as client:
            listener.bind(str(self.base / 'listener'))
            listener.listen()
            client.connect(str(self.base / 'listener'))
            client.sendall(b'K')
            try:
                with patch.object(signal, 'signal'), patch.object(subprocess, 'Popen') as spawn:
                    answer = runner['supervise'](listener, self.state, self.base, -1, 'Setup', waiters, io.BytesIO(b'input'))
                    self.assertEqual(answer, ('terminated', 137))
                    spawn.assert_not_called()
            finally:
                for conn in waiters:
                    conn.close()

    def test_launch_bytes_streams_and_result(self):
        self.behavior(code='3221225477\n', diagnostic='backend diagnostic')
        path, cwd = r'C:\Program Files\测试.exe', r'C:\工作 目录'
        args = ['--something', 'two words', '', '$HOME; $(touch surprise) & "x"', '--result', 'other', '🍇', '']
        p = self.call('launch', '--path', path, '--cwd', cwd, *[s for a in args for s in ('--arg', a)],
                      '--wait', 'tree', '--result', self.result, status=5)
        self.assertEqual(p.stdout, b'guest\x00\xffoutput')
        self.assertIn(b'backend diagnostic', p.stderr)
        self.assertEqual(p.stderr.splitlines()[-1], b'fex-darwin-x64: exit 3221225477 (0xC0000005)')
        result = json.loads(self.result.read_text())
        self.assertEqual((result['protocol'], result['status'], result['exitCode'], result['exitCodeHex']),
                         (1, 'exited', 3221225477, '0xC0000005'))
        self.assertIsNone(result['failure'])
        self.assertEqual(stat.S_IMODE(self.result.stat().st_mode), 0o600)
        call, = self.calls()
        self.assertEqual(Path(call['state']), self.state)
        self.assertFalse(Path(call['request']).exists())
        self.assertEqual(call['files'], ['argv', 'cwd', 'options'])
        self.assertEqual(call['argv'], '\0'.join([path, *args, '']))
        self.assertEqual(call['cwd'], cwd)
        self.assertEqual([p.name for p in self.prefix.iterdir()], ['finewine.json'])

    def test_verification_app_keys(self):
        self.call('launch', '--app-key', 'architecture')
        self.call('launch', '--app-key', 'driver')
        calls = self.calls()
        self.assertEqual([c['argv'] for c in calls], [
            r'C:\windows\system32\fex-x64-guest.exe' + '\0--services\0',
            r'C:\windows\system32\fex-x64-driver.exe' + '\0'])
        self.assertEqual(len({c['request'] for c in calls}), len(calls))
        self.assertTrue(all(c['cwd'] == '' and not Path(c['request']).exists() for c in calls))

    def test_installed_game_lookup_reprojects_only_guest_defaults(self):
        apply_guest = runpy.run_path(str(RUNNER.with_name('run-fex')))['apply_guest_settings']
        plan = self.root / 'bin/FineWineRunnerPlan'
        plan.write_text('#!' + sys.executable + '\n' + r'''
import json, os, sys
from pathlib import Path
request = json.load(sys.stdin)
if len(sys.argv) > 1:
    assert sys.argv[1] == '--apply-unreal' and os.path.isdir(int(sys.argv[2]))
    assert request['windowsPath'] == r'C:\Games\game.exe'
    sys.stdout.write(Path('marker').read_text())
    sys.exit(0)
launch = request['launch']
assert request['settings']['gameFixChanges']['off'] == ['unrealEngine']
app = launch.get('steamAppID')
guest = {'WINE_HEAP_ZERO_MEMORY': '1'} if app == '553850' else {}
dlls = {'ddraw': 'n,b'} if app == '500810' else {}
print(json.dumps(dict(unreal={}, guestEnvironment=guest, dllOverrides=dlls,
                      prependArguments=['-from-id'] if app else ['-original'], probeOnly=bool(app))))
''')
        path = r'C:\Games\game.exe'
        marker = self.root / 'marker'
        settings = dict(gameFixChanges={'off': ['unrealEngine']})
        self.write_prefix(self.prefix, settings=settings)
        original = (self.prefix / 'finewine.json').read_bytes()
        for app in ('553850', '500810', ''):
            marker.write_text(app)
            self.call('launch', '--path', path, '--arg', '-original')
            call = self.calls()[-1]
            self.assertEqual(call['argv'], path + '\0-original\0')
            self.assertFalse(call['settings']['probeOnly'])
            guest = {'WINEDLLOVERRIDES': 'winemenubuilder.exe=d;winedbg.exe=d'}
            expected = guest.copy()
            if app == '553850':
                expected['WINE_HEAP_ZERO_MEMORY'] = '1'
            if app == '500810':
                expected['WINEDLLOVERRIDES'] += ';ddraw=n,b'
            apply_guest(call['settings'], guest)
            self.assertEqual(guest, expected)
            self.assertNotIn('steamAppID', call['settings'])
        self.assertEqual((self.prefix / 'finewine.json').read_bytes(), original)
        marker.write_text('553850')
        self.write_prefix(self.prefix, settings=settings, steamAppID='500810')
        self.call('launch', '--path', path)
        self.assertEqual(self.calls()[-1]['settings']['dllOverrides'], {'ddraw': 'n,b'})
        self.write_prefix(self.prefix, settings=dict(settings, gameFixes=False))
        self.call('launch', '--path', path)
        self.assertEqual(self.calls()[-1]['settings']['guestEnvironment'], {})
        marker.write_text('553850\nextra')
        self.write_prefix(self.prefix, settings=settings)
        policy = self.base / f'finewine-fex-launch-{uuid.uuid4()}.json'
        policy.write_text(json.dumps(dict(isCommand=True, arguments=[], environment=[])))
        policy.chmod(0o600)
        self.call('launch', '--path', path, '--launch-policy', policy)
        settings = self.calls()[-1]['settings']
        self.assertEqual(settings['guestEnvironment'], {})
        self.assertIs(settings['programLaunch'], True)
        self.call('launch', '--path', path, status=125)
        self.assertEqual(len(self.calls()), 6)

    def test_planner_receives_only_its_own_prefix_settings(self):
        self.write_prefix(self.prefix, settings={'testID': 'first', 'unknown': 'not transported'})
        self.call('launch', '--app-key', 'architecture')
        other = self.base / 'other'
        self.write_prefix(other, id=str(uuid.uuid4()), settings={'testID': 'second'})
        self.call('launch', '--app-key', 'driver', prefix=other)
        a, b = self.calls()
        self.assertEqual(a['settings'], dict(plan='first', graphics=False, probe=True, programLaunch=False))
        self.assertEqual(b['settings'], dict(plan='second', graphics=False, probe=True, programLaunch=False))
        self.assertNotEqual(a['state'], b['state'])

    def test_missing_receipt_does_not_make_an_existing_prefix_new(self):
        plan = self.root / 'bin/FineWineRunnerPlan'
        plan.write_text('#!' + sys.executable + '\n' + r'''
import json, sys
request = json.load(sys.stdin)
print(json.dumps(dict(legacy=request.get('existingPrefix', False))))
''')
        self.call('launch', '--app-key', 'architecture')
        (self.state / 'home/prefix').mkdir(parents=True, mode=0o700)
        self.call('launch', '--app-key', 'architecture')
        self.assertEqual([c['settings']['legacy'] for c in self.calls()], [False, True])
        for value in (False, True):
            self.write_prefix(self.prefix, settings={'existingPrefix': value})
            self.call('launch', '--app-key', 'architecture', status=126)
        self.assertEqual(len(self.calls()), 2)

    def test_bad_settings_never_reach_the_engine(self):
        self.write_prefix(self.prefix, settings={'bad': True})
        self.call('launch', '--app-key', 'driver', status=126)
        self.assertFalse((self.root / 'calls').exists())
        self.assertFalse(self.state.exists())

    def test_graphical_probes_and_tools_are_explicit(self):
        self.call('launch', '--app-key', 'display')
        self.call('tool', '--tool', 'notepad')
        self.call('tool', '--tool', 'cmd')
        self.call('tool', '--tool', 'cmd', '--arg', '/c', status=127)
        self.call('launch', '--path', r'C:\windows\system32\cmd.exe', '--arg', '/c', '--arg', 'ver')
        display, notepad, console, redirected = self.calls()
        for call in (display, notepad, console):
            self.assertIs(call['settings']['programLaunch'], False)
        self.assertIs(redirected['settings']['programLaunch'], True)
        self.assertEqual(console['argv'], r'C:\windows\system32\wineconsole.exe' + '\0' +
                         r'C:\windows\system32\cmd.exe' + '\0/d\0')
        self.assertEqual(console['cwd'], 'C:\\')
        self.assertTrue(console['settings']['graphics'])
        self.assertFalse(console['settings']['probe'])
        self.assertFalse(redirected['settings']['graphics'])
        self.assertNotIn('wineconsole', redirected['argv'])
        self.assertTrue(display['settings']['graphics'])
        self.assertTrue(notepad['settings']['graphics'])
        self.assertFalse(notepad['settings']['probe'])
        self.assertEqual(notepad['argv'], r'C:\windows\system32\notepad.exe' + '\0')

    def test_preparation_and_msi_are_not_program_launches(self):
        runner, host, app = self.staged_settings()
        shutil.copy(host, app)
        shutil.copy(RUNNER.with_name('msi.py'), self.root)
        plan = self.root / 'bin/FineWineRunnerPlan'
        plan.write_text('#!' + sys.executable + '\nprint(\'{"startWineAhead":true}\')\n')

        def digest(name):
            return hashlib.sha256((self.root / name).read_bytes()).hexdigest()

        feature = 'fex.wine-ahead.v1'
        components = runner['SETTINGS_COMMON'] + runner['INSTALLER_CONSUMERS'] + runner['SETTINGS_CONSUMERS'][feature]
        record = dict(plan=digest('bin/FineWineRunnerPlan'), settings={name: digest(name) for name in components})
        record['wineAhead'] = runner['settings_digest'](record, feature)
        (self.root / 'backend.json').write_text(json.dumps(dict(fullscreen=digest('bin/wsd'), presentation=record)))

        package = self.base / 'setup.MSI'
        package.write_bytes(runpy.run_path(str(RUNNER.parents[2] / 'tests/test-fex-x64-msi.py'))['fixture']())
        self.call('prepare')
        self.call('run-file', '--file', package)
        preparation, installer = self.calls()
        self.assertIs(preparation['settings']['programLaunch'], False)
        self.assertIs(installer['settings']['programLaunch'], False)

    def test_no_legacy_backend_fallback(self):
        self.write_prefix(self.prefix, runtimeID='fex-linux-x64')
        self.assert_invalid_prefix()
        self.assertFalse((self.root / 'calls').exists())

    def test_only_one_explicit_regular_exe_is_copied(self):
        exe = self.base / 'installer 安装.EXE'
        exe.write_bytes(b'MZ\0\xff')
        (self.base / 'other.exe').write_bytes(b'other')
        self.call('run-file', '--file', exe, '--arg', '--quiet', '--arg', '', '--wait', 'tree')
        call, = self.calls()
        self.assertIs(call['settings']['programLaunch'], True)
        self.assertEqual(call['files'], ['argv', 'cwd', 'input.exe', 'options'])
        self.assertEqual(call['argv'], r'C:\FineWineInput\input.exe' + '\0--quiet\0\0')
        self.assertEqual(call['cwd'], '')
        self.assertEqual(call['input'], exe.read_bytes().hex())
        self.assertFalse(Path(call['request']).exists())
        (self.base / 'link.exe').symlink_to(exe)
        (self.base / 'directory.exe').mkdir()
        (self.base / 'setup.msi').touch()
        os.mkfifo(self.base / 'pipe.exe')
        for name in ('link.exe', 'directory.exe', 'setup.msi', 'pipe.exe', 'absent.exe'):
            self.call('run-file', '--file', self.base / name, status=126)
        self.call('run-file', '--file', '../other.exe', status=126)
        self.assertEqual(len(self.calls()), 1)

    def test_run_file_cannot_restage_private_guest_content(self):
        for root in (self.state_root, self.base / 'other' / 'Library/Application Support/FineWine-FEX-Darwin'):
            drive = root / str(uuid.uuid4()) / 'home/prefix/drive_c'
            drive.mkdir(parents=True)
            for name in ('Installed.exe', 'Package.msi'):
                fp = drive / name
                fp.write_bytes(b'private')
                result = self.call('run-file', '--file', fp, status=126)
                self.assertIn(b'private runner files', result.stderr)
        self.assertFalse((self.root / 'calls').exists())
        self.assertFalse(self.state.exists())

    def test_invalid_selections_never_fall_back(self):
        for status, command, *args in [
            (126, 'tool', '--tool', 'arbitrary'), (126, 'launch', '--app-key', 'architecture.exe'),
            (127, 'launch', '--path', '/tmp/host.exe'), (127, 'launch', '--path', r'Z:\test.exe'),
            (127, 'launch', '--path', r'C:\..\test.exe'), (127, 'launch', '--path', 'C:relative.exe'),
            (127, 'launch', '--app-key', 'driver', '--cwd', r'\\host\share'),
            (127, 'launch', '--app-key', 'driver', '--path', r'C:\test.exe'),
            (127, 'launch', '--app-key', 'driver', '--wait', 'none'), (127, 'run-file')]:
            with self.subTest(args=args):
                self.result.unlink(missing_ok=True)
                p = self.call(command, *args, '--result', self.result, status=status)
                result = json.loads(self.result.read_text())
                self.assertEqual(result['status'], 'failed')
                self.assertEqual(result['failure'], 'refused' if status == 126 else 'usage')
                self.assertIn(f"failed {result['failure']}: ".encode(), p.stderr)
        self.assertFalse((self.root / 'calls').exists())

    def test_exit_code_is_fresh_strict_and_independent_of_backend_status(self):
        for code in (125, 126, 127, 137, 143, 4294967295):
            self.behavior(code=str(code))
            self.call('launch', '--app-key', 'driver', '--result', self.result, status=code & 255)
            result = json.loads(self.result.read_text())
            self.assertEqual((result['status'], result['exitCode']), ('exited', code))
        for code, status in [(None, 0), ('0\n', 1), ('', 0), ('-1', 0), ('4294967296', 0),
                             ('0x1', 0), (' 1 ', 0), ('2\n3', 0), ('3\n\n', 0)]:
            with self.subTest(code=code, status=status):
                self.behavior(code=code, status=status)
                p = self.call('launch', '--app-key', 'driver', '--result', self.result, status=125)
                self.assertIn(b'fex-darwin-x64: failed runner:', p.stderr.splitlines()[-1])
                result = json.loads(self.result.read_text())
                self.assertEqual((result['status'], result['failure'], result['exitCode']),
                                 ('failed', 'runner', None))
        self.assertTrue(all(not Path(c['request']).exists() for c in self.calls()))

    def background(self, *args, prefix):
        p = subprocess.Popen(self.argv(*args, prefix=prefix), env=self.env, cwd=prefix,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        def cleanup():
            if p.poll() is None:
                p.terminate()
            p.communicate(timeout=15)

        self.addCleanup(cleanup)
        return p

    def wait_for(self, path, p):
        end = time.monotonic() + 5
        while not path.exists():
            if p.poll() is not None:
                self.fail(p.communicate())
            if time.monotonic() > end:
                self.fail(f'fake backend did not create {path.name}')
            time.sleep(0.02)

    def start(self, prefix, state, result, **options):
        self.behavior(wait=True, **options)
        p = self.background('launch', '--path', r'C:\Test\Wait.exe', '--result', result, prefix=prefix)
        self.wait_for(state / 'ready', p)
        return p

    def assert_terminated(self, process, result, code):
        _, err = process.communicate(timeout=5)
        self.assertEqual(process.returncode, code, err)
        self.assertEqual(err.splitlines()[-1], b'fex-darwin-x64: terminated')
        data = json.loads(result.read_text())
        self.assertEqual(data['status'], 'terminated')
        self.assertIsNone(data['exitCode'])

    def test_exclusive_uuid_durable_owner_and_scoped_stop(self):
        spoof = str(uuid.uuid4())
        self.env.update(FINEWINE_FEX_LAUNCH_ID=spoof, FINEWINE_FEX_SUPERVISED_LAUNCH=spoof)
        p = self.start(self.prefix, self.state, self.result)
        launch, = self.query('running')['running']
        self.assertEqual(launch['name'], 'Wait.exe')
        launch_id = launch['launch']
        self.assertEqual(str(uuid.UUID(launch_id, version=4)), launch_id)
        self.assertNotEqual(launch_id, spoof)
        call, = self.calls()
        self.assertEqual(call['launch'], launch_id)
        for path in Path(call['request']).rglob('*'):
            self.assertNotIn(launch_id, path.name)
            if path.is_file():
                self.assertNotIn(launch_id.encode(), path.read_bytes())
        self.call('launch', '--app-key', 'driver', status=126)
        copy = self.base / 'copy'
        self.write_prefix(copy, id=self.metadata['id'].lower())
        self.assert_invalid_prefix(prefix=copy)
        self.call('stop', '--force', prefix=copy, status=126)
        self.call('running', prefix=copy, status=126)
        other = self.base / 'second'
        other_id = str(uuid.uuid4())
        self.write_prefix(other, id=other_id)
        other_result = self.base / 'second.json'
        q = self.start(other, self.state_root / other_id, other_result, ignore_term=True)
        self.assertNotEqual(self.calls()[-1]['launch'], launch_id)
        self.assertEqual(self.query('stop', '--force', prefix=other), {'stopped': 1})
        self.assert_terminated(q, other_result, 137)
        self.assertEqual(self.query('running')['running'], [launch])
        self.assertEqual(self.query('stop'), {'stopped': 1})
        self.assert_terminated(p, self.result, 143)
        self.assertEqual(self.query('running'), {'running': []})
        self.assertEqual(self.query('stop', '--force'), {'stopped': 0})
        self.assert_invalid_prefix(prefix=copy)
        self.assertEqual(len(self.calls()), 2)
        self.behavior()
        self.call('launch', '--app-key', 'driver')

    def test_sigterm_to_runner_stops_backend(self):
        p = self.start(self.prefix, self.state, self.result)
        p.terminate()
        self.assert_terminated(p, self.result, 143)
        self.assertEqual(self.query('running'), {'running': []})
        self.assertFalse(Path(self.calls()[0]['request']).exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'Darwin NOTE_EXIT and process-group semantics')
    def test_group_leader_failure_drains_helpers_and_reports_runner_error(self):
        for stubborn in (False, True):
            with self.subTest(stubborn=stubborn):
                (self.state / 'ready').unlink(missing_ok=True)
                self.behavior(crash=True, stubborn=stubborn)
                p = self.background('launch', '--app-key', 'display', '--result', self.result, prefix=self.prefix)
                _, err = p.communicate(timeout=7)
                self.assertEqual(p.returncode, 125, err)
                self.assertIn(b'run-fex exited with status 23', err)
                self.assertEqual(json.loads(self.result.read_text())['status'], 'failed')
                if not stubborn:
                    self.assertTrue((self.state / 'drained').exists())
                self.assertFalse(Path(self.calls()[-1]['scratch']).exists())
                self.assertEqual(self.query('running'), {'running': []})

    def test_force_stop_reclaims_private_scratch(self):
        p = self.start(self.prefix, self.state, self.result, ignore_term=True)
        scratch = Path(self.calls()[0]['scratch'])
        self.assertNotEqual(scratch, self.base)
        self.assertTrue(scratch.is_dir())
        self.assertEqual(self.query('stop', '--force'), {'stopped': 1})
        self.assert_terminated(p, self.result, 137)
        self.assertFalse(scratch.exists())

    def test_lock_covers_guest_shutdown_after_wrapper_exits(self):
        p = self.start(self.prefix, self.state, self.result, wrapper=True)
        self.behavior()
        stop = self.background('stop', prefix=self.prefix)
        try:
            self.wait_for(self.state / 'draining', p)
            self.assertEqual(len(self.query('running')['running']), 1)
            self.call('launch', '--app-key', 'driver', status=126)
            self.assertTrue(Path(self.calls()[0]['request']).is_dir())
            self.assertIsNone(stop.poll())
        finally:
            (self.state / 'release').touch()
        out, err = stop.communicate(timeout=5)
        self.assertEqual(stop.returncode, 0, err)
        self.assertEqual(json.loads(out), {'stopped': 1})
        self.assertTrue((self.state / 'drained').exists())
        self.assert_terminated(p, self.result, 143)
        self.call('launch', '--app-key', 'driver')

    def test_force_can_interrupt_shutdown(self):
        p = self.start(self.prefix, self.state, self.result, wrapper=True, ignore_term=True)
        p.terminate()
        self.wait_for(self.state / 'draining', p)
        self.assertEqual(self.query('stop', '--force'), {'stopped': 1})
        self.assert_terminated(p, self.result, 137)
        self.assertFalse((self.state / 'drained').exists())
        self.assertEqual(self.query('running'), {'running': []})


@unittest.skipUnless(sys.platform == 'darwin' and os.uname().machine == 'arm64', 'native run-fex entry point')
class DisplayCleanupTests(unittest.TestCase):
    # Run the real supervisor in isolation: a WSD with open windows reflects
    # TERM to its parent. No signal from these helpers should reach unittest.
    HELPER = r'''
import os, signal, socket, sys, time
from pathlib import Path

role = Path(__file__).name
mode = Path('mode').read_text()
result = Path('state/request-test/result/exit-code')
parent = os.getsid(0)
assert parent > 1 and parent == os.getppid()

# Accept a stop even if it arrives before sigwait. Do not log or exit from
# a reentrant Python handler, or let the supervisor mask signals across exec.
stops = {signal.SIGTERM, signal.SIGALRM}
inherited = signal.pthread_sigmask(signal.SIG_BLOCK, stops)
assert not inherited.intersection(stops)
if role == 'fexdarwin-run':
    result.write_bytes(b'3221225477\r\n')
    if mode == 'interrupt':
        os.kill(parent, signal.SIGTERM)
    elif mode != 'renderer-exit':
        sys.exit(23 if mode == 'failure' else 0)
else:
    listener = socket.socket(socket.AF_UNIX)
    listener.bind('wsd.sock' if role == 'wsd' else 'tmp/.virgl_test')
    if role == 'virgl_test_server' and mode == 'renderer-exit':
        deadline = time.monotonic() + 5
        while not result.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        sys.exit(24)
signal.alarm(10)  # Bound orphan lifetime; a watchdog expiry is not a supervisor stop.
sig = signal.sigwait(stops)
if not signal.alarm(0):
    sys.exit('timed out waiting for supervisor')
if role == 'wsd' and sig == signal.SIGTERM:
    os.kill(parent, signal.SIGTERM)
if role == 'virgl_test_server' and mode == 'cleanup-interrupt':
    os.kill(parent, signal.SIGTERM)
with open('events', 'a') as events:
    print(role, signal.Signals(sig).name, file=events)
    if Path('state/exit-code').exists():
        print('published before cleanup', file=events)
'''

    # Hold the supervisor at a real acquisition boundary until the engine's
    # TERM arrives. A wakeup fd also catches delivery just before select().
    BARRIER = r'''
import contextlib, os, runpy, select, signal, subprocess, sys
from pathlib import Path

phase = sys.argv[1]
sys.argv = sys.argv[2:]
reader, writer = os.pipe()
os.set_blocking(writer, False)
signal.set_wakeup_fd(writer)
engine = None

def await_term():
    assert select.select([reader], [], [], 3)[0], 'no TERM from engine'
    assert os.read(reader, 1) == bytes([signal.SIGTERM])
    print('barrier:', phase, file=sys.stderr)

class Child(subprocess.Popen):
    def __init__(self, args, **kwargs):
        global engine
        super().__init__(args, **kwargs)
        if Path(args[0]).name == 'fexdarwin-run':
            engine = self
            if phase == 'spawn':
                await_term()

    def wait(self, timeout=None):
        if self is engine and phase == 'drain' and timeout is not None:
            signal.raise_signal(signal.SIGTERM)  # A second TERM must not abort reaping.
            print('barrier:', phase, file=sys.stderr)
        return super().wait(timeout)

class Stack(contextlib.ExitStack):
    def enter_context(self, cm):
        class Gate:
            def __enter__(self):
                value = cm.__enter__()
                if engine is not None and value is engine and phase == 'register':
                    await_term()
                return value

            def __exit__(self, *exc):
                return cm.__exit__(*exc)
        return super().enter_context(Gate())

subprocess.Popen = Child
contextlib.ExitStack = Stack
try:
    runpy.run_path(sys.argv[0], run_name='__main__')
finally:
    if engine is not None and engine.returncode is None:
        engine.kill()
        engine.wait()
        raise AssertionError('supervisor left the engine unreaped')
'''

    def launch(self, mode, expected, events=('virgl_test_server SIGTERM', 'wsd SIGALRM'), *, barrier=None):
        tmp = tempfile.TemporaryDirectory(dir='/private/tmp', prefix='fwfx-')
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        state = root / 'state'
        request = state / 'request-test'
        request.mkdir(parents=True)
        (state / 'runner.owner').touch()
        options = dict(graphics=True, probe=False, metalHUD=False, roundedWindows=False, retinaMode=True,
                       renderPercent=100, dpi=96, registry='', fex=[], debugChannels='', locale={'LANG': 'en_US.UTF-8'})
        (request / 'options').write_text(json.dumps(options))
        (root / 'mode').write_text(mode)
        shutil.copy(RUNNER.with_name('run-fex'), root)
        (root / 'verify-images.py').write_text('def verify(root, *, graphics): pass\n')
        for name in ('probes/font-aliases.reg', 'sysroot/usr/lib/locale/C.utf8/LC_CTYPE',
                     'sysroot/usr/lib/locale/C.utf8/LC_MESSAGES/SYS_LC_MESSAGES'):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        for name in ('bin/wsd', 'FineWine FEX Display.app/Contents/MacOS/wsd',
                     'graphics/bin/virgl_test_server', 'bin/fexdarwin-run'):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('#!' + sys.executable + '\n' + self.HELPER)
            path.chmod(0o700)
        lock = os.open(state, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, lock)
        entry = ['-c', self.BARRIER, barrier] if barrier else []
        p = subprocess.run([sys.executable, '-IB', *entry, root / 'run-fex', state, request], cwd=root,
                           env=dict(TMPDIR=str(root), FINEWINE_FEX_LOCK_FD=str(lock)), pass_fds=(lock,),
                           start_new_session=True, capture_output=True, timeout=8)
        self.assertEqual(p.returncode, expected, p.stderr)
        self.assertEqual((root / 'events').read_text().splitlines(), list(events))
        if expected == 0:
            self.assertEqual((state / 'exit-code').read_bytes(), b'3221225477\r\n')
        else:
            self.assertFalse((state / 'exit-code').exists())
        return p

    def test_cleanup_preserves_guest_exit_record(self):
        self.launch('normal', 0)

    def test_cleanup_preserves_engine_failure(self):
        p = self.launch('failure', 1)
        self.assertIn(b'FEX or the Wine launcher failed (23)', p.stderr)

    def test_renderer_loss_stops_engine_before_display(self):
        p = self.launch('renderer-exit', 1, ('fexdarwin-run SIGTERM', 'wsd SIGALRM'))
        self.assertIn(b'lost launch supervisor or graphics helper', p.stderr)

    def test_external_term_still_interrupts_and_drains_engine_first(self):
        self.launch('interrupt', 143, ('fexdarwin-run SIGTERM', 'virgl_test_server SIGTERM', 'wsd SIGALRM'))

    def test_term_during_helper_cleanup_prevents_publication(self):
        self.launch('cleanup-interrupt', 143)

    def test_term_during_engine_spawn_registration_and_drain(self):
        for phase in ('spawn', 'register', 'drain'):
            with self.subTest(phase=phase):
                p = self.launch('interrupt', 143, ('fexdarwin-run SIGTERM', 'virgl_test_server SIGTERM', 'wsd SIGALRM'),
                                barrier=phase)
                self.assertIn(b'barrier: ' + phase.encode(), p.stderr)


class BackendTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Import the private backend without invoking its entry point.
        cls.backend = runpy.run_path(str(RUNNER.with_name('run-fex')))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_unresponsive_display_is_killed_and_reaped_after_timeout(self):
        code = ('import signal, time; signal.signal(signal.SIGALRM, signal.SIG_IGN); '
                'print("ready", flush=True); time.sleep(10)')
        command = [sys.executable, '-IB', '-c', code]
        with self.backend['process'](command, {}, self.root, subprocess.PIPE, stop_signal=signal.SIGALRM) as child:
            with child.stdout:
                self.assertEqual(child.stdout.readline(), b'ready\n')
            start = time.monotonic()
        self.assertEqual(child.returncode, -signal.SIGKILL)
        self.assertGreaterEqual(time.monotonic() - start, 1.9)

    def test_signed_wsd_hardlink_or_independent_byte_copy(self):
        original = self.root / 'bin/wsd'
        app = self.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        for path in (original, app):
            path.parent.mkdir(parents=True)
        original.write_bytes(b'A' * 65536 + b'B')
        original.chmod(0o755)
        check = self.backend['display_executable']
        os.link(original, app)
        self.assertEqual(check(self.root), app)
        app.unlink()
        shutil.copy(original, app)
        self.assertFalse(app.samefile(original))
        self.assertEqual(check(self.root), app)
        app.chmod(0o644)
        with self.assertRaises(ValueError):
            check(self.root)
        app.chmod(0o755)
        app.write_bytes(b'A' * 65536 + b'C')
        with self.assertRaisesRegex(ValueError, 'contents'):
            check(self.root)
        app.unlink()
        app.symlink_to(original)
        with self.assertRaises(OSError):
            check(self.root)
        app.unlink()
        app.parent.rmdir()
        app.parent.symlink_to(original.parent)
        with self.assertRaisesRegex(ValueError, 'redirected'):
            check(self.root)

    def test_publish_preserves_dword_and_never_replaces_a_competing_file(self):
        state, result = self.root / 'state', self.root / 'result'
        state.mkdir()
        result.mkdir()
        lock = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.addCleanup(os.close, lock)
        src, dst = result / 'exit-code', state / 'exit-code'
        publish = self.backend['publish_exit']
        src.write_bytes(b'4294967295\r\n')
        publish(src, lock)
        self.assertEqual(dst.read_bytes(), b'4294967295\r\n')
        self.assertFalse(src.exists())
        src.write_bytes(b'0\n')
        with self.assertRaises(FileExistsError):
            publish(src, lock)
        self.assertEqual(dst.read_bytes(), b'4294967295\r\n')
        src.unlink()
        for make_link in (lambda: src.symlink_to(dst), lambda: os.link(dst, src)):
            make_link()
            with self.assertRaises(ValueError):
                publish(src, lock)
            src.unlink()

    def test_existing_guest_write_targets_are_not_followed(self):
        home = self.root / 'home'
        drive = home / 'prefix/drive_c'
        system = drive / 'windows/system32'
        (system / 'drivers').mkdir(parents=True)
        probes = self.root / 'probes'
        probes.mkdir()
        (probes / 'fex-x64-launch.exe').touch()
        (probes / 'fex-x64-d3d12.exe').touch()
        check = self.backend['check_wine_paths']
        modes = dict(graphics=True, driver=True, input_file=True)
        check(home, probes, **modes)
        for item in (drive / 'FineWineInput', system / 'dxgi.dll', system / 'd3d12.dll', system / 'drivers/orchardfex.sys',
                     system / 'fex-x64-launch.exe', home / 'prefix/.finewine-ready'):
            item.symlink_to('missing')
            with self.subTest(item=item.name), self.assertRaises(ValueError):
                check(home, probes, **modes)
            item.unlink()
        (drive / 'FineWineInput').mkdir()
        exe = drive / 'FineWineInput/input.exe'
        exe.write_bytes(b'not a staging file')
        with self.assertRaisesRegex(ValueError, 'refusing to replace'):
            check(home, probes, **modes)
        self.assertEqual(exe.read_bytes(), b'not a staging file')
        check(home, probes, graphics=False, driver=False, input_file=False)


if __name__ == '__main__':
    unittest.main()
