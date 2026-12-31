#!/usr/bin/env python3
"""Private display bundles. Only the windowless, accessory test executable below is run."""

from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import runpy
import select
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/display-identity.py'
MODULE = runpy.run_path(str(SCRIPT))
named_display = MODULE['named_display']
EXE = r'C:\Private Folder\Example Game.exe'


class Names(unittest.TestCase):
    def identity(self, name=None, exe=EXE, state='prefix-one'):
        return MODULE['_identity'](Path(state), dict(programName=name, programIdentity=exe,
                                                   title='private document', argv=['secret']))

    def test_only_a_clean_saved_label_or_exe_stem(self):
        self.assertEqual(self.identity('  演示 · App & Co  ')[0], '演示 · App & Co')
        self.assertEqual(self.identity('Cafe\u0301')[0], 'Café')
        self.assertEqual(self.identity('notepad', None)[0], 'notepad')
        for bad in (None, [], 42, '', '  ', '.', '..', '.hidden', '../path', 'a\\b', 'x:y', '~/file',
                    'foo\0bar', 'a\n', 'a\u202eb', '\ud800', 'x' * 129, '测' * 100, 'FineWine FEX Display',
                    EXE, 'demo.exe secret', '--flag', 'Demo --private=secret', '"demo" /s',
                    'FineWine FEX Display.app', '$(private)', 'start; command'):
            with self.subTest(bad=bad):
                self.assertEqual(self.identity(bad)[0], 'Example Game')
        for bad in (None, 1, [], EXE + ' --pass', 'private document', '/Users/private/demo.exe',
                    r'C:\..\Demo.exe', 'C:\\demo\n.exe', r'C:\file.txt', r'C:\.exe', r'\\server\file.exe'):
            with self.subTest(bad=bad):
                self.assertEqual(self.identity(None, bad)[0], 'FineWine')

    def test_id_is_stable_opaque_and_scoped(self):
        _, first = self.identity('演示')
        self.assertRegex(first, r'^org\.finewine\.fex-darwin\.program\.[0-9a-f]{32}$')
        self.assertEqual(first, self.identity('Renamed', EXE.upper())[1])
        self.assertNotEqual(first, self.identity('演示', r'C:\Other\Example Game.exe')[1])
        self.assertNotEqual(first, self.identity('演示', state='prefix-two')[1])
        self.assertNotEqual(self.identity('One', None)[1], self.identity('Two', None)[1])


# The observer is a separate process. No open(1), activate, finishLaunching,
# windows, permissions, event injection, or modifications to the user's Dock.
PROBE = r'''
#import <Cocoa/Cocoa.h>
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 1) {
            if (![[NSBundle.mainBundle objectForInfoDictionaryKey:@"LSUIElement"] boolValue]) return 2;
            [NSApplication sharedApplication];
            if (NSApp.activationPolicy != NSApplicationActivationPolicyAccessory) return 3;
            alarm(15);
            puts("ready"); fflush(stdout);
            getchar();
            return 0;
        }
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:atoi(argv[1])];
        if (!app || app.activationPolicy != NSApplicationActivationPolicyAccessory) return 4;
        NSArray *record = @[app.localizedName, app.bundleIdentifier, app.bundleURL.path, app.executableURL.path];
        NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:NULL];
        return fwrite(data.bytes, 1, data.length, stdout) == data.length ? 0 : 5;
    }
}
'''


def hashes(app):
    return {path.relative_to(app): hashlib.sha256(path.read_bytes()).digest()
            for path in app.rglob('*') if path.is_file()}


@unittest.skipUnless(sys.platform == 'darwin', 'requires macOS codesign and AppKit')
class Display(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory(prefix='identity-')
        cls.addClassCleanup(folder.cleanup)
        cls.root = Path(folder.name).resolve()
        cls.env = dict(PATH='/usr/bin:/bin', HOME=str(cls.root), TMPDIR=str(cls.root), CFFIXED_USER_HOME=str(cls.root))
        cls.observer = cls.root / 'observer'
        subprocess.run(['/usr/bin/clang', '-fno-modules', '-fobjc-arc', '-x', 'objective-c', '-', '-framework',
                        'Cocoa', '-o', cls.observer], input=PROBE.encode(), cwd=cls.root, env=cls.env, check=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.state = self.work / 'state'
        self.state.mkdir(mode=0o700)
        self.app = self.work / 'Sealed.app/Contents/Resources/FineWine FEX Display.app'
        contents = self.app / 'Contents'
        self.template = contents / 'MacOS/wsd'
        self.template.parent.mkdir(parents=True)
        shutil.copy(self.observer, self.template)
        self.strings = contents / 'Resources/zh-Hans.lproj/Localizable.strings'
        self.strings.parent.mkdir(parents=True)
        self.strings.write_text('"STRING_MENU_WINDOW" = "窗口";\n')
        self.plist = contents / 'Info.plist'
        self.plist.write_bytes(plistlib.dumps(dict(CFBundleIdentifier='org.finewine.fex-darwin.display',
            CFBundleName='FineWine FEX Display', CFBundleDisplayName='FineWine FEX Display',
            CFBundleExecutable='wsd', CFBundlePackageType='APPL', CFBundleVersion='1', LSUIElement=True,
            NSHighResolutionCapable=True, CFBundleDevelopmentRegion='en', CFBundleURLTypes=[])))
        self.sign('--force', '--sign', '-', self.app)
        # build.py may hard-link bin/wsd to the signed template.
        os.link(self.template, self.work / 'bin-wsd')

    def sign(self, *args):
        return subprocess.run(['/usr/bin/codesign', *args], env=self.env, capture_output=True, check=True).stderr

    @contextmanager
    def running(self, executable):
        with subprocess.Popen([executable], cwd=self.work, env=self.env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as proc:
            try:
                self.assertTrue(select.select([proc.stdout], [], [], 8)[0])
                self.assertEqual(proc.stdout.readline(), b'ready\n')
                yield proc.pid
            finally:
                proc.communicate(timeout=5)
        self.assertEqual(proc.returncode, 0)

    def observe(self, pid, exe, label):
        app = exe.parents[2]
        data = subprocess.check_output([self.observer, str(pid)], env=self.env, timeout=5)
        name, identifier, bundle, binary = json.loads(data)
        self.assertEqual((name, Path(bundle), Path(binary)), (label, app, exe))
        self.assertEqual(app.name, label + '.app')
        info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
        self.assertEqual((info['CFBundleName'], info['CFBundleDisplayName']), (label, label))
        self.assertEqual(identifier, info['CFBundleIdentifier'])
        self.assertNotIn('Private Folder', str(info))
        self.assertNotIn('CFBundleURLTypes', info)
        self.assertNotIn('FineWine FEX Display', str(info))
        self.assertEqual((app / self.strings.relative_to(self.app)).read_bytes(), self.strings.read_bytes())
        self.assertFalse(exe.samefile(self.template))
        self.assertEqual(stat.S_IMODE(app.parent.stat().st_mode), 0o700)
        self.sign('--verify', '--strict', f'-R=identifier "{identifier}"', app)
        self.assertIn(b'Signature=adhoc', self.sign('-dvv', app))
        return identifier

    def test_external_cocoa_identity_isolation_and_cleanup(self):
        before = hashes(self.app)
        other = self.work / 'second'
        other.mkdir(mode=0o700)
        saved = dict(programIdentity=EXE, programName='示例 · Test')
        with ExitStack() as stack:
            first = named_display(stack, self.template, self.state, saved)
            second = named_display(stack, self.template, other, saved)
            with self.running(first) as pid, self.running(second) as pid2:
                original = self.observe(pid, first, saved['programName'])
                self.assertNotEqual(original, self.observe(pid2, second, saved['programName']))
            self.assertEqual(before, hashes(self.app))
        self.assertFalse(first.exists() or second.exists())
        with ExitStack() as stack:
            renamed = named_display(stack, self.template, self.state, dict(programIdentity=EXE))
            fallback = named_display(stack, self.template, other, {})
            with self.running(renamed) as pid, self.running(fallback) as pid2:
                self.assertEqual(original, self.observe(pid, renamed, 'Example Game'))
                self.assertNotEqual(original, self.observe(pid2, fallback, 'FineWine'))
        self.assertFalse(list(self.state.iterdir()) or list(other.iterdir()))
        self.assertEqual(before, hashes(self.app))
        self.assertTrue((self.work / 'bin-wsd').samefile(self.template))
        self.sign('--verify', '--strict', self.app)

    def test_reject_redirects_and_unsafe_state(self):
        link = self.work / 'redirect'
        link.symlink_to(self.state, target_is_directory=True)
        with ExitStack() as stack:
            for bad in (link, self.app.parent, self.work, self.template):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    named_display(stack, self.template, bad, {})
            self.state.chmod(0o777)
            with self.assertRaises(ValueError):
                named_display(stack, self.template, self.state, {})
            self.state.chmod(0o700)
            original = self.strings.rename(self.work / 'original')
            self.strings.symlink_to(original)
            with self.assertRaises(ValueError):
                named_display(stack, self.template, self.state, {})
            self.assertFalse(list(self.state.iterdir()))

    def test_redirected_template_and_unsealed_executable_are_refused(self):
        link = self.work / 'link.app'
        link.symlink_to(self.app, target_is_directory=True)
        with ExitStack() as stack:
            with self.assertRaises(ValueError):
                named_display(stack, link / 'Contents/MacOS/wsd', self.state, {})
            with self.template.open('r+b') as f:
                f.seek(4096)
                byte = f.read(1)[0]
                f.seek(4096)
                f.write(bytes([byte ^ 1]))
            with self.assertRaisesRegex(ValueError, 'signature'):
                named_display(stack, self.template, self.state, {})
            self.assertFalse(list(self.state.iterdir()))

    def test_tampered_menu_is_never_signed(self):
        self.strings.write_text('"STRING_MENU_WINDOW" = "changed";\n')
        with ExitStack() as stack, patch.object(subprocess, 'run', wraps=subprocess.run) as run:
            with self.assertRaisesRegex(ValueError, 'signature'):
                named_display(stack, self.template, self.state, {})
            self.assertFalse(any('--sign' in call.args[0] for call in run.call_args_list))
            self.assertFalse(list(self.state.iterdir()))

    def test_failure_is_closed_and_only_removes_this_launch(self):
        saved = self.state / '.display-existing'
        saved.mkdir()
        before = hashes(self.app)
        run = subprocess.run

        def fail_sign(args, **kwargs):
            if '--sign' in args:
                raise subprocess.CalledProcessError(1, args)
            return run(args, **kwargs)

        with ExitStack() as stack, patch.object(subprocess, 'run', side_effect=fail_sign):
            with self.assertRaisesRegex(ValueError, 'signing'):
                named_display(stack, self.template, self.state, {'programIdentity': EXE})
            self.assertEqual(list(self.state.iterdir()), [saved])
        self.assertEqual(before, hashes(self.app))


if __name__ == '__main__':
    unittest.main()
