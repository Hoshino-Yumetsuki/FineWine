#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline WSD menu tests. Set WINE_SRC_DIR to also check an exported Wine tree."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
TOOL = SCRIPTS / 'menu-resources.py'
MENUS = runpy.run_path(str(TOOL))
generate = MENUS['generate']
KEYS = ('STRING_MENU_ITEM_HIDE_APPNAME', 'STRING_MENU_ITEM_HIDE_OTHERS', 'STRING_MENU_ITEM_SHOW_ALL',
        'STRING_MENU_ITEM_QUIT_APPNAME', 'STRING_MENU_WINDOW', 'STRING_MENU_ITEM_MINIMIZE',
        'STRING_MENU_ITEM_ZOOM', 'STRING_MENU_ITEM_BRING_ALL_TO_FRONT')


def read_table(resources, tag):
    path = resources / (tag + '.lproj') / 'Localizable.strings'
    if sys.platform == 'darwin':
        data = subprocess.check_output(['/usr/bin/plutil', '-convert', 'json', '-o', '-', path])
        return json.loads(data)
    return {json.loads(k): json.loads(v) for k, v in
            (line[:-1].split(' = ', 1) for line in path.read_text(encoding='utf-8').splitlines())}


class MenuResources(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve()
        self.source = self.work / 'Wine export'
        self.rc = self.source / 'dlls/winemac.drv/winemac.rc'
        self.rc.parent.mkdir(parents=True)
        self.po = self.source / 'po'
        self.po.mkdir()
        self.out = self.work / 'new stage/Contents/Resources'
        self.original = {k: f'rc-{i}' + (' %@' if k.endswith('_APPNAME') else '') for i, k in enumerate(KEYS)}
        rows = [f'    {k} "{v}"' for k, v in self.original.items()]
        self.rc.write_text('STRINGTABLE\n{\n' + '\n'.join(rows) + '\n    STRING_MENU_UNUSED "unused"\n}\n')

    def catalog(self, language, entries):
        (self.po / (language + '.po')).write_text('\n\n'.join(entries) + '\n', encoding='utf-8')

    def entry(self, key, value):
        return f'msgid {json.dumps(self.original[key])}\nmsgstr {json.dumps(value, ensure_ascii=False)}'

    def test_cocoa_tags_and_cli(self):
        pairs = {'zh_CN': 'zh-Hans', 'zh_TW': 'zh-Hant', 'pt_BR': 'pt-BR', 'pt_PT': 'pt-PT',
                 'sr_RS@latin': 'sr-Latn-RS', 'sr_RS@cyrillic': 'sr-Cyrl-RS', 'nb_NO': 'nb-NO',
                 'en_US': 'en-US', 'en': 'en', 'ja': 'ja'}
        for stem in pairs:
            self.catalog(stem, [self.entry(KEYS[4], stem)])
        subprocess.run([sys.executable, '-IB', TOOL, '--source', self.source, '--output', self.out],
                       check=True, capture_output=True)
        self.assertEqual({f.name for f in self.out.iterdir()}, {tag + '.lproj' for tag in pairs.values()})
        for stem, tag in pairs.items():
            self.assertEqual(read_table(self.out, tag), {**self.original, KEYS[4]: stem})

    def test_po_fallback_context_multiline_and_escaping(self):
        self.catalog('fr', ['#, fuzzy, c-format\n' + self.entry(KEYS[0], 'fuzzy %@'),
                            'msgctxt "other"\n' + self.entry(KEYS[1], 'different context'),
                            self.entry(KEYS[2], ''), '#~ msgid "rc-4"\n#~ msgstr "obsolete"',
                            'msgid ""\n"rc-"\n"3 %@"\nmsgstr ""\n"%@ "\n"αβ"',
                            self.entry(KEYS[5], '☀ "test" \\ trail;'),
                            'msgid "rc-6"\nmsgid_plural "more"\nmsgstr[0] "other"'])
        self.catalog('it', ['#, fuzzy\n' + self.entry(KEYS[4], 'guess'), self.entry(KEYS[6], '')])
        self.assertEqual(generate(self.source, self.out), ['en', 'fr'])
        self.assertEqual(read_table(self.out, 'en'), self.original)
        self.assertEqual(read_table(self.out, 'fr'),
                         {**self.original, KEYS[3]: '%@ αβ', KEYS[5]: '☀ "test" \\ trail;'})

    def test_invalid_format_never_reaches_cocoa(self):
        for i, bad in enumerate(('%s', '%n', '%1$@', '%@ %@', '%%@', '%@%', 'absent', '%@\n', '%@\0')):
            self.catalog('de', [self.entry(KEYS[0], bad), self.entry(KEYS[3], bad),
                                self.entry(KEYS[4], '%@'), self.entry(KEYS[6], 'ok')])
            out = self.work / f'test-{i}'
            generate(self.source, out)
            self.assertEqual(read_table(out, 'de'), {**self.original, KEYS[6]: 'ok'}, repr(bad))

    def test_bad_source_or_duplicate_fails_before_publication(self):
        self.catalog('fr', [self.entry(KEYS[5], 'test')])
        rc = self.rc.read_text()
        for bad in (rc.replace('rc-0 %@', '%d'), rc.replace(KEYS[4], 'REMOVED'), rc + rc):
            self.rc.write_text(bad)
            with self.assertRaises(ValueError):
                generate(self.source, self.out)
            self.assertFalse(self.out.exists())
        self.rc.write_text(rc)
        self.catalog('fr', [self.entry(KEYS[5], 'first'), self.entry(KEYS[5], 'second')])
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            generate(self.source, self.out)
        self.assertFalse(self.out.exists())

    def test_file_panel_uses_translated_catalog_and_safe_fallbacks(self):
        panel = self.source / 'dlls/wineobelisk.drv/finewine-file.h'
        panel.parent.mkdir()
        panel.touch()
        self.catalog('ja', ['msgid "Open"\nmsgstr "開く"', 'msgid "Cancel"\nmsgstr "%s"'])
        self.assertEqual(generate(self.source, self.out), ['en', 'ja'])
        table = read_table(self.out, 'ja')
        self.assertEqual(table['FW_FILE_OPEN'], '開く')
        self.assertEqual(table['FW_FILE_CANCEL'], MENUS['FILE_MESSAGES']['FW_FILE_CANCEL'])
        header = (SCRIPTS.parents[1] / 'runtime-extras/mac-host/FineWineFiles.h').read_text()
        self.assertEqual(set(re.findall(r'@"(FW_FILE_[A-Z_]+)"', header)), set(MENUS['FILE_MESSAGES']))

    def test_picker_and_file_cancel_share_the_same_wine_translation(self):
        driver = self.source / 'dlls/wineobelisk.drv'
        driver.mkdir()
        (driver / 'finewine-file.h').touch()
        (driver / 'finewine-picker.h').touch()
        self.catalog('de', ['msgid "OK"\nmsgstr "Bestätigen"', 'msgid "Cancel"\nmsgstr "Abbrechen"'])
        self.catalog('es', ['msgid "OK"\nmsgstr "%@"', '#, fuzzy\nmsgid "Cancel"\nmsgstr "Test"'])
        self.assertEqual(generate(self.source, self.out), ['de', 'en'])
        table = read_table(self.out, 'de')
        self.assertEqual(table['FW_PICKER_OK'], 'Bestätigen')
        self.assertEqual(table['FW_PICKER_CANCEL'], 'Abbrechen')
        self.assertEqual(table['FW_PICKER_CANCEL'], table['FW_FILE_CANCEL'])

    def test_new_output_only(self):
        self.catalog('es', [self.entry(KEYS[6], 'test')])
        self.out.parent.mkdir(parents=True)
        (self.out.parent / '_CodeSignature').mkdir()
        existing = self.work / 'existing'
        existing.mkdir()
        link = self.work / 'broken'
        link.symlink_to(self.work / 'missing')
        for dest in (self.out, existing, link, self.source / 'resources'):
            with self.subTest(dest=dest), self.assertRaises(ValueError):
                generate(self.source, dest)
        self.assertFalse(self.out.exists())
        self.assertFalse(list(existing.iterdir()))
        self.assertTrue(link.is_symlink())

    def test_packaging_before_signing(self):
        self.catalog('de', [self.entry(KEYS[4], 'from-export')])
        output = self.work / 'runtime'
        (output / 'probes').mkdir(parents=True)
        for probe in ('fex-x64-echo.exe', 'fex-x64-cjk.exe'):
            (output / 'probes' / probe).touch()
        (output / 'bin').mkdir()
        (output / 'bin/wsd').touch()
        (output / 'bin/FineWineRunnerPlan').write_bytes(b'plan')
        # A production finish seals every settings consumer. Keep this fixture
        # independent of the installed Wine, input driver and launch stub.
        runner = runpy.run_path(str(SCRIPTS / 'runner.py'))
        for feature, consumers in runner['SETTINGS_CONSUMERS'].items():
            if feature == 'fex.pipeline-archive.v1':
                continue
            for relative in consumers:
                path = output / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(relative.encode())
        for relative in runner['INSTALLER_CONSUMERS']:
            path = output / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(relative.encode())
        for paths in runner['NATIVE_UI'].values():
            for relative in paths:
                path = output / runner['WINE_LIB'] / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(relative.encode())
        finish = runpy.run_path(str(SCRIPTS / 'build.py'))['finish']
        signed = []

        def intercept(*cmd):
            if cmd[0] == '/usr/bin/codesign':
                contents = cmd[-1] / 'Contents'
                info = plistlib.loads((contents / 'Info.plist').read_bytes())
                self.assertEqual(info['CFBundleDevelopmentRegion'], 'en')
                self.assertEqual(read_table(contents / 'Resources', 'de')[KEYS[4]], 'from-export')
                if cmd[1] == '-s':
                    (contents / 'MacOS/wsd').write_bytes(b'sealed display')
                signed.append(cmd[1])

        # No real codesigning, runtime invocation, Wine or display server.
        with patch.dict(finish.__globals__, run=intercept):
            finish(output, self.work / 'target', False, self.source, neptune={})
        backend = json.loads((output / 'backend.json').read_text())
        self.assertEqual(backend['fullscreen'], hashlib.sha256(b'sealed display').hexdigest())
        self.assertEqual((output / 'bin/wsd').read_bytes(), b'sealed display')
        self.assertEqual(signed, ['-s', '--verify'])

    @unittest.skipUnless(os.environ.get('WINE_SRC_DIR'), 'set WINE_SRC_DIR to check a real Wine export')
    def test_wine_export(self):
        source = Path(os.environ['WINE_SRC_DIR'])
        tags = generate(source, self.out)
        self.assertTrue({'en', 'zh-Hans', 'zh-Hant', 'ja', 'ko', 'pt-BR', 'pt-PT'} <= set(tags))
        for tag in tags:
            table = read_table(self.out, tag)
            expected = set(KEYS)
            if (source / 'dlls/wineobelisk.drv/finewine-file.h').is_file():
                expected.update(MENUS['FILE_MESSAGES'])
            if (source / 'dlls/wineobelisk.drv/finewine-picker.h').is_file():
                expected.update(MENUS['PICKER_MESSAGES'])
            self.assertEqual(set(table), expected)
            for key, text in table.items():
                self.assertTrue(text.strip())
                self.assertEqual(re.findall(r'%.?', text), ['%@'] if key.endswith('_APPNAME') else [])
        self.assertNotEqual(read_table(self.out, 'zh-Hans'), read_table(self.out, 'zh-Hant'))


if __name__ == '__main__':
    unittest.main()
