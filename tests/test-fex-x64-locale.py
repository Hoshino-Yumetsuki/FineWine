#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests. Set FINEWINE_RUNNER_PLAN to the built Swift helper to also test macOS policy."""

import io
import json
import os
import runpy
import subprocess
import tempfile
import unittest
import uuid
from contextlib import nullcontext, redirect_stderr
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
PLAN = os.getenv('FINEWINE_RUNNER_PLAN')
LEGACY_UI = {
    'macSystemFont': 'FINEWINE_MAC_FONT',
    'macMenus': 'FINEWINE_MAC_MENUS',
    'macMenuBar': 'FINEWINE_MAC_MENU_BAR',
    'macDropdowns': 'FINEWINE_MAC_DROPDOWNS',
    'macProgressPanels': 'FINEWINE_NATIVE_PROGRESS',
}


class LocaleTransport(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.data = self.root / 'sysroot/usr/lib/locale/C.utf8'
        (self.data / 'LC_MESSAGES').mkdir(parents=True)
        (self.data / 'LC_MESSAGES/SYS_LC_MESSAGES').touch()
        (self.data / 'LC_CTYPE').touch()
        self.session = runpy.run_path(str(HERE / 'run-fex'))['session']
        self.session.__globals__['ROOT'] = self.root
        self.localtime = self.root / 'localtime'
        self.session.__globals__['SYSTEM_LOCALTIME'] = self.localtime
        self.prepare = self.session.__globals__['prepare_locale']

    def test_runner_passes_only_native_inherited_locale_to_plan(self):
        options = runpy.run_path(str(HERE / 'runner.py'))['options']
        expected = dict(HOME=str(self.root), TMPDIR=str(self.root), LANG='fr_CA.UTF-8', LC_ALL='de_DE.UTF-8')
        shell = dict(expected, LOCPATH='/outside', LC_CTYPE='UTF-8', LC_MESSAGES='da_DK', WINEPREFIX='/elsewhere',
                     FINEWINE_MENU_ANSWER='3/1', FINEWINE_FULLSCREEN='exclusive', FINEWINE_COMMAND_SHORTCUTS='0',
                     TZ='America/New_York', TZDIR='/outside')
        shell.update(dict.fromkeys(LEGACY_UI.values(), '0'))
        settings = dict(nonUnicodeLanguage='japanese')
        locale = dict(LANG=expected['LANG'], LC_CTYPE='ja_JP.UTF-8')
        with patch.dict(os.environ, shell, clear=True), patch.object(subprocess, 'run') as run:
            run.return_value = SimpleNamespace(returncode=0, stdout=json.dumps({'locale': locale}))
            config = options('tool', SimpleNamespace(), settings)
        self.assertEqual(run.call_args.kwargs['env'], expected)
        self.assertEqual(json.loads(run.call_args.kwargs['input']), settings)
        self.assertEqual(config['locale'], locale)

    def launch(self, **options):
        state, request, scratch = [self.root / leaf for leaf in ('state', 'request', 'scratch')]
        for folder in (state, request, scratch):
            folder.mkdir(mode=0o700, exist_ok=True)
        config = dict(locale={'LANG': 'fr_CA.UTF-8'}, graphics=False, registry='', fex=[], dpi=96, retinaMode=False,
                      renderPercent=100, debugChannels='-all', probe=False, metalHUD=False, roundedWindows=True)
        config.update(options)
        (request / 'options').write_text(json.dumps(config))
        engine = SimpleNamespace(poll=lambda: 0, returncode=0)
        process = Mock(return_value=nullcontext(engine))
        with patch.object(runpy, 'run_path', return_value={'verify': lambda *a, **kw: None}), \
             patch.object(Path, 'is_socket', return_value=True), \
             patch.dict(self.session.__globals__, prepare_fonts=lambda *a, **kw: None,
                        display_executable=lambda root: root / 'bin/wsd', publish_exit=lambda *a: None, process=process), \
             patch.dict(os.environ, LANG='it_IT.UTF-8', LC_ALL='en_GB.UTF-8', FINEWINE_FULLSCREEN='host-value'), \
             redirect_stderr(io.StringIO()):
            self.session(state, request, scratch, 0)
        return [call.args[:2] for call in process.call_args_list]

    def test_launch_binds_distinct_names_read_only_before_wineboot(self):
        locale = dict(LANG='fr_CA.UTF-8', LC_CTYPE='ja_JP.UTF-8', LC_MESSAGES='fr_CA.UTF-8')
        (cmd, env), = self.launch(locale=locale, probe=True, fullScreenMode='exclusive')
        self.assertEqual(cmd[0].name, 'fexdarwin-run')
        self.assertNotIn('FINEWINE_FULLSCREEN', env)
        variables = [cmd[i + 1] for i, flag in enumerate(cmd) if flag == '--env']
        self.assertFalse(any(v.startswith('FINEWINE_FULLSCREEN=') for v in variables))
        self.assertEqual({v for v in variables if v.startswith(('LANG=', 'LC_', 'LOCPATH='))},
                         {f'{k}={v}' for k, v in locale.items()})
        self.assertFalse(set(env).intersection(locale))
        binds = [b for b in env['FEXDARWIN_BIND'].split(';') if b.startswith('/usr/lib/locale/')]
        self.assertCountEqual(binds, [f'/usr/lib/locale/{v}={self.data}:ro' for v in set(locale.values())])
        self.assertEqual(cmd[-2:], ['/bin/sh', '/opt/finewine/wine-session.sh'])
        self.assertEqual(list(self.data.parent.iterdir()), [self.data])

    def test_guest_uses_named_system_zone_and_historical_rules_before_wineboot(self):
        public = Path('/usr/share/zoneinfo')
        zones = self.root / 'zones;alias:ro'
        zones.symlink_to(public)
        self.session.__globals__['SYSTEM_ZONEINFO'] = zones
        # April 1 was standard time in New York in 2006, daylight time in 2007.
        for name, offsets in [('America/New_York', (-300, -240)), ('US/Eastern', (-300, -240)),
                              ('Asia/Kathmandu', (345, 345)), ('America/Argentina/Buenos_Aires', (-180, -180)),
                              ('Etc/GMT+5', (-300, -300)), ('Etc/GMT-2', (120, 120)), ('UTC', (0, 0))]:
            with self.subTest(name=name), patch.dict(os.environ, TZ='Pacific/Auckland', TZDIR='/outside'):
                self.localtime.symlink_to(zones / name)
                display, renderer, (cmd, env) = self.launch(graphics=True)
                self.localtime.unlink()
                for native in (display[1], renderer[1], env):
                    self.assertTrue({'TZ', 'TZDIR'}.isdisjoint(native))
                args = [cmd[i + 1] for i, flag in enumerate(cmd) if flag == '--env']
                tz, = [arg[3:] for arg in args if arg.startswith('TZ=')]
                tzdir, = [arg[6:] for arg in args if arg.startswith('TZDIR=')]
                self.assertEqual(tzdir, '/usr/share/zoneinfo')
                self.assertEqual(tz, str((public / name).resolve(strict=True).relative_to(public.resolve(strict=True))))
                mounts = [b for b in env['FEXDARWIN_BIND'].split(';') if b.startswith(tzdir + '=')]
                self.assertEqual(mounts, [f'{tzdir}={public.resolve(strict=True)}:ro'])
                source = Path(mounts[0].split('=', 1)[1][:-3]) / tz
                with source.open('rb') as f:
                    zone = ZoneInfo.from_file(f)
                self.assertEqual(tuple(datetime.fromtimestamp(t, zone).utcoffset().total_seconds() / 60
                                       for t in (1143892800, 1175428800)), offsets)

    def test_missing_or_unsafe_zone_preserves_guest_defaults(self):
        with patch.dict(os.environ, TZ=':/outside', TZDIR='/outside'):
            (cmd, env), = self.launch()
        self.assertFalse(any(str(arg).startswith(('TZ=', 'TZDIR=')) for arg in cmd))
        self.assertNotIn('/usr/share/zoneinfo=', env['FEXDARWIN_BIND'])
        public = Path('/usr/share/zoneinfo')
        for target in (self.localtime, public, public / 'leapseconds', self.root / 'missing'):
            with self.subTest(target=target):
                self.localtime.symlink_to(target)
                self.assertEqual(self.launch(), [(cmd, env)])
                self.localtime.unlink()

        zones = self.root / 'zoneinfo'
        zones.mkdir()
        self.session.__globals__['SYSTEM_ZONEINFO'] = zones
        outside = self.root / 'zoneinfo-other'
        outside.mkdir()
        data = (public / 'UTC').read_bytes()
        (outside / 'UTC').write_bytes(data)
        (zones / 'Escape').symlink_to(outside / 'UTC')
        for name in ('Escape', 'Bad;name', 'Bad=name', 'Bad:ro', 'Bad\n', '.hidden', 'A' * 64, 'Writable'):
            with self.subTest(name=name):
                target = zones / name
                if not target.is_symlink():
                    target.write_bytes(data)
                if name == 'Writable':
                    target.chmod(0o620)
                self.localtime.symlink_to(target)
                self.assertEqual(self.launch(), [(cmd, env)])
                self.localtime.unlink()

    def test_fullscreen_is_only_for_wsd_and_optional_on_old_plans(self):
        for mode in (None, 'space', 'borderless', 'exclusive'):
            with self.subTest(mode=mode):
                settings = {} if mode is None else {'fullScreenMode': mode}
                processes = self.launch(graphics=True, **settings)
                self.assertCountEqual([cmd[0].name for cmd, _ in processes], ['wsd', 'virgl_test_server', 'fexdarwin-run'])
                for cmd, env in processes:
                    if cmd[0].name == 'wsd' and mode is not None:
                        self.assertEqual(env['FINEWINE_FULLSCREEN'], mode)
                    else:
                        self.assertNotIn('FINEWINE_FULLSCREEN', env)
                    self.assertFalse(any(str(arg).startswith('FINEWINE_FULLSCREEN=') for arg in cmd))

    def test_builtin_native_ui_ignores_legacy_plan_switches(self):
        cases = [{key: False} for key in LEGACY_UI]
        cases.append(dict(macMenus=True, macMenuBar=False, macDropdowns=False))
        cases.extend(dict.fromkeys(LEGACY_UI, value) for value in (False, True, 0, '0', None))
        for graphics in (False, True):
            defaults = self.launch(graphics=graphics)
            for options in cases:
                with self.subTest(graphics=graphics, options=options):
                    self.assertEqual(self.launch(graphics=graphics, **options), defaults)

    def test_host_and_prefix_cannot_override_native_ui_or_architecture(self):
        shell = dict.fromkeys(LEGACY_UI.values(), '0')
        shell.update(FINEWINE_MENU_ANSWER='3/1', FINEWINE_MENU_ANSWER_DELAY='1', FINEWINE_WINEBOOT_WAIT='0',
                     FINEWINE_MAC_CONTROLS='0', FINEWINE_LIVE_CONTROLS='1', WINEARCH='win32')
        defaults = self.launch(graphics=True)
        with patch.dict(os.environ, shell):
            processes = self.launch(graphics=True, environment=shell, architecture='win32',
                                    macAppearance=False, liveMacControls=True)
        for cmd, env in processes:
            self.assertFalse(shell.keys() & env.keys())
            guest = [cmd[i + 1] for i, arg in enumerate(cmd) if arg == '--env']
            self.assertEqual([v for v in guest if v.partition('=')[0] in shell],
                             ['WINEARCH=win64'] if cmd[0].name == 'fexdarwin-run' else [])
        self.assertEqual(processes, defaults)

    def test_control_capability_stays_on_wsd_and_grayscale_is_guest_only(self):
        key = 'FINEWINE_MAC_CONTROLS'
        defaults = self.launch(graphics=True)
        gray = 'FINEWINE_FEX_GRAY_TEXT'
        with patch.dict(os.environ, {gray: '1'}):
            self.assertEqual(defaults, self.launch(graphics=True))
        self.assertNotIn(gray, str(defaults))
        enabled = self.launch(graphics=True, drawMacControls=True)
        for cmd, env in enabled:
            self.assertNotIn(gray, env)
            if cmd[0].name == 'fexdarwin-run':
                i = cmd.index(gray + '=1')
                self.assertEqual(cmd[i - 1], '--env')
                del cmd[i - 1:i + 1]
        self.assertEqual(enabled, defaults)
        processes = self.launch(graphics=True, drawMacControls=False)
        for cmd, env in processes:
            self.assertEqual(env.pop(key, None), '0' if cmd[0].name == 'wsd' else None)
        self.assertEqual(processes, defaults)
        for invalid in (0, '0', None, [], {}):
            with self.assertRaisesRegex(ValueError, 'control appearance'):
                self.launch(graphics=True, drawMacControls=invalid)

    def test_only_wsd_receives_the_supervised_launch_id(self):
        key, private = 'FINEWINE_FEX_LAUNCH_ID', 'FINEWINE_FEX_SUPERVISED_LAUNCH'
        launch_id, spoof = str(uuid.uuid4()), str(uuid.uuid4())
        options = dict(graphics=True, metalFXUpscaling=False, environment={key: spoof, private: spoof},
                       launchID=spoof, architecture='win32')
        with patch.dict(os.environ, {key: spoof}, clear=True):
            baseline = self.launch(**options)
            self.assertNotIn(key, str(baseline))
            with patch.dict(os.environ, {private: launch_id}):
                display, renderer, engine = self.launch(**options)
            self.assertEqual(display[1].pop(key), launch_id)
            self.assertEqual(display[1]['FINEWINE_METALFX_AUTO'], '0')
            self.assertEqual([display, renderer, engine], baseline)
            self.assertNotIn(launch_id, (self.root / 'request/options').read_text())
            with patch.dict(os.environ, {private: launch_id}):
                headless = self.launch(graphics=False)
            self.assertEqual(headless, self.launch(graphics=False))
            for name in (key, private):
                with self.assertRaisesRegex(ValueError, 'guest compatibility'):
                    self.launch(graphics=True, guestEnvironment={name: spoof})

    def test_launch_id_rejects_noncanonical_or_non_v4_uuids(self):
        valid = '12345678-abcd-4abc-8def-123456789abc'
        for value in ('', valid.upper(), valid.replace('-', ''), '{' + valid + '}', valid + '\n',
                      valid.replace('-4abc', '-1abc'), valid.replace('-8def', '-7def'), '../' + valid):
            with self.subTest(value=value), patch.dict(os.environ, FINEWINE_FEX_SUPERVISED_LAUNCH=value), \
                    self.assertRaisesRegex(ValueError, 'supervised launch ID'):
                self.launch(graphics=True)

    def test_native_syscalls_require_explicit_guest_opt_in(self):
        key = 'WINE_HACK_NATIVE_SYSCALLS'
        cases = [({}, '1', []), (dict(nativeSyscalls=True), '0', [key + '=1'])]
        cases.extend((dict(nativeSyscalls=value), '1', []) for value in (False, None, 1, '1', 'true'))
        for graphics in (False, True):
            for options, inherited, expected in cases:
                with self.subTest(graphics=graphics, options=options), patch.dict(os.environ, {key: inherited}):
                    processes = self.launch(graphics=graphics, **options)
                    for _, env in processes:
                        self.assertNotIn(key, env)
                    cmd, _ = processes[-1]
                    self.assertEqual(cmd[0].name, 'fexdarwin-run')
                    guest = [cmd[i + 1] for i, arg in enumerate(cmd) if arg == '--env']
                    self.assertEqual([v for v in guest if v.partition('=')[0] == key], expected)

    def test_native_shader_activity_and_effects_are_not_guest_environment(self):
        channel = 'finewine.shaderoverlay.DualDev'
        options = dict(graphics=True, shaderFile='.shader-123test', shaderOverlay='detailed', shaderNotify=channel,
                       metalFXUpscaling=True, macStyleIcons=False, tuneShaderCompilation=True)
        display, renderer, guest = self.launch(**options)
        self.assertEqual(display[1]['FINEWINE_METALFX_AUTO'], '1')
        self.assertEqual(display[1]['FINEWINE_MAC_ICONS'], '0')
        self.assertEqual(display[1]['FINEWINE_SHADER_OVERLAY'], 'detailed')
        self.assertEqual(display[1]['FINEWINE_SHADER_NOTIFY'], channel)
        self.assertNotIn('FW_DXMT_MAX_CONCURRENT_COMPILATION', display[1])
        self.assertEqual(renderer[1]['FW_DXMT_MAX_CONCURRENT_COMPILATION'], '1')
        self.assertEqual(display[1]['FINEWINE_SHADER_ACTIVITY'], str(self.root/'state'/options['shaderFile']))
        self.assertEqual(display[1]['FINEWINE_SHADER_ACTIVITY'], renderer[1]['FINEWINE_SHADER_ACTIVITY'])
        for key in ('FINEWINE_SHADER_NOTIFY', 'FINEWINE_SHADER_OVERLAY', 'FINEWINE_METALFX_AUTO', 'FINEWINE_MAC_ICONS'):
            self.assertNotIn(key, renderer[1])
        for key in ('FINEWINE_SHADER_', 'FINEWINE_METALFX_AUTO', 'FW_DXMT_', 'FINEWINE_MAC_ICONS', '.shader-'):
            self.assertNotIn(key, str(guest))
        for change in (dict(shaderFile='../outside'), dict(shaderFile='.shader-a/b'), dict(shaderOverlay='bad'),
                       dict(shaderNotify='not.ours')):
            with self.assertRaisesRegex(ValueError, 'shader activity plan'):
                self.launch(**dict(options, **change))

    def test_malformed_fullscreen_plan_never_reaches_wsd(self):
        for mode in ('', 'Space', 'other', 'exclusive\n', None, True, []):
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, 'full-screen mode'):
                self.launch(graphics=True, fullScreenMode=mode)

    def test_untrusted_mount_names_and_environment_are_refused(self):
        for bad in (None, [], {}, {'LANG': 'en_US.UTF-8', 'LOCPATH': 'de_DE.UTF-8'},
                    *({'LANG': v} for v in (None, '', '../en.UTF-8', 'en;X=Y.UTF-8', 'x:ro', 'en.UTF-8\n', 'a' * 100))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.prepare(bad, {})

    def test_missing_guest_data_cannot_silently_fall_back_to_english(self):
        (self.data / 'LC_CTYPE').unlink()
        with self.assertRaisesRegex(ValueError, 'locale data'):
            self.prepare({'LANG': 'de_DE.UTF-8'}, {})


@unittest.skipUnless(PLAN, 'set FINEWINE_RUNNER_PLAN to a native FineWineRunnerPlan')
class NativeLocalePolicy(unittest.TestCase):
    def plan(self, settings, status=0, **env):
        with tempfile.TemporaryDirectory() as home:
            result = subprocess.run([PLAN], env=dict(HOME=home, TMPDIR=home, **env), capture_output=True,
                                    input=json.dumps(settings).encode(), timeout=10)
        self.assertEqual(result.returncode, status, result.stderr)
        if not status:
            return json.loads(result.stdout)['locale']

    def test_automatic_with_redirected_home_and_no_shell_locale(self):
        auto = self.plan({})
        self.assertRegex(auto['LANG'], r'^[a-z]{2,3}(?:_[A-Z0-9]{2,3})?\.UTF-8$')
        self.assertIn('LC_MESSAGES', auto)
        self.assertEqual(self.plan({'nonUnicodeLanguage': 'automatic'}), auto)
        self.assertEqual(self.plan({}, LANG='UTF-8'), auto)
        self.assertEqual(self.plan({}, LANG='C'), auto)
        self.assertEqual(self.plan({'nonUnicodeLanguage': 'chineseSimplified'}), dict(auto, LC_CTYPE='zh_CN.UTF-8'))

    def test_non_unicode_language_changes_system_not_ui(self):
        shell = dict(LANG='fr_CA.UTF-8', LC_ALL='de_DE.UTF-8')
        self.assertEqual(self.plan({}, **shell), shell)
        for key, code in [('chineseSimplified', 'zh_CN'), ('chineseTraditional', 'zh_TW'), ('japanese', 'ja_JP'),
                          ('korean', 'ko_KR'), ('english', 'en_US')]:
            with self.subTest(key=key):
                self.assertEqual(self.plan({'nonUnicodeLanguage': key}, **shell),
                                 dict(LANG=shell['LANG'], LC_CTYPE=code + '.UTF-8'))

    def test_only_explicit_locale_overrides_win_in_order(self):
        entries = [('LC_CTYPE', 'it_IT'), ('LC_MESSAGES', 'sr-Latn-RS'), ('LANG', 'nl_NL.utf8'),
                   ('LOCPATH', '/outside'), ('LC_CTYPE', 'ko_KR'), ('LC_ALL', 'fr_CA'), ('WINEDEBUG', 'unrelated')]
        settings = dict(nonUnicodeLanguage='japanese', environment=[
            dict(id=str(uuid.uuid4()), name=k, value=v) for k, v in entries])
        self.assertEqual(self.plan(settings, LC_ALL='en_US.UTF-8'),
                         dict(LANG='nl_NL.UTF-8', LC_CTYPE='ko_KR.UTF-8', LC_MESSAGES='sr-Latn-RS.UTF-8',
                              LC_ALL='fr_CA.UTF-8'))
        settings['environment'][0]['value'] = 'en_US;not-used'
        settings['environment'] = settings['environment'][:1]
        self.plan(settings, status=126)


if __name__ == '__main__':
    unittest.main()
