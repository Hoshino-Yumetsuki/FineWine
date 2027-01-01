#!/usr/bin/env python3
"""Private display bundles. Only signed test helpers run; GameCategory uses Foundation alone."""

from contextlib import ExitStack, contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import select
import shutil
import stat
import struct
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


@unittest.skipUnless(sys.platform == 'darwin', 'requires macOS codesign')
class SignedTemplate(unittest.TestCase):
    @classmethod
    def source(cls):
        return PROBE, 'Cocoa'

    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory(prefix='identity-')
        cls.addClassCleanup(folder.cleanup)
        cls.root = Path(folder.name).resolve()
        cls.env = dict(PATH='/usr/bin:/bin', HOME=str(cls.root), TMPDIR=str(cls.root), CFFIXED_USER_HOME=str(cls.root))
        cls.observer = cls.root / 'observer'
        source, framework = cls.source()
        subprocess.run(['/usr/bin/clang', '-fno-modules', '-fobjc-arc', '-x', 'objective-c', '-', '-framework',
                        framework, '-o', cls.observer], input=source.encode(), cwd=cls.root, env=cls.env, check=True)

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


class Display(SignedTemplate):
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


def importing(dll, *, delay=False):
    # A static input for the import reader, never run. Keep the name in a
    # different section from the descriptor, as in a real linker's output.
    image = bytearray(0x600)
    image[:2] = b'MZ'
    struct.pack_into('<I', image, 60, 128)
    struct.pack_into('<4sHH12xHH', image, 128, b'PE\0\0', 0x8664, 2, 240, 0x22)
    opt = 152
    struct.pack_into('<H', image, opt, 0x20b)
    struct.pack_into('<I', image, opt + 108, 16)
    struct.pack_into('<II', image, opt + 112 + (13 if delay else 1) * 8, 0x1000, 64)
    struct.pack_into('<8sIIII', image, opt + 240, b'.rdata', 512, 0x1000, 512, 0x200)
    struct.pack_into('<8sIIII', image, opt + 280, b'.idata', 512, 0x3000, 512, 0x400)
    struct.pack_into('<II' if delay else '<I8xI', image, 0x200, 1, 0x3000)
    image[0x400:0x400 + len(dll)] = dll
    return image


class RenderingImports(unittest.TestCase):
    def test_detection_matches_the_core_renderer_list(self):
        source = SCRIPT.parents[2] / 'finewine-app/Sources/FineWineCore/WindowsFormats/PEImports.swift'
        names = source.read_text().split('static let renderingDLLs:', 1)[1].split('= [', 1)[1].split(']', 1)[0]
        self.assertEqual(MODULE['_RENDERING'], {name.encode() for name in re.findall(r'"([^"]+\.dll)"', names)})

    def test_regular_delay_and_non_imports(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / 'input.exe'
            for image, expected in [(importing(b'D3D11.DLL'), True), (importing(b'DxGi.dll', delay=True), True),
                                    (importing(b'USER32.dll') + b'd3d11.dll\0', False),
                                    (importing(b'not-d3d12.dll'), False), (b'not a PE', False),
                                    (importing(b'd3d12.dll')[:0x408], False)]:
                exe.write_bytes(image)
                with exe.open('rb') as f:
                    self.assertIs(MODULE['_renders'](f.fileno()), expected)

    def test_no_guest_redirects_or_special_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            other = root / 'outside'
            other.mkdir()
            exe = other / 'file.exe'
            exe.write_bytes(importing(b'd3d11.dll'))
            (root / 'link').symlink_to(other)
            (root / 'file.exe').symlink_to(exe)
            os.mkfifo(root / 'fifo.exe')
            for parts in (['link', 'file.exe'], ['file.exe'], ['fifo.exe']):
                self.assertFalse(MODULE['_imports_rendering'](root, parts))


class GameCategory(SignedTemplate):
    # Exercise the actual 0024 receipt writer in a temporary signed bundle.
    # Foundation only: no WSD, AppKit, windows or system Game Mode changes.
    @classmethod
    def source(cls):
        patch_file = SCRIPT.parents[2] / 'patches/fex-darwin/host/0024-game-presentation.patch'
        code = '\n'.join(line[1:] for line in patch_file.read_text().splitlines() if line.startswith('+'))
        start = code.index('static void fw_note_d3d_presentation(')
        helper = code[start:code.index('\n}', start) + 2]
        return r"""
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
""" + helper + r"""
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc > 1) fw_note_d3d_presentation();
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        NSData *data = [NSJSONSerialization dataWithJSONObject:info options:0 error:NULL];
        return fwrite(data.bytes, 1, data.length, stdout) == data.length ? 0 : 1;
    }
}
""", 'Foundation'

    def setUp(self):
        super().setUp()
        self.options = dict(programName='Named Game', programIdentity=EXE, gameMode=True,
                            gameCandidate=True, probe=False, graphics=True)
        self.exe = self.state / 'home/prefix/drive_c/Private Folder/Example Game.exe'
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(importing(b'D3D11.DLL'))
        self.game = dict(LSApplicationCategoryType='public.app-category.games',
                         GCSupportsGameMode=True, LSSupportsGameMode=True)
        # A stale category from the template must never imply eligibility.
        info = plistlib.loads(self.plist.read_bytes())
        info.update(self.game, FineWineObserveD3D=True)
        self.plist.write_bytes(plistlib.dumps(info))
        self.icon = self.app / 'Contents/Resources/AppIcon.icns'
        self.icon.write_bytes(b'icns\0\0\0\x08')
        self.sign('--force', '--sign', '-', self.app)

    def launch(self, options, *, presented=False, input_file=None):
        with ExitStack() as stack:
            path = named_display(stack, self.template, self.state, options, input_file=input_file)
            output = subprocess.check_output([path, *(['present'] if presented else [])], cwd=self.work,
                                             env=self.env, timeout=5)
            plist = json.loads(output)
            self.sign('--verify', '--strict', path.parents[2])
            self.assertEqual(plist['CFBundleIconFile'], 'AppIcon')
            self.assertEqual((path.parents[1] / 'Resources/AppIcon.icns').read_bytes(), self.icon.read_bytes())
            self.assertNotIn('Private Folder', str(plist))
            return plist

    def test_only_eligible_game_changes_category_not_identity_or_icon(self):
        original = hashes(self.app)
        loader = (SCRIPT.parents[2] / 'scripts/lib/make-game-loader.sh').read_text()
        arm = plistlib.loads(loader[loader.index('<?xml'):loader.index('</plist>') + len('</plist>')].encode())
        self.assertEqual({key: arm[key] for key in self.game}, self.game)
        game = self.launch(self.options)
        self.assertEqual({key: game[key] for key in self.game}, self.game)
        self.assertNotIn('FineWineObserveD3D', game)
        plain = self.launch(dict(self.options, gameMode=False), presented=True)
        self.assertTrue(self.game.keys().isdisjoint(plain))
        self.assertNotIn('FineWineObserveD3D', plain)
        self.assertEqual(plain['CFBundleIdentifier'], game['CFBundleIdentifier'])
        self.assertEqual(game['CFBundleName'], 'Named Game')
        self.assertFalse(list(self.state.glob('.game-*')))
        self.assertEqual(hashes(self.app), original)

    def test_no_category_for_legacy_plan_tool_command_probe_or_untyped_input(self):
        for changes in [dict(gameMode=None), dict(gameMode=1), dict(gameMode='true'), dict(gameCandidate=False),
                        dict(gameCandidate=1), dict(graphics=False), dict(probe=True), dict(programIdentity=None),
                        dict(programIdentity=r'C:\Windows\system32\notepad.exe'), dict(programIdentity=r'C:\..\foo.exe')]:
            options = dict(self.options, **changes)
            self.assertEqual(MODULE['_game'](self.state, 'example.id', options, None), (False, None), changes)
        legacy = self.launch(dict(programIdentity=EXE))
        self.assertTrue(self.game.keys().isdisjoint(legacy))
        self.assertNotIn('FineWineObserveD3D', legacy)

    def test_only_a_receipt_learns_the_next_launch_of_the_same_executable(self):
        self.exe.write_bytes(importing(b'USER32.dll'))
        cold = self.launch(self.options)
        self.assertTrue(self.game.keys().isdisjoint(cold))
        self.assertTrue(cold['FineWineObserveD3D'])
        self.assertFalse(list(self.state.glob('.game-*')))
        observed = self.launch(self.options, presented=True)
        self.assertTrue(self.game.keys().isdisjoint(observed))
        marker, = self.state.glob('.game-*.rendered')
        self.assertTrue(MODULE['_marked'](marker))
        warm = self.launch(dict(self.options, programName='Renamed'))
        self.assertEqual({key: warm[key] for key in self.game}, self.game)
        self.assertEqual(warm['CFBundleIdentifier'], cold['CFBundleIdentifier'])
        self.assertTrue(self.game.keys().isdisjoint(self.launch(dict(self.options, gameMode=False))))
        self.assertTrue(self.game.keys().isdisjoint(self.launch(dict(self.options, programIdentity=r'C:\Other\Game.exe'))))
        target = marker.rename(self.work / 'untrusted')
        marker.symlink_to(target)
        self.assertTrue(self.game.keys().isdisjoint(self.launch(self.options, presented=True)))
        self.assertTrue(marker.is_symlink())
        self.assertEqual(target.read_bytes(), b'')

    def test_run_file_only_uses_the_staged_image_and_never_learns_by_label(self):
        source = self.state / 'request-temporary/input.exe'
        source.parent.mkdir()
        options = dict(self.options, programIdentity=None)
        source.write_bytes(importing(b'd3d12.dll', delay=True))
        game = self.launch(options, input_file=source)
        self.assertEqual({key: game[key] for key in self.game}, self.game)
        source.write_bytes(importing(b'USER32.dll'))
        plain = self.launch(options, input_file=source, presented=True)
        self.assertTrue(self.game.keys().isdisjoint(plain))
        self.assertNotIn('FineWineObserveD3D', plain)
        self.assertFalse(list(self.state.glob('.game-*')))


if __name__ == '__main__':
    unittest.main()
