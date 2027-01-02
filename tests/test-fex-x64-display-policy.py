# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests for staging the reviewed native-mode projection. No display APIs."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path('scripts/fex-x64/stage-display-policy.sh')
MODE, = (ROOT / 'patches/runtime').glob('0077-*.patch')


INPUT, = (ROOT / 'patches/runtime').glob('0142-*.patch')
ACTIVATION, = (ROOT / 'patches/runtime').glob('0146-*.patch')


class DisplayPolicy(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.output = self.root / 'stage'
        self.output.mkdir()
        (self.output / 'wsd.m').touch()
        for src in (ROOT / SCRIPT, MODE, ACTIVATION, INPUT, ROOT / 'runtime-extras/mac-host/FineWineGameInput.h',
                    ROOT / 'scripts/fex-x64/finewine-gamma.h', ROOT / 'runtime-extras/mac-host/FineWineDisplayPolicy.h'):
            dest = self.root / src.relative_to(ROOT)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dest)
        self.patch = self.root / MODE.relative_to(ROOT)

    def stage(self, expected):
        result = subprocess.run(['/bin/bash', self.root / SCRIPT, self.output], capture_output=True, timeout=10)
        self.assertEqual(result.returncode == 0, expected, result.stderr)

    def test_projection_preserves_app_only_switch_and_repeatable_staging(self):
        self.stage(True)
        before = {p.name: p.read_bytes() for p in self.output.iterdir()}
        projected = before['FineWineDisplayModes.inc']
        self.assertIn(b'CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly)', projected)
        self.assertNotIn(b'kCGConfigureForSession', projected)
        self.assertIn(b'finewine_release_native_mode(', projected)
        self.assertNotIn(b'autorelease]', projected)
        self.stage(True)
        self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()}, before)

    def test_one_shot_activation_projection_and_pin(self):
        self.stage(True)
        before = {p.name: p.read_bytes() for p in self.output.iterdir()}
        helper = before['FineWineActivation.inc']
        self.assertIn(b'getenv("FINEWINE_FORCE_ACTIVATION")', helper)
        self.assertEqual(helper.count(b'activateIgnoringOtherApps:YES'), 1)
        self.assertNotIn(b'NSWorkspace', helper)
        self.assertNotIn(b'finewine_ever_active', helper)
        source = self.root / ACTIVATION.relative_to(ROOT)
        source.write_bytes(source.read_bytes() + b'\n')
        self.stage(False)
        source.unlink()
        source.symlink_to(ACTIVATION)
        self.stage(False)
        self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()}, before)

    def test_input_source_policy_is_pinned_and_not_in_the_guest_temp_directory(self):
        self.stage(True)
        before = {p.name: p.read_bytes() for p in self.output.iterdir()}
        helper = before['FineWineGameInput.inc']
        self.assertIn(b'TISCopyCurrentASCIICapableKeyboardLayoutInputSource()', helper)
        self.assertNotIn(b'NSTemporaryDirectory', helper)
        self.assertNotIn(b'WineApplicationController', helper)
        source = self.root / INPUT.relative_to(ROOT)
        source.write_bytes(source.read_bytes() + b'\n')
        self.stage(False)
        source.unlink()
        source.symlink_to(INPUT)
        self.stage(False)
        self.assertEqual({p.name: p.read_bytes() for p in self.output.iterdir()}, before)

    def test_source_drift_or_alias_never_replaces_output(self):
        self.stage(True)
        actual = self.output / 'FineWineDisplayModes.inc'
        initial = actual.read_bytes()
        self.patch.write_text(self.patch.read_text().replace('kCGConfigureForAppOnly', 'kCGConfigureForSession'))
        self.stage(False)
        self.assertEqual(actual.read_bytes(), initial)
        self.patch.unlink()
        self.patch.symlink_to(MODE)
        self.stage(False)
        self.assertEqual(actual.read_bytes(), initial)


if __name__ == '__main__':
    unittest.main()
