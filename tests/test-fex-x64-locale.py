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
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
PLAN = os.getenv('FINEWINE_RUNNER_PLAN')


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
        self.prepare = self.session.__globals__['prepare_locale']

    def test_runner_passes_only_native_inherited_locale_to_plan(self):
        options = runpy.run_path(str(HERE / 'runner.py'))['options']
        expected = dict(HOME=str(self.root), TMPDIR=str(self.root), LANG='fr_CA.UTF-8', LC_ALL='de_DE.UTF-8')
        shell = dict(expected, LOCPATH='/outside', LC_CTYPE='UTF-8', LC_MESSAGES='da_DK', WINEPREFIX='/elsewhere',
                     FINEWINE_FULLSCREEN='exclusive')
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
