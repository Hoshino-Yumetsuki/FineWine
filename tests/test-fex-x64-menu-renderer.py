# SPDX-License-Identifier: LGPL-2.1-or-later
"""Stage the native menu renderer without a Wine checkout or a display server."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
STAGE = Path('scripts/fex-x64/stage-menus.sh')
RUNTIME = Path('patches/runtime')


class MenuRendererTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / 'private export'
        self.wsd = self.root / 'wsd'
        self.wsd.mkdir(parents=True)
        (self.wsd / 'wsd.m').touch()
        self.output = self.wsd / 'FineWineMenuRenderer.inc'
        (self.root / STAGE).parent.mkdir(parents=True)
        shutil.copyfile(ROOT / STAGE, self.root / STAGE)
        (self.root / RUNTIME).mkdir(parents=True)
        self.patches = {}
        for number in ('0107', '0112'):
            patch, = (ROOT / RUNTIME).glob(number + '-*.patch')
            self.patches[number] = self.root / RUNTIME / patch.name
            shutil.copyfile(patch, self.patches[number])

    def stage(self, success=True):
        result = subprocess.run(['/bin/bash', self.root / STAGE, self.wsd], cwd=self.root,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertFalse(list(self.wsd.glob('.menus.*')))

    def test_only_shared_renderer(self):
        self.stage()
        source = self.output.read_text()
        self.assertEqual(set(self.wsd.iterdir()), {self.output, self.wsd / 'wsd.m'})
        self.assertIn('struct macdrv_menu_item\n{', source)
        self.assertIn('struct macdrv_menu\n{', source)
        self.assertIn('item.representedObject = represented(d, bar);', source)
        self.assertTrue(source.endswith('[m addItem:item];\n    }\n}\n'))
        self.assertNotRegex(source, r'@interface|@implementation|\bextern\b|\b(retain|release|autorelease)\]|#import "')
        self.stage()
        self.assertEqual(source, self.output.read_text())

    def test_replay_and_drift_fail_before_publication(self):
        self.output.write_bytes(b'previous')
        for number, old, new in (
            ('0107', b'unsigned int icon_height;', b'unsigned long icon_height;'),
            ('0107', b'if (d->flags & MACDRV_MENU_DEFAULT)', b'if (0)'),
            ('0112', b'NSPoint location;', b'NSPoint other;'),
            ('0112', b'unsigned int tpm_flags);', b'unsigned int other);'),
        ):
            with self.subTest(number=number, change=old):
                patch = self.patches[number]
                original = patch.read_bytes()
                self.assertIn(old, original)
                patch.write_bytes(original.replace(old, new))
                self.stage(success=False)
                self.assertEqual(self.output.read_bytes(), b'previous')
                patch.write_bytes(original)

    def test_requires_wsd_and_both_patches(self):
        (self.wsd / 'wsd.m').unlink()
        self.stage(success=False)
        (self.wsd / 'wsd.m').touch()
        self.patches['0112'].unlink()
        self.stage(success=False)
        self.assertFalse(self.output.exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'requires the macOS SDK')
    def test_arc_and_foundation_helpers(self):
        self.stage()
        # Compile the complete renderer, but exercise only Foundation values.
        # No NSApplication, NSMenu, fonts, image creation or window server.
        probe = self.root / 'probe.m'
        probe.write_text(r'''
#include "FineWineMenuRenderer.inc"
#include <assert.h>
int main(void)
{
    @autoreleasepool {
        const UniChar label[] = {'&', 0x0394, '&', '&', 0x03b2, '&'};
        assert([menu_label(label, 6) isEqualToString:@"\u0394&\u03b2"]);
        NSString *key = nil;
        NSEventModifierFlags mods;
        assert(parse_shortcut(@"Control + Shift + F24", &key, &mods));
        assert(mods == (NSEventModifierFlagControl | NSEventModifierFlagShift));
        assert(key.length == 1 && [key characterAtIndex:0] == NSF24FunctionKey);
        assert(parse_shortcut(@"Alt++", &key, &mods));
        assert(mods == NSEventModifierFlagOption && [key isEqualToString:@"+"]);
        assert(!parse_shortcut(@"?+A", &key, &mods));
        struct macdrv_menu_item d = {.source = label, .menu_handle = 1ULL << 40,
                                     .pos = 7, .id = 1ULL << 41, .type = 3};
        assert([represented(&d, NO) pointerValue] == label);
        NSArray *values = @[@(d.menu_handle), @7, @(d.id), @3];
        assert([represented(&d, YES) isEqual:values]);
    }
    return 0;
}
''', encoding='utf-8')
        binary = self.root / 'probe'
        subprocess.run(['/usr/bin/clang', '-mmacosx-version-min=15.0', '-fobjc-arc', '-O2',
                        '-Wall', '-Wextra', '-Werror', '-I', self.wsd, probe, '-framework', 'Cocoa',
                        '-o', binary], cwd=self.root, check=True)
        subprocess.run([binary], cwd=self.root, check=True)


if __name__ == '__main__':
    unittest.main()
