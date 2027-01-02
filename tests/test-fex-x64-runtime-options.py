#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline checks for the shared runner's new per-prefix options and maintenance lock."""

import fcntl
import json
import os
from pathlib import Path
import runpy
import shutil
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent / 'scripts/fex-x64'
BACKEND = runpy.run_path(str(SCRIPTS / 'run-fex'))
DS = 'FINEWINE_DS_'
BRIDGE = 'FINEWINE_FEX_DUALSENSE'
LIVE = 'FINEWINE_LIVE_CONTROLS'


def fixture(test, name, suite):
    # Use the existing dummy process and isolated HOME fixtures without rerunning
    # all the imported tests or duplicating their launch/signal handling.
    case = runpy.run_path(str(HERE / f'test-fex-x64-{name}.py'))[suite]()
    test.addCleanup(case.doCleanups)
    case.setUp()
    return case


class SessionPolicy(unittest.TestCase):
    def test_only_explicit_nondefaults_change_the_display(self):
        policy = BACKEND['display_policy']
        self.assertEqual(policy({}), {})
        self.assertEqual(policy(dict(nativeDisplayMode=False, restoreGamma=True, liveMacControls=False,
                                     macDockAndNotifications=True, dualSense={})), {})
        changes = dict(nativeDisplayMode=True, restoreGamma=False, liveMacControls=True, macDockAndNotifications=False)
        expected = {'FINEWINE_RESTORE_GAMMA': '0', 'FINEWINE_MAC_SHELL': '0'}
        self.assertEqual(policy(changes), expected)
        self.assertEqual(policy(dict(changes, retinaMode=True, drawMacControls=False)), expected)
        self.assertEqual(policy(dict(changes, retinaMode=False, drawMacControls=True)),
                         dict(expected, FINEWINE_NATIVE_DISPLAY_MODE='1', FINEWINE_LIVE_CONTROLS='1'))
        for key in changes:
            for value in (None, 0, 1, '1', [], {}):
                with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                    policy({key: value})

    def test_game_focus_switch_is_private_to_wsd_and_not_the_startup_retry(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        key = 'FINEWINE_ACTIVATION_FIXES'
        with patch.dict(os.environ, {key: '0'}):
            base = case.launch(True)
            self.assertNotIn(key, base[0])
            self.assertEqual(case.launch(True, activationFixes=True), base)
            display, *rest = case.launch(True, activationFixes=False)
            self.assertEqual(display, dict(base[0], **{key: '0'}))
            self.assertEqual(tuple(rest), base[1:])
            for bad in ('0', 0, 1, None, []):
                with self.assertRaisesRegex(ValueError, 'display option'):
                    case.launch(True, activationFixes=bad)

    def test_display_resync_only_reaches_wsd(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        key = 'FINEWINE_DISPLAY_RESYNC'
        with patch.dict(os.environ, {key: 'always'}):
            base = case.launch(True)
            self.assertNotIn(key, base[0])
            display, *rest = case.launch(True, displayResync='always')
            self.assertEqual(display, dict(base[0], **{key: 'always'}))
            self.assertEqual(tuple(rest), base[1:])
            for bad in (None, 1, True, '1', 'ALWAYS', 'always ', [], {}):
                with self.assertRaisesRegex(ValueError, 'resync'):
                    case.launch(True, displayResync=bad)
                case.spawn.assert_not_called()

    def test_only_a_game_display_receives_a_private_input_record(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        case.root = case.root / 'scratch'
        case.root.mkdir()
        key, path = 'FINEWINE_GAME_INPUT_SOURCE', 'FINEWINE_FEX_INPUT_RECORD'
        with patch.dict(os.environ, {key: '1', path: '/outside'}):
            base = case.launch(True)
            self.assertEqual(case.launch(True, gameInputSource=True), base)
            self.assertEqual(case.launch(True, gameCandidate=True, gameInputSource=False), base)
            display, renderer, engine, guest = case.launch(True, gameCandidate=True, gameInputSource=True)
            self.assertEqual(display.pop(key), '1')
            record = Path(display.pop(path))
            self.assertEqual(record.parent, case.state / 'dxmt-cache')
            self.assertEqual((display, renderer, engine, guest), base)
            for mount in engine['FEXDARWIN_BIND'].split(';'):
                self.assertFalse(record.is_relative_to(mount.split('=', 1)[1].removesuffix(':ro')))
            record.symlink_to(case.state / 'unrelated')
            with self.assertRaisesRegex(ValueError, 'unsafe game input'):
                case.launch(True, gameCandidate=True, gameInputSource=True)
            case.spawn.assert_not_called()
            for bad in (1, '0', [], None, {}):
                with self.assertRaises(ValueError):
                    case.launch(True, gameInputSource=bad)
                case.spawn.assert_not_called()

    def test_host_optouts_do_not_enter_wine_or_the_renderer(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        for field, key in [('followOutput', 'FINEWINE_AUDIO_FOLLOW_OUTPUT'),
                           ('forceActivation', 'FINEWINE_FORCE_ACTIVATION')]:
            with self.subTest(field=field), patch.dict(os.environ, {key: '0'}):
                base = case.launch(True)
                self.assertEqual(case.launch(True, guestOptions={field: True}), base)
                display, *rest = case.launch(True, guestOptions={field: False})
                self.assertNotIn(key, base[0])
                self.assertEqual(display, dict(base[0], **{key: '0'}))
                self.assertEqual(tuple(rest), base[1:])
                with self.assertRaises(ValueError):
                    case.launch(True, guestOptions={field: 0})

    def test_dropdown_optout_reaches_wine_but_not_the_display_or_renderer(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        key = 'FINEWINE_MAC_DROPDOWNS'
        with patch.dict(os.environ, {key: '0'}):
            base = case.launch(True)
            self.assertEqual(case.launch(True, guestOptions={'macDropdowns': True}), base)
            display, renderer, engine, guest = case.launch(True, guestOptions={'macDropdowns': False})
            self.assertEqual((display, renderer, engine), base[:3])
            self.assertCountEqual(guest, base[3] + [key + '=0'])
            self.assertTrue(all(key not in layer for layer in base[:3]))
            self.assertFalse(any(row.startswith(key + '=') for row in base[3]))
        for bad in [None, [], True, {'macDropdowns': 0}, {'macDropdowns': '0'}, {key: False}]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                case.launch(True, guestOptions=bad)

    def test_controller_replacements_cannot_cross_sides_or_override_bridge(self):
        left, right = DS + 'TRIGGER_L2', DS + 'TRIGGER_R2'
        for request in ({right: 'slope', left + '_REPLACE': 'on'}, {left: 'weapon', left + '_REPLACE': '1'},
                        {left.lower(): 'weapon'}, {right: 'rumble\n'}, {BRIDGE: '1'}):
            with self.subTest(request=request), self.assertRaises(ValueError):
                BACKEND['controller_options'](dict(dualSense=request))

    def test_display_guest_and_controller_commands_stay_in_their_own_processes(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        pad = {DS + 'XINPUT': 'rumble', DS + 'PAD_AS': 'dualshock4', DS + 'EDGE': 'dualsense',
               DS + 'BLUETOOTH': 'wired', DS + 'RUMBLE_EMULATION': 'legacy', DS + 'TRIGGER_R2': 'slope@8'}
        options = dict(dualSense=pad, liveMacControls=True, drawMacControls=True, restoreGamma=False,
                       macDockAndNotifications=False)
        keys = set(pad) | {BRIDGE, LIVE, 'FINEWINE_RESTORE_GAMMA', 'FINEWINE_MAC_SHELL'}
        with patch.dict(os.environ, dict.fromkeys(keys, 'inherited')):
            base = case.launch(True, drawMacControls=True)
            self.assertEqual(case.launch(True, drawMacControls=True, dualSense={}), base)
            self.assertEqual(case.launch(False, **options), case.launch(False, drawMacControls=True))
            display, renderer, native, guest = case.launch(True, **options)
            self.assertEqual(display, dict(base[0], **pad, FINEWINE_FEX_DUALSENSE='1', FINEWINE_LIVE_CONTROLS='1',
                                           FINEWINE_RESTORE_GAMMA='0', FINEWINE_MAC_SHELL='0'))
            self.assertEqual((renderer, native), base[1:3])
            self.assertCountEqual(guest, base[3] + [BRIDGE + '=1', LIVE + '=1'])
            self.assertEqual(case.launch(True, drawMacControls=True), base)
            for env in base[:3]:
                self.assertTrue(keys.isdisjoint(env))
            self.assertTrue(keys.isdisjoint(row.partition('=')[0] for row in base[3]))

    def test_zero_backing_is_unique_unmounted_and_cleaned_up(self):
        case = fixture(self, 'compatibility-options', 'CompatibilityOptions')
        # Like the supervisor, put the graphics scratch mount beside the private
        # UUID state, rather than using the shared fixture's root for both.
        case.root = case.root / 'scratch'
        case.root.mkdir()
        paths = set()
        keys = {'LKD_FINEWINE_ZERO_PAGES', 'LKD_FINEWINE_ZERO_DIR'}
        with patch.dict(os.environ, dict.fromkeys(keys, 'inherited')):
            for graphics in (True, False):
                baseline = case.launch(graphics)
                self.assertEqual(case.launch(graphics, zeroPages=False), baseline)
                self.assertTrue(keys.isdisjoint(baseline[2]))
                display, renderer, native, guest = case.launch(graphics, zeroPages=True)
                self.assertEqual((display, renderer, guest), (baseline[0], baseline[1], baseline[3]))
                self.assertEqual(native.pop('LKD_FINEWINE_ZERO_PAGES'), '1')
                directory = Path(native.pop('LKD_FINEWINE_ZERO_DIR'))
                self.assertEqual(native, baseline[2])
                self.assertEqual(directory.parent, case.state)
                self.assertFalse(directory.exists())
                self.assertNotIn(directory, paths)
                paths.add(directory)
                for mount in native['FEXDARWIN_BIND'].split(';'):
                    host = Path(mount.split('=', 1)[1].removesuffix(':ro'))
                    self.assertFalse(directory.is_relative_to(host), mount)
            for value in (1, '1', None, []):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    case.launch(False, zeroPages=value)
                case.spawn.assert_not_called()


class ManagedRuntime(unittest.TestCase):
    def setUp(self):
        self.case = fixture(self, 'runner', 'RunnerTests')
        (self.case.root / '.finewine-fex-managed').touch()
        self.fd = os.open(self.case.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)

    def test_maintenance_blocks_launch_tool_and_file_but_not_queries(self):
        case = self.case
        fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        for args in [('launch', '--path', r'C:\app.exe'), ('tool', '--tool', 'notepad'),
                     ('run-file', '--file', case.base / 'unused.exe')]:
            with self.subTest(command=args[0]):
                self.assertIn(b'maintenance', case.call(*args, status=126).stderr)
        self.assertTrue(case.query('check')['ok'])
        self.assertFalse(case.state.exists())
        self.assertFalse((case.root / 'calls').exists())

    def test_reader_covers_running_guest_and_releases_on_exit(self):
        case = self.case
        process = case.start(case.prefix, case.state, case.result)
        # A running guest owns the UUID, not the listing. FineWine must still
        # be able to change tags and settings after the startup handshake.
        listing = os.open(case.prefix, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(listing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(listing)
        fcntl.flock(self.fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        fcntl.flock(self.fd, fcntl.LOCK_UN)
        with self.assertRaises(BlockingIOError):
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(case.query('stop'), {'stopped': 1})
        case.assert_terminated(process, case.result, 143)
        fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_changed_directory_during_lock_acquisition_is_refused(self):
        case = self.case
        runner = runpy.run_path(str(case.runner))
        flock = fcntl.flock

        def replace(fd, mode):
            flock(fd, mode)
            case.root.rename(case.base / 'previous')
            case.root.mkdir()

        with patch.object(fcntl, 'flock', replace), self.assertRaises(runner['Failure']):
            with runner['managed_runtime_lock']():
                self.fail('accepted a replacement directory')


class NegotiatedOptions(unittest.TestCase):
    def setUp(self):
        self.case = fixture(self, 'runner', 'RunnerTests')
        self.addCleanup(os.chdir, Path.cwd())  # runner.claim changes directory under the UUID lock.
        runner, display, app = self.case.staged_settings()
        self.run_program = runner['run']
        self.features = runner['display_features']
        self.display = display
        root = self.case.root
        display.write_bytes(b'FineWine.NativeDisplayMode.WSD.v1\0FineWine.RestoreGamma.WSD.v1\0FineWine.Shell.WSD.v1\0')
        shutil.copy(display, app)
        shutil.copy(SCRIPTS / 'run-fex', root / 'run-fex')
        (root / 'bin/FineWineRunnerPlan').write_bytes(b'streamlineLog nativeDisplayMode restoreGamma macDockAndNotifications')
        wine = root / runner['WINE_LIB']
        self.display_driver = wine / 'x86_64-unix/wineobelisk.so'
        self.display_driver.write_bytes(b'FineWine.RestoreGamma.Unix.v1\0FineWine.Shell.Unix.v1\0')
        self.taskbar = wine / 'x86_64-windows/explorerframe.dll'
        self.taskbar.write_bytes(b'FineWine.Shell.PE.v1\0')
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        manifest(root, False, signed_display=display, settings=True)
        self.assertIn('fex.streamline-log.v1', runner['display_features']())

    def test_disabled_defaults_and_enabled_options_each_need_their_own_receipt(self):
        # Both false values are explicit opt-outs. Do not confuse either one
        # with an absent field, or use the display-only receipt for the others.
        case = self.case
        args = SimpleNamespace(path=r'C:\Program.exe', app_key=None, cwd='', launch_policy=None, arg=[], share_downloads=False)

        def selected():
            plan = dict(graphics=True, probe=False, restoreGamma=False, macDockAndNotifications=False,
                        nativeDisplayMode=True, dualSense={DS + 'XINPUT': 'pad'})
            with patch.dict(self.run_program.__globals__, options=Mock(return_value=plan), launch=lambda *args: args[5]):
                active = self.run_program('launch', args, case.prefix, case.state, case.metadata)
            return BACKEND['display_policy'](dict(active, retinaMode=False))

        expected = {'FINEWINE_NATIVE_DISPLAY_MODE': '1', 'FINEWINE_RESTORE_GAMMA': '0', 'FINEWINE_MAC_SHELL': '0'}
        self.assertEqual(selected(), expected)
        self.taskbar.write_bytes(b'old')
        del expected['FINEWINE_MAC_SHELL']
        self.assertEqual(selected(), expected)
        self.display_driver.write_bytes(b'old')
        del expected['FINEWINE_RESTORE_GAMMA']
        self.assertEqual(selected(), expected)
        (case.root / 'bin/wsd').write_bytes(b'old')
        self.assertEqual(selected(), {})
        self.assertFalse(case.state.exists())

    def capture(self, enabled, *, key=None, tool=None, env=None):
        def inspect(listener, state, request, *args, **kwargs):
            self.assertEqual(request.parent, self.case.state)
            raw = request / 'windows.env'
            self.assertNotIn(b'SL_LOG_', (request / 'argv').read_bytes())
            options = json.loads((request / 'options').read_bytes())
            self.assertNotIn('windowsEnvironment', options)
            self.assertNotIn('streamlineLog', options)
            records = raw.read_bytes() if raw.exists() else b''
            return request, records.split(b'\0')

        # Model the Swift result, not a second implementation of its merge policy.
        def project(command, args, settings, **kwargs):
            active = settings.get('streamlineLog') is True
            windows = {'SL_LOG_PATH': 'C:\\', 'SL_LOG_LEVEL': '2', 'SL_LOG_NAME': 'streamline.log'} if active else {}
            windows.update(env or {})
            return dict(graphics=False, probe=key is not None, streamlineLog=active, windowsEnvironment=windows)
        args = SimpleNamespace(path=None if key else r'C:\Program.exe', app_key=key, cwd='', tool=tool,
                               launch_policy=None, arg=[], share_downloads=False)
        case = self.case
        metadata = dict(case.metadata, settings={'streamlineLog': enabled})
        with patch.dict(self.run_program.__globals__, STATE_ROOT=case.state_root, options=project, supervise=inspect):
            folder, records = self.run_program('tool' if tool else 'launch', args, case.prefix, case.state, metadata)
        self.assertEqual(metadata['settings'], {'streamlineLog': enabled})
        self.assertFalse(folder.exists())
        return records

    def test_swift_projection_is_private_to_the_requested_program(self):
        environment = {'custom': 'a=b'}
        self.assertCountEqual(self.capture(True, env=environment),
                              [b'custom=a=b', b'SL_LOG_PATH=C:\\', b'SL_LOG_LEVEL=2', b'SL_LOG_NAME=streamline.log', b''])
        self.assertEqual(self.capture(False), [b''])
        self.assertEqual(self.capture(True, key='architecture'), [b''])
        self.assertEqual(self.capture(True, tool='notepad'), [b''])
        self.assertEqual(self.capture(False, env={'custom': 'a=b'}), [b'custom=a=b', b''])

    def test_replaced_windows_consumer_drops_the_option_for_this_launch(self):
        (self.case.root / 'probes/fex-x64-launch.exe').write_bytes(b'older')
        self.assertEqual(self.capture(True), [b''])
        self.assertCountEqual(self.capture(True, env={'sl_log_path': 'other', 'Custom': 'yes'}),
                              [b'sl_log_path=other', b'Custom=yes', b''])

    def test_checked_document_and_verified_install_are_independent_launch_modes(self):
        case = self.case
        root = case.root
        runner = self.run_program.__globals__
        plan = root / 'bin/FineWineRunnerPlan'
        plan.write_bytes(b'--check-document --check-steam-program steamProgramAppID')
        pe = root / runner['DOCUMENT_HANDLER']
        pe.write_bytes(b'MZ' + bytes(62) + b'Wine builtin DLL\0')
        helper = root / 'probes/fex-x64-launch.exe'
        helper.write_bytes(b'FineWine.SteamAppID.PE.v1\0')
        session = root / 'probes/wine-session.sh'
        shutil.copy(SCRIPTS / 'wine-session.sh', session)
        seal = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        seal(root, False, signed_display=self.display, settings=True)
        document, identity = 'fex.command-open.v1', 'fex.steam-app-id.v1'
        self.assertTrue({document, identity} <= set(self.features()))
        options = 'fex.steam-options.v1'
        self.assertNotIn(options, self.features())  # legacy plan: ID alone is not an option parser
        linked = 'fex.unreal-launcher.v1'
        self.assertNotIn(linked, self.features())
        plan.write_bytes(plan.read_bytes() + b' steamLaunchOptions steamOptionIndices --apply-unreal unrealGamePath')
        seal(root, False, signed_display=self.display, settings=True)
        self.assertTrue({document, identity, options, linked} <= set(self.features()))
        record = json.loads((root / 'backend.json').read_text())['presentation']
        for requested in ([options], [identity]):
            self.assertTrue({identity, options} <= set(runner['presentation_features'](record, settings_only=requested)))
        for path, missing in [(helper, {document, identity}), (session, {document, identity}),
                              (pe, {document}), (plan, {document, identity})]:
            original = path.read_bytes()
            path.write_bytes(b'old')
            actual = set(self.features())
            self.assertEqual({document, identity} - actual, missing)
            self.assertEqual(options in actual, identity not in missing)
            path.write_bytes(original)
        plan.write_bytes(b'steamAppID')
        seal(root, False, signed_display=self.display, settings=True)
        self.assertFalse({document, identity} & set(self.features()))

    def test_document_command_uses_only_a_checked_literal_and_the_builtin(self):
        case = self.case
        runner = self.run_program.__globals__
        case.state.mkdir(parents=True)
        (case.state / 'runner.owner').write_bytes(os.fsencode(case.prefix))
        (case.state / 'home/prefix').mkdir(parents=True)
        policy = case.base / 'finewine-fex-launch-00000000-0000-0000-0000-000000000001.json'
        policy.touch(mode=0o600)
        args = SimpleNamespace(path=r'C:\测试 Folder\A & B.txt', app_key=None, cwd='', launch_policy=policy,
                               arg=[], share_downloads=False)
        def invoke(*, command=True, arguments=()):
            args.arg = []
            policy.write_text(json.dumps(dict(isCommand=command, arguments=arguments, environment=[])))
            return self.run_program('launch', args, case.prefix, case.state, case.metadata)

        def project(cmd, arg, settings, **kw):
            self.assertEqual(kw['context']['executable'], 'notepad.exe')
            return dict(graphics=True, probe=False, keepDownloads=private, windowsEnvironment={'CHECK': 'ok'})

        def capture(listener, state, request, *args, **kw):
            self.assertEqual((request / 'cwd').read_bytes(), b'')
            self.assertEqual((request / 'windows.env').read_bytes(), b'CHECK=ok\0')
            return (request / 'argv').read_text(), json.loads((request / 'options').read_bytes())

        private = True
        hello = Mock(return_value=['fex.command-open.v1'])
        checked = Mock(return_value=b'')
        with patch.dict(runner, STATE_ROOT=case.state_root, options=project, supervise=capture,
                        display_features=hello, locked_plan=checked), patch('tempfile.tempdir', str(case.base)):
            for ext in ('txt', 'INI'):
                args.path = args.path[:-3] + ext
                argv, opts = invoke()
                self.assertEqual(argv, runner['TOOLS']['notepad'] + '\0' + args.path + '\0')
                self.assertEqual(opts['programName'], 'notepad')
                self.assertEqual(opts['programIdentity'], runner['TOOLS']['notepad'])
                self.assertNotIn('gameCandidate', opts)
                self.assertEqual(checked.call_args.args[1:3], ('--check-document', args.path.encode()))
            checked.reset_mock()
            for private, grant in [(False, False), (False, True), (True, True), (None, False)]:
                with patch.object(args, 'share_downloads', grant), self.assertRaisesRegex(runner['Failure'], 'private Downloads'):
                    invoke()
            private = True
            checked.assert_not_called()
            for change in [dict(command=False), dict(arguments=['/p'])]:
                with self.assertRaises(runner['Failure']):
                    invoke(**change)
            for attr, invalid in [('cwd', r'C:\Other'), ('path', r'C:\other.lnk'), ('launch_policy', None)]:
                with patch.object(args, attr, invalid), self.assertRaises(runner['Failure']):
                    invoke()
            hello.return_value = ['fex.launch-policy.v1']
            with self.assertRaisesRegex(runner['Failure'], 'missing guest document support'):
                invoke()
            checked.assert_not_called()
            hello.return_value = ['fex.command-open.v1']
            checked.side_effect = runner['Failure']('refused', 'unsafe document')
            with self.assertRaisesRegex(runner['Failure'], 'unsafe document'):
                invoke()

    def test_saved_application_id_needs_the_private_context_receipt_and_current_disk_proof(self):
        case = self.case
        runner = self.run_program.__globals__
        case.state.mkdir(parents=True)
        (case.state / 'runner.owner').write_bytes(os.fsencode(case.prefix))
        (case.state / 'home/prefix').mkdir(parents=True)
        policy = case.base / 'finewine-fex-launch-00000000-0000-0000-0000-000000000002.json'
        policy.touch(mode=0o600)
        path = r'C:\Steam\steamapps\common\Foo\Foo.exe'
        args = SimpleNamespace(path=path, app_key=None, cwd='', launch_policy=policy, arg=[], share_downloads=False)
        app = dict(windowsPath=path, name='Foo', isCommand=False)
        def invoke(*, command=False, saved=None):
            policy.write_text(json.dumps(dict(isCommand=command, arguments=[], environment=[])))
            meta = dict(case.metadata, programs=[app] if saved is None else saved, steamAppID='123')
            return self.run_program('launch', args, case.prefix, case.state, meta)

        def project(cmd, arg, settings, **kw):
            self.assertEqual(kw['context']['steamAppID'], '123')  # existing fix lookup
            return dict(graphics=True, probe=False, steamAppID='123')  # simulate even a stale helper

        def capture(listener, state, request, *args, **kw):
            self.assertNotIn(b'123', (request / 'argv').read_bytes())
            self.assertNotIn('steamAppID', json.loads((request / 'options').read_bytes()))
            self.assertFalse((request / 'windows.env').exists())
            marker = request / 'steam-app-id'
            return marker.read_bytes() if marker.exists() else None

        check = Mock(return_value=b'123')
        features = Mock(return_value=['fex.steam-app-id.v1'])
        with patch.dict(runner, STATE_ROOT=case.state_root, options=project, supervise=capture,
                        presentation_features=features, locked_plan=check), patch('tempfile.tempdir', str(case.base)):
            self.assertEqual(invoke(), b'123\n')
            self.assertEqual(check.call_args.args[1], '--check-steam-program')
            self.assertEqual(json.loads(check.call_args.args[2]), {'windowsPath': path, 'steamAppID': '123'})
            check.reset_mock()
            self.assertIsNone(invoke(command=True))
            for saved in ([], [app, app], [dict(app, isCommand=True)], [dict(app, runnerKey='driver')]):
                self.assertIsNone(invoke(saved=saved))
            with patch.object(args, 'launch_policy', None):
                self.assertIsNone(invoke())
            features.return_value = ['fex.launch-policy.v1']
            self.assertIsNone(invoke())
            check.assert_not_called()
            features.return_value = ['fex.steam-app-id.v1']
            check.return_value = b''
            self.assertIsNone(invoke())
            check.return_value = b'125'
            with self.assertRaises(runner['Failure']):
                invoke()
        for key in ('steamAppID', 'SteamGameID', 'SteamOverlayGameID'):
            with self.assertRaises(runner['Failure']):
                runner['stage_windows_environment'](case.state, {key: '123'})

    def test_steam_option_words_survive_stale_installation_and_identity_only_runners(self):
        case = self.case
        runner = self.run_program.__globals__
        case.state.mkdir(parents=True)
        (case.state / 'runner.owner').write_bytes(os.fsencode(case.prefix))
        (case.state / 'home/prefix').mkdir(parents=True)
        policy = case.base / 'finewine-fex-launch-00000000-0000-0000-0000-000000000003.json'
        policy.touch(mode=0o600)
        path = r'C:\Steam\steamapps\common\Foo\Foo.exe'
        words = ['FINEWINE_SYNC=off', '-arg', 'FINEWINE_GAME_MODE=on', '--', 'FINEWINE_SYNC=on']
        app = dict(windowsPath=path, name='Foo', isCommand=False, arguments=words)
        both = ['fex.steam-app-id.v1', 'fex.steam-options.v1', 'fex.sync-mode.v1']
        receipt = Mock(return_value=both)
        check = Mock(return_value=b'123')

        def invoke(saved=app, requested='123', command=False):
            args = SimpleNamespace(path=path, app_key=None, cwd='', launch_policy=policy, arg=[], share_downloads=False)
            record = dict(isCommand=command, arguments=words, environment=[], steamLaunchOptions=requested)
            policy.write_text(json.dumps(record))
            meta = dict(case.metadata, programs=[saved], steamAppID='123')
            return self.run_program('launch', args, case.prefix, case.state, meta)

        def project(cmd, arg, settings, **kw):
            context = kw['context']
            config = dict(graphics=True, probe=False, ntSync=True)
            if 'steamProgramAppID' in context:
                config['steamAppID'] = '123'
            if opts := context.get('steamLaunchOptions'):
                self.assertEqual(opts, dict(arguments=words, features=both))
                self.assertEqual(check.call_count, 1)
                config.update(steamOptionIndices=[0], ntSync=False)
            return config

        def capture(listener, state, request, lock, *args, **kw):
            self.assertFalse((request / 'windows.env').exists())
            config = json.loads((request / 'options').read_bytes())
            self.assertNotIn('steamOptionIndices', config)
            self.assertNotIn('steamLaunchOptions', config)
            if not config['ntSync']:
                self.assertEqual(lock, check.call_args.args[0])
                self.assertEqual(check.call_count, 1)
            argv = (request / 'argv').read_bytes().decode().split('\0')[1:-1]
            return argv, config['ntSync'], (request / 'steam-app-id').exists()

        with patch.dict(runner, STATE_ROOT=case.state_root, options=project, supervise=capture,
                        presentation_features=receipt, display_features=receipt, locked_plan=check), \
                patch('tempfile.tempdir', str(case.base)):
            self.assertEqual(invoke(), (words[1:], False, True))
            check.return_value = b''
            self.assertEqual(invoke(), (words, True, False))
            check.return_value = b'123'
            self.assertEqual(invoke(dict(app, arguments=words[1:])), (words, True, True))
            self.assertEqual(invoke(requested='124'), (words, True, True))
            self.assertEqual(invoke(command=True), (words, True, False))
            receipt.return_value = both[:1]
            self.assertEqual(invoke(), (words, True, True))
            receipt.return_value = []
            self.assertEqual(invoke(), (words, True, False))
            with self.assertRaises(runner['Failure']):
                invoke(requested={'features': both})
        for bad in ([-1], [1, 0], [0, 0], [True], [3], [4], ['0'], 0):
            with self.assertRaises(runner['Failure']):
                runner['apply_steam_arguments'](dict(steamOptionIndices=bad, steamAppID='123'),
                                                dict(steamLaunchOptions={'arguments': words}), SimpleNamespace(arg=words))

    def test_game_focus_opt_out_requires_a_matching_display_and_plan(self):
        case = self.case
        plan = case.root / 'bin/FineWineRunnerPlan'
        app = case.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        feature = 'fex.activation-fixes.v1'
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        args = SimpleNamespace(path=r'C:\Program.exe', app_key=None, cwd='', launch_policy=None, arg=[], share_downloads=False)

        def selected(probe=False):
            config = dict(graphics=True, probe=probe, activationFixes=False)
            with patch.dict(self.run_program.__globals__, options=Mock(return_value=config), launch=lambda *args: args[5],
                            launch_context=lambda *_: dict(isCommand=False)):
                return self.run_program('launch', args, case.prefix, case.state, case.metadata).get('activationFixes')

        plan.write_bytes(b'activationFixes')
        for marker, enabled in [(b'FineWine.GameFocus.WSD.v10\0', False), (b'FineWine.GameFocus.WSD.v1\0', True)]:
            self.display.write_bytes(marker)
            shutil.copy(self.display, app)
            manifest(case.root, False, signed_display=self.display, settings=True)
            self.assertEqual(feature in self.features(), enabled)
            self.assertIs(selected(), False if enabled else None)
            self.assertIsNone(selected(probe=True))
        app.write_bytes(b'other host')
        self.assertIsNone(selected())
        shutil.copy(self.display, app)
        plan.write_bytes(b'old')
        self.assertNotIn(feature, self.features())
        self.assertIsNone(selected())

    def test_resync_is_not_granted_by_native_mode_or_input(self):
        root = self.case.root
        feature = 'fex.display-resync.v1'
        plan = root / 'bin/FineWineRunnerPlan'
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        plan.write_bytes(b'displayResync')
        manifest(root, False, signed_display=self.display, settings=True)
        self.assertNotIn(feature, self.features())
        self.display.write_bytes(b'FineWine.DisplayResync.WSD.v1\0')
        shutil.copy(self.display, root / 'FineWine FEX Display.app/Contents/MacOS/wsd')
        manifest(root, False, signed_display=self.display, settings=True)
        self.assertIn(feature, self.features())
        self.assertNotIn('fex.game-input-source.v1', self.features())
        plan.write_bytes(b'old')
        self.assertNotIn(feature, self.features())

    def test_game_keyboard_requires_a_matching_plan_and_both_display_copies(self):
        case = self.case
        plan = case.root / 'bin/FineWineRunnerPlan'
        app = case.root / 'FineWine FEX Display.app/Contents/MacOS/wsd'
        feature = 'fex.game-input-source.v1'
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        args = SimpleNamespace(path=r'C:\Program.exe', app_key=None, cwd='', launch_policy=None, arg=[], share_downloads=False)

        def selected(command=False):
            config = dict(graphics=True, probe=False, gameInputSource=True)
            with patch.dict(self.run_program.__globals__, options=Mock(return_value=config), launch=lambda *args: args[5],
                            launch_context=lambda *_: dict(isCommand=command)):
                return self.run_program('launch', args, case.prefix, case.state, case.metadata).get('gameInputSource')

        plan.write_bytes(b'gameInputSource')
        for marker, enabled in [(b'FineWine.GameInputSource.WSD.v10\0', False), (b'FineWine.GameInputSource.WSD.v1\0', True)]:
            self.display.write_bytes(marker)
            shutil.copy(self.display, app)
            manifest(case.root, False, signed_display=self.display, settings=True)
            self.assertEqual(feature in self.features(), enabled)
            self.assertEqual(bool(selected()), enabled)
            self.assertIsNone(selected(True))
        app.write_bytes(b'old')
        self.assertIsNone(selected())
        shutil.copy(self.display, app)
        plan.write_bytes(b'old')
        self.assertIsNone(selected())

    def test_guest_options_verify_both_combo_clients_and_the_mesa_relay(self):
        root = self.case.root
        runner = self.run_program.__globals__
        feature = 'fex.guest-options.v1'
        user, themed, graphics, display = [root / f for f in runner['SETTINGS_CONSUMERS'][feature]]
        for file in (user, themed):
            file.write_bytes(('FINEWINE_MAC_DROPDOWNS\0').encode('utf-16le'))
        plan = root / 'bin/FineWineRunnerPlan'
        plan.write_bytes(b'guestOptions macDropdowns mesaCacheMiB followOutput forceActivation')
        display.write_bytes(b'FINEWINE_AUDIO_FOLLOW_OUTPUT\0FINEWINE_FORCE_ACTIVATION\0')
        shutil.copy(display, root / 'FineWine FEX Display.app/Contents/MacOS/wsd')
        shutil.copy(SCRIPTS / 'graphics.py', graphics)
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        manifest(root, False, signed_display=self.display, settings=True)
        self.assertIn(feature, self.features())
        for file in (user, themed, graphics, plan, display):
            before = file.read_bytes()
            file.write_bytes(b'legacy')
            self.assertNotIn(feature, self.features())
            manifest(root, False, signed_display=self.display, settings=True)
            self.assertNotIn(feature, self.features())
            file.write_bytes(before)
            manifest(root, False, signed_display=self.display, settings=True)
            self.assertIn(feature, self.features())

    def test_preparation_requires_the_matching_bootstrap_not_only_wineboot(self):
        root = self.case.root
        feature = 'fex.wine-ahead.v1'
        helper = root / 'bin/FineWineRunnerPlan'
        helper.write_bytes(helper.read_bytes() + b' startWineAhead')
        manifest = runpy.run_path(str(SCRIPTS / 'build.py'))['graphics_manifest']
        session = root / 'probes/wine-session.sh'
        manifest(root, False, signed_display=self.display, settings=True)
        self.assertNotIn(feature, self.features())
        shutil.copy(SCRIPTS / 'wine-session.sh', session)
        manifest(root, False, signed_display=self.display, settings=True)
        self.assertIn(feature, self.features())
        session.write_bytes(b'old bootstrap')
        self.assertNotIn(feature, self.features())
        with patch.dict(self.run_program.__globals__, options=Mock(return_value={'startWineAhead': True})):
            with self.assertRaisesRegex(self.run_program.__globals__['Failure'], 'preparation disabled'):
                self.run_program('prepare', SimpleNamespace(), self.case.prefix, self.case.state, self.case.metadata)
        self.assertFalse(self.case.state.exists())


if __name__ == '__main__':
    unittest.main()
