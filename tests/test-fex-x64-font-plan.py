# SPDX-License-Identifier: LGPL-2.1-or-later
"""No FEX process or real system fonts needed."""
from pathlib import Path
import runpy
import tempfile
import unittest


plan = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/fex-x64/run-fex'))['prepare_fonts']


class FontPlan(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.fonts = self.root / 'system'
        self.windows = self.root / 'prefix/drive_c/windows/Fonts'
        self.aliases = self.root / 'aliases.reg'
        self.aliases.write_bytes('Windows Registry Editor Version 5.00\r\n'.encode('utf-16'))
        (self.fonts / 'Supplemental').mkdir(parents=True)
        self.windows.mkdir(parents=True)
        self.font = self.fonts / 'Supplemental/Arial Unicode.ttf'
        self.font.touch(mode=0o644)

    def request(self, tag='request'):
        out = self.root / tag
        out.mkdir()
        plan(self.root, out, self.aliases, self.fonts)
        return out

    def test_idempotent_and_self_repair(self):
        initial = self.request()
        self.assertIn('Arial Unicode.ttf', (initial / 'fonts.reg').read_bytes().decode('utf-16'))
        self.assertEqual((initial / 'fonts.list').read_text(), str(self.font) + '\n')
        (self.root / 'prefix/.finewine-fonts').write_bytes((initial / 'font-id').read_bytes())
        link = self.windows / self.font.name
        link.symlink_to(self.font)
        self.assertEqual(list(self.request('same').iterdir()), [])
        link.unlink()
        self.assertTrue((self.request('repair') / 'fonts.reg').is_file())

    def test_regular_public_fonts_only(self):
        (self.fonts / 'STHeiti Link.ttc').symlink_to(self.aliases)
        (self.fonts / 'STHeiti Broken.ttc').symlink_to(self.root / 'not-present')
        (self.fonts / 'STHeiti "bad".ttc').touch()
        (self.fonts / 'STHeiti\nline.ttc').touch()
        (self.fonts / 'STHeiti Writable.ttc').touch()
        (self.fonts / 'STHeiti Writable.ttc').chmod(0o666)
        (self.fonts / 'STHeiti Local.ttc').touch()
        local = self.windows / 'STHeiti Local.ttc'
        local.write_bytes(b'local')
        self.assertEqual((self.request() / 'fonts.list').read_text(), str(self.font) + '\n')
        self.assertEqual(local.read_bytes(), b'local')

    def test_reject_redirected_font_directory(self):
        self.windows.rmdir()
        self.windows.symlink_to(self.fonts)
        with self.assertRaises(ValueError):
            self.request()


if __name__ == '__main__':
    unittest.main()
