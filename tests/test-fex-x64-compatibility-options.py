#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline run-fex plan tests: inspect process environments without starting any helpers."""

from contextlib import nullcontext, redirect_stderr
import io
from itertools import product
import json
import os
from pathlib import Path
import runpy
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


BACKEND = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/run-fex'
COMMAND = 'FINEWINE_COMMAND_SHORTCUTS'
CAMERA = 'FINEWINE_KEEP_CAMERA_ROWS'
DUALSTACK = 'FINEWINE_DUALSTACK_IPV4_OPTIONS'
KEYS = (COMMAND, CAMERA, DUALSTACK)
SFN = 'WINE_DISABLE_SFN'
BIAS = 'WINE_RAM_REPORTING_BIAS'


class CompatibilityOptions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.state = self.root / 'state'
        self.request = self.state / 'request-test'
        self.request.mkdir(parents=True)
        self.session = runpy.run_path(str(BACKEND))['session']

    def launch(self, graphics, **options):
        plan = dict(graphics=graphics, registry='', fex=[], dpi=96, retinaMode=True, renderPercent=100,
                    debugChannels='-all', probe=False, metalHUD=False, roundedWindows=False, **options)
        (self.request / 'options').write_text(json.dumps(plan))
        self.spawn = Mock(return_value=nullcontext(SimpleNamespace(poll=lambda: 0, returncode=0)))
        with patch.dict(self.session.__globals__, ROOT=self.root, process=self.spawn, prepare_fonts=Mock(),
                        display_executable=lambda root: root / 'bin/wsd', publish_exit=Mock(),
                        prepare_locale=Mock(return_value={}), prepare_timezone=Mock(return_value={})), \
             patch.object(runpy, 'run_path', return_value={'verify': Mock()}), \
             patch.object(Path, 'is_socket', return_value=True), redirect_stderr(io.StringIO()):
            self.session(self.state, self.request, self.root, 0)
        calls = [call.args[:2] for call in self.spawn.call_args_list]
        roles = ['wsd', 'virgl_test_server', 'fexdarwin-run'] if graphics else ['fexdarwin-run']
        self.assertEqual([cmd[0].name for cmd, _ in calls], roles)
        cmd, engine = calls[-1]
        guest = [cmd[i + 1] for i, arg in enumerate(cmd) if arg == '--env']
        display, renderer = (calls[0][1], calls[1][1]) if graphics else ({}, {})
        return display, renderer, engine, guest

    def test_absent_and_empty_plans_ignore_inherited_environment(self):
        shell = {COMMAND: '0', CAMERA: '1', DUALSTACK: '0', 'FINEWINE_PRIVATE_TEST': '1', 'DYLD_LIBRARY_PATH': '/outside'}
        for graphics in (False, True):
            with self.subTest(graphics=graphics), patch.dict(os.environ, {}, clear=True):
                baseline = self.launch(graphics)
                with patch.dict(os.environ, shell):
                    self.assertEqual(self.launch(graphics), baseline)
                    self.assertEqual(self.launch(graphics, compatibilityOptions={}), baseline)
                    self.assertEqual(self.launch(graphics, environment=shell), baseline)
                for env in baseline[:3]:
                    self.assertTrue(shell.keys().isdisjoint(env))
                self.assertFalse(any(row.partition('=')[0] in shell for row in baseline[3]))

    def test_chromium_opt_out_is_typed_and_only_reaches_the_wine_guest(self):
        key = 'FINEWINE_CHROMIUM_FLAGS'
        for graphics in (False, True):
            baseline = self.launch(graphics)
            with patch.dict(os.environ, {key: '--untrusted'}):
                self.assertEqual(self.launch(graphics, environment={key: 'none'}), baseline)
                self.assertEqual(self.launch(graphics, disableChromiumDefaults=False), baseline)
                opted = self.launch(graphics, disableChromiumDefaults=True)
            self.assertEqual(opted[:3], baseline[:3])
            for env in opted[:3]:
                self.assertNotIn(key, env)
            self.assertCountEqual(opted[3], baseline[3] + [key + '=none'])
            for bad in (None, 0, 1, 1.0, '', 'none', '--example', [], {}):
                with self.subTest(value=bad), self.assertRaisesRegex(ValueError, 'Chromium'):
                    self.launch(graphics, disableChromiumDefaults=bad)
                self.spawn.assert_not_called()
            for options in [dict(guestEnvironment={key: 'none'}), dict(compatibilityOptions={key: True})]:
                with self.assertRaisesRegex(ValueError, 'compatibility'):
                    self.launch(graphics, **options)
                self.spawn.assert_not_called()

    def test_each_switch_reaches_only_its_consumer(self):
        with patch.dict(os.environ, dict.fromkeys(KEYS, '1')):
            for graphics in (False, True):
                display, renderer, engine, guest = self.launch(graphics)
                for values in product((None, False, True), repeat=3):
                    flags = {k: v for k, v in zip(KEYS, values) if v is not None}
                    with self.subTest(graphics=graphics, flags=flags):
                        wsd, virgl, native, wine = self.launch(graphics, compatibilityOptions=flags)
                        expected = display.copy()
                        if graphics and COMMAND in flags:
                            expected[COMMAND] = '1' if flags[COMMAND] else '0'
                        if graphics and flags.get(CAMERA):
                            expected[CAMERA] = '1'
                        self.assertEqual(wsd, expected)
                        self.assertEqual(virgl, renderer)
                        self.assertEqual(native, engine)
                        extra = [f'{DUALSTACK}={int(flags[DUALSTACK])}'] if DUALSTACK in flags else []
                        self.assertCountEqual(wine, guest + extra)

    def test_file_memory_options_are_session_local_unix_guest_integers(self):
        shell = {SFN: '1', BIAS: '2048'}
        for graphics in (False, True):
            baseline = self.launch(graphics)
            with patch.dict(os.environ, shell):
                self.assertEqual(self.launch(graphics, environment=shell), baseline)
                for env in baseline[:3]:
                    self.assertTrue(shell.keys().isdisjoint(env))
                self.assertFalse(any(row.partition('=')[0] in shell for row in baseline[3]))
                for bit, bias in product((None, 0, 1), (None, 0, 1, 1024, 1048576)):
                    flags = {k: v for k, v in ((SFN, bit), (BIAS, bias)) if v is not None}
                    with self.subTest(graphics=graphics, flags=flags):
                        session = self.launch(graphics, fileMemoryOptions=flags)
                        self.assertEqual(session[:3], baseline[:3])
                        expected = [f'{k}={v}' for k, v in flags.items() if v]
                        self.assertCountEqual(session[3], baseline[3] + expected)
                self.assertEqual(self.launch(graphics, fileMemoryOptions={SFN: 0, BIAS: 0}), baseline)
                self.assertEqual(self.launch(graphics), baseline)

    def test_file_memory_rejects_malformed_or_redirected_values_before_spawn(self):
        invalid = [None, False, 0, '1', [], [[SFN, 1]], {SFN: 2}, {BIAS: 1048577}]
        invalid += [{SFN: 1, key: 0} for key in ('', SFN.lower(), BIAS + ' ', 'PATH', DUALSTACK)]
        invalid += [{key: value} for key in (SFN, BIAS) for value in (None, False, True, -1, 1.0, '1', [], {})]
        for graphics, flags in product((False, True), invalid):
            with self.subTest(graphics=graphics, flags=flags):
                with self.assertRaisesRegex(ValueError, 'file/memory'):
                    self.launch(graphics, fileMemoryOptions=flags)
                self.spawn.assert_not_called()
        for key in (SFN, BIAS):
            for options in (dict(guestEnvironment={key: '1'}), dict(compatibilityOptions={key: True})):
                with self.assertRaisesRegex(ValueError, 'compatibility'):
                    self.launch(True, fileMemoryOptions={key: 0}, **options)
                self.spawn.assert_not_called()

    def test_malformed_options_fail_before_any_spawn_even_without_graphics(self):
        invalid = [None, False, 0, 1, '', '1', [], [[COMMAND, True]]]
        wrong_keys = ('', CAMERA.lower(), DUALSTACK + ' ', 'FINEWINE_OTHER', 'WINE_HEAP_TOP_DOWN', 'PATH')
        invalid += [{COMMAND: True, key: False} for key in wrong_keys]
        invalid += [{key: value} for key in KEYS for value in (None, 0, 1, 1.0, '0', '1', 'true', [], {})]
        for graphics, flags in product((False, True), invalid):
            with self.subTest(graphics=graphics, flags=flags):
                with self.assertRaisesRegex(ValueError, 'compatibility'):
                    self.launch(graphics, compatibilityOptions=flags)
                self.spawn.assert_not_called()

    def test_guest_environment_cannot_override_or_redirect_switches(self):
        for key in KEYS:
            with self.subTest(key=key):
                with self.assertRaisesRegex(ValueError, 'guest compatibility'):
                    self.launch(True, compatibilityOptions={key: False}, guestEnvironment={key: '1'})
                self.spawn.assert_not_called()


if __name__ == '__main__':
    unittest.main()
