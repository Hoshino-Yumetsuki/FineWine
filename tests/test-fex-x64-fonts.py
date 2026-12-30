#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Export and decode a build-time .reg file. No Wine, prefix or installed fonts needed."""

import csv
from pathlib import Path
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
EXPORT = REPO / 'scripts/fex-x64/export-fonts.sh'
KEY = r'Software\Wine\Fonts\Replacements'


def wine_inf():
    patch, = (REPO / 'patches/runtime').glob('0029-*.patch')
    lines = (line[1:] for line in patch.read_text(encoding='utf-8').splitlines()
             if line.startswith(f'+HKCU,{KEY},'))
    return {name: fonts for _, _, name, kind, *fonts in csv.reader(lines) if kind == '0x10000'}


@unittest.skipUnless(Path('/usr/bin/swiftc').is_file(), 'requires the Swift compiler')
class FontExportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.work = Path(tmp.name)
        cls.output = cls.work / '字体 replacements.reg'
        subprocess.run([EXPORT, cls.output.name], cwd=cls.work, check=True, timeout=120)
        cls.data = cls.output.read_bytes()

    def replacements(self):
        self.assertTrue(self.data.startswith(b'\xff\xfe'))
        lines = self.data[2:].decode('utf-16-le').split('\r\n')
        self.assertEqual(lines[:3], ['Windows Registry Editor Version 5.00', '', f'[HKEY_CURRENT_USER\\{KEY}]'])
        self.assertEqual(lines[-1], '')
        result = {}
        for line in lines[3:-1]:
            self.assertRegex(line, r'^"[^"\r\n]+"=hex\(7\):[0-9a-f]{2}(?:,[0-9a-f]{2})+$')
            name, hex_bytes = line[1:].split('"=hex(7):')
            values = bytes.fromhex(hex_bytes.replace(',', '')).decode('utf-16-le').split('\0')
            self.assertEqual(values[-2:], ['', ''], name)
            self.assertTrue(values[:-2] and all(values[:-2]), name)
            self.assertNotIn(name, result)
            result[name] = values[:-2]
        return result

    def test_english_and_localized_replacements(self):
        fonts = self.replacements()
        expected = wine_inf()
        self.assertTrue(expected)
        self.assertEqual({name: fonts[name] for name in expected}, expected)
        aliases = {
            'MS Gothic': ['ＭＳ ゴシック', 'ＭＳ Ｐゴシック', 'メイリオ', '游ゴシック'],
            'MS Mincho': ['ＭＳ 明朝', 'ＭＳ Ｐ明朝', '游明朝'],
            'Microsoft YaHei': ['微软雅黑', '黑体', '等线'],
            'SimSun': ['宋体', '新宋体'],
            'KaiTi': ['楷体', '仿宋'],
            'Microsoft JhengHei': ['微軟正黑體'],
            'PMingLiU': ['新細明體', '細明體'],
            'DFKai-SB': ['標楷體'],
            'Malgun Gothic': ['맑은 고딕', '굴림', '굴림체', '돋움', '돋움체'],
            'Batang': ['바탕', '바탕체', '궁서', '궁서체'],
        }
        localized = {local: expected[english] for english, names in aliases.items() for local in names}
        self.assertEqual({name: values for name, values in fonts.items() if not name.isascii()}, localized)

    def test_directwrite_aliases_and_segoe_fallbacks(self):
        fonts = self.replacements()
        expected = wine_inf()
        for region, source in [('JP', 'Yu Gothic UI'), ('SC', 'Microsoft YaHei'),
                               ('TC', 'Microsoft JhengHei'), ('KR', 'Malgun Gothic')]:
            expected['Noto Sans CJK ' + region] = expected[source]
        expected['Segoe UI'] = ['Arial']
        expected['Segoe UI Symbol'] = ['Arial Unicode MS']
        self.assertEqual({name: values for name, values in fonts.items() if name.isascii()}, expected)

    def test_requires_one_new_output_path(self):
        link = self.work / 'alias.reg'
        link.symlink_to(self.output)
        for args in ([], [self.output], [link], ['one.reg', 'two.reg']):
            with self.subTest(args=args):
                result = subprocess.run([EXPORT, *args], cwd=self.work, capture_output=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.output.read_bytes(), self.data)
        self.assertTrue(link.is_symlink())
        self.assertEqual(set(self.work.iterdir()), {self.output, link})


if __name__ == '__main__':
    unittest.main()
