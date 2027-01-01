# SPDX-License-Identifier: LGPL-2.1-or-later
"""DualSense projection and real translator tests. No controller or running Wine needed."""
from pathlib import Path
import json
import os
import runpy
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HERE = ROOT / 'scripts/fex-x64'
SERIES = runpy.run_path(str(HERE / 'controller-series.py'))
PATCHES = ROOT / 'patches/runtime'


class ControllerAdapter(unittest.TestCase):
    def test_guest_patch_scope_and_replay_boundaries(self):
        self.assertEqual(SERIES['SERIES'], ('0080', '0084', '0085'))
        for number in SERIES['SERIES']:
            source, = PATCHES.glob(number + '-*.patch')
            patch = SERIES['adapt'](source)
            names = tuple(s[6:] for s in patch.splitlines() if s.startswith('+++ b/'))
            self.assertEqual(names, SERIES['FILES'][number])
            self.assertNotIn('winecoreaudio.drv', patch)
            self.assertNotIn('IOHIDDeviceOpen', patch)
            if number == '0085':
                self.assertLess(patch.index('pdo->xinput_link_name, FALSE'), patch.index('pdo->keyboard_link_name, FALSE'))
            if number == '0084':
                self.assertIn('FineWine.DualSense.Unix.v1', patch)
                self.assertIn('/run/obelisk/', patch)
                self.assertIn('STATUS_NOT_SUPPORTED', patch)
                self.assertNotIn('getenv("FINEWINE_DS_', patch)

    @unittest.skipUnless(os.getenv('FINEWINE_RUNNER_PLAN'), 'set FINEWINE_RUNNER_PLAN to the paired Swift helper')
    def test_swift_and_display_agree_on_all_ten_prefix_settings(self):
        project = runpy.run_path(str(HERE / 'run-fex'))['controller_options']

        def plan(settings):
            # No user game or user HOME. Per-program environment rows must not override
            # the controller profile even if supplied outside the app editor.
            request = dict(settings=dict(matchAudioDevicePeriod=False, **settings),
                           launch=dict(executable=r'C:\Test.exe', isCommand=True,
                                       environment=[dict(name='FINEWINE_DS_XINPUT', value='rumble')]))
            with tempfile.TemporaryDirectory() as temp:
                output = subprocess.check_output([os.environ['FINEWINE_RUNNER_PLAN']], input=json.dumps(request),
                                                 text=True, timeout=15, env={'HOME': temp, 'TMPDIR': temp})
            obj = json.loads(output)
            for field in ('windowsEnvironment', 'guestEnvironment'):
                self.assertFalse(any(key.startswith('FINEWINE_DS_') for key in obj.get(field, {})))
            return project(obj)

        defaults = plan({})
        self.assertEqual(defaults, {})
        fields = dict(dualSenseBluetoothAsWired=True, dualSenseAsDualShock4=True, dualSenseEdgeAsDualSense=True,
                      dualSenseXInput='pad', dualSenseTriggerR2='weapon', dualSenseTriggerL2='resist',
                      dualSenseTriggerR2Strength=8, dualSenseTriggerL2Strength=1, dualSenseTriggerReplace=True,
                      dualSenseImprovedRumble=False)
        expected = dict(BLUETOOTH='wired', EDGE='dualsense', PAD_AS='dualshock4', TRIGGER_R2='weapon@8',
                        TRIGGER_L2='resist@1', TRIGGER_R2_REPLACE='on', TRIGGER_L2_REPLACE='on',
                        RUMBLE_EMULATION='legacy')
        self.assertEqual(plan(fields), {'FINEWINE_DS_' + k: v for k, v in expected.items()})
        fields.update(dualSenseAsDualShock4=False, dualSenseTriggerR2='off', dualSenseTriggerL2Strength=12)
        result = plan(fields)
        self.assertEqual(result['FINEWINE_DS_XINPUT'], 'pad')
        self.assertEqual(result['FINEWINE_DS_TRIGGER_L2'], 'resist')
        self.assertNotIn('FINEWINE_DS_TRIGGER_R2_REPLACE', result)
        self.assertNotIn('FINEWINE_DS_TRIGGER_R2', result)
        self.assertEqual(plan({}), defaults)

    def test_projection_is_accepted_only_on_the_dedicated_control_channel(self):
        relay = runpy.run_path(str(HERE / 'run-fex'))
        display = relay['display_policy']
        self.assertNotIn('FINEWINE_FEX_DUALSENSE', display({'dualSense': {}}))
        self.assertNotIn('FINEWINE_FEX_DUALSENSE', display({}))
        controls = {'FINEWINE_DS_BLUETOOTH': 'wired', 'FINEWINE_DS_XINPUT': 'rumble',
                    'FINEWINE_DS_TRIGGER_R2_REPLACE': 'on', 'FINEWINE_DS_TRIGGER_L2': 'resist',
                    'FINEWINE_DS_EDGE': 'dualsense', 'FINEWINE_DS_PAD_AS': 'dualshock4',
                    'FINEWINE_DS_RUMBLE_EMULATION': 'legacy'}
        for effect in ('resist', 'weapon', 'slope', 'vibrate', 'rumble', 'recoil'):
            for strength in ('', '@1', '@8'):
                choices = dict(controls, FINEWINE_DS_TRIGGER_R2=effect + strength)
                env = display({'dualSense': choices})
                self.assertEqual(env, dict(choices, FINEWINE_FEX_DUALSENSE='1'))
        for invalid in (None, ['wired'], {'FINEWINE_DS_XINPUT': True}, {'FINEWINE_OTHER': '1'},
                        {'FINEWINE_DS_XINPUT': 'pad', 'FINEWINE_DS_PAD_AS': 'dualshock4'},
                        {'FINEWINE_DS_TRIGGER_R2_REPLACE': 'on'}, {'FINEWINE_DS_TRIGGER_R2': 'weapon@9'},
                        {'FINEWINE_DS_TRIGGER_R2': 'weapon@0'}, {'FINEWINE_DS_TRIGGER_L2': 'slope@01'}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                display({'dualSense': invalid})

    def test_unexpected_and_changed_inputs_are_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            dest = Path(temp) / 'runtime'
            dest.mkdir()
            for number in SERIES['REVIEWED']:
                source, = PATCHES.glob(number + '-*.patch')
                path = dest / source.name
                path.write_bytes(source.read_bytes() + b'\n')
                with self.assertRaises(ValueError):
                    SERIES['reviewed'](path)
                path.unlink()
                path.symlink_to(source)
                with self.assertRaises(ValueError):
                    SERIES['reviewed'](path)
                with self.assertRaises(ValueError):
                    SERIES['adapt'](Path(temp) / source.name)


@unittest.skipUnless(sys.platform == 'darwin' and os.getenv('WINE_SRC_DIR'), 'set WINE_SRC_DIR on macOS to test the pinned IOHID translator')
class StagedController(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.work = Path(tmp.name).resolve()
        # No display startup. Only the two staging anchors and a test executable.
        (cls.work/'wsd.m').write_text('    int ls = make_listener(dir, path, sizeof(path));\n')
        (cls.work/'build.sh').write_text('clang "$S/wsd.m" "$S/FineWineMacHost.m"\n')
        subprocess.run(['bash', HERE / 'stage-controllers.sh', cls.work], check=True, timeout=40)
        if not (cls.work / 'dualsense-notices.txt').read_bytes():
            raise ValueError('missing controller attribution')
        if '#ifdef FW_DUALSENSE' not in (cls.work / 'wsd.m').read_text() or '-DFW_DUALSENSE=1' not in (cls.work / 'build.sh').read_text():
            raise ValueError('standalone WSD builds must not reference the optional bridge')
        cls.testexe = cls.work / 'controller'
        subprocess.run(['/usr/bin/clang', '-O2', '-Wall', '-Werror', '-Wno-deprecated-declarations', '-I', cls.work,
                        ROOT / 'tests/runtime/fex-x64-dualsense.c', '-framework', 'CoreFoundation', '-framework', 'IOKit',
                        '-o', cls.testexe], check=True, timeout=40)

    def run_case(self, suite, **values):
        p = subprocess.run([self.testexe,suite], env={'FINEWINE_DS_'+k:v for k,v in values.items()},
                           cwd=self.work,timeout=10,text=True,capture_output=True)
        self.assertEqual(p.returncode,0,p.stderr)
        self.assertIn('PASS synthetic DualSense reports',p.stdout)

    def test_edge_and_xinput_routes(self):
        for mode in ('pad','rumble'):
            with self.subTest(mode=mode):
                self.run_case('translate',BLUETOOTH='wired',EDGE='dualsense',XINPUT=mode)

    def test_ds4_priority_and_only_the_motors_collection(self):
        for mode in ('pad','rumble'):
            with self.subTest(mode=mode):
                self.run_case('translate',BLUETOOTH='wired',EDGE='dualsense',PAD_AS='dualshock4',XINPUT=mode)

    def test_raw_bluetooth_does_not_take_usb_effects(self):
        self.run_case('translate',EDGE='dualsense',PAD_AS='dualshock4',XINPUT='pad')

    def test_independent_trigger_strengths_replacement_release_and_rumble_modes(self):
        for mode in ({},{'RUMBLE_EMULATION':'legacy'}):
            for replace in ({},{'TRIGGER_R2_REPLACE':'on'}):
                with self.subTest(mode=mode, replace=replace):
                    self.run_case('triggers',TRIGGER_R2='weapon@8',TRIGGER_L2='resist',**mode,**replace)


if __name__ == '__main__':
    unittest.main()
