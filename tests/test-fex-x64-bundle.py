#!/usr/bin/env python3
"""Exercise temporary copies of both app build entry points. Never build Swift or start Wine/FEX."""

import json
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
FEX = REPO / 'scripts/fex-x64'
IMAGES = runpy.run_path(str(REPO / 'tests/test-fex-x64-images.py'))
RUNNER = 'fex-darwin-x64'
APP_ID = 'io.github.stoicswe.FineWine'
HANDLERS = ('CFBundleURLTypes', 'CFBundleDocumentTypes', 'UTExportedTypeDeclarations', 'UTImportedTypeDeclarations')


def script(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('#!/bin/sh\nset -eu\n' + body + '\n')
    path.chmod(0o755)


class BundleTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fex bundle ')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.tools = self.root / 'tools'
        self.here = self.root / 'finewine-app'
        self.build = self.here / 'scripts/build-app.sh'
        self.build.parent.mkdir(parents=True)
        shutil.copy(REPO / 'finewine-app/scripts/build-app.sh', self.build)
        self.wrapper = self.root / 'scripts/build-finewine.sh'
        self.wrapper.parent.mkdir()
        shutil.copy(REPO / 'scripts/build-finewine.sh', self.wrapper)
        script(self.tools / 'xcodebuild', 'test "$1" = -version')
        verifier = self.root / 'scripts/fex-x64/verify-images.py'
        verifier.parent.mkdir(parents=True)
        shutil.copy(FEX / verifier.name, verifier)
        script(self.root / 'scripts/lib/stamp-sdk-version.sh', ':')
        script(self.tools / 'swift', 'echo "$*" >> "$HOME/swift.log"; echo "$HOME/tools"')
        script(self.tools / 'FineWine', 'exit 99')
        script(self.tools / 'codesign', 'echo "$*" >> "$HOME/sign.log"; test -z "${FAIL_SIGNATURE:-}"')
        script(self.tools / 'lipo', 'test "$1" = -verify_arch && test "$2" = arm64 && test -x "$3"')
        script(self.tools / 'uname', 'echo "Darwin arm64"')
        if sys.platform != 'darwin':
            script(self.tools / 'ditto', 'cp -a "$1" "$2"')
            script(self.tools / 'plutil', ':')
        self.arm = self.root / 'build/finewine-runtime'
        for tool in ('wine', 'wineserver', 'cabextract'):
            script(self.arm / 'bin' / tool, 'exit 99')
        (self.arm / 'runtime.json').write_text(json.dumps(dict(id='test-arm', architecture='arm64')))
        self.out = self.root / 'new output'
        self.default = self.here / 'build/FineWine.app'
        self.default.mkdir(parents=True)
        self.sentinel = self.default / 'existing'
        self.sentinel.write_text('keep this app')

        # Use the real checker, runner hello and the same small PE/ELF/Mach-O
        # fixtures as the image tests. No installed or downloaded runtime needed.
        images = IMAGES['LayoutTests']()
        self.addCleanup(images.doCleanups)
        images.setUp()
        images.graphics()
        images.voile_aliases()
        self.fex = images.root.resolve()
        for tool in ('runner.py', 'verify-images.py'):
            shutil.copy(FEX / tool, self.fex / tool)
        for tool in ('run-fex', 'probes/wine-session.sh', 'sysroot/usr/bin/dash'):
            script(self.fex / tool, 'exit 99')
        (self.fex / 'sysroot/bin').symlink_to('usr/bin')
        (self.fex / 'sysroot/usr/bin/sh').symlink_to('dash')
        self.display = self.fex / 'FineWine FEX Display.app'
        self.wsd = self.display / 'Contents/MacOS/wsd'
        self.wsd.parent.mkdir(parents=True)
        shutil.copy(self.fex / 'bin/wsd', self.wsd)
        self.manifest = self.fex / 'runtime.json'
        self.manifest.write_text(json.dumps(dict(formatVersion=3, kind='runner', id=RUNNER, name='FEX',
             version='1', root=str(self.fex), runner='runner.py', runnerProtocol=1), indent=2) + '\n')
        self.env = dict(PATH=f'{self.tools}:{os.environ["PATH"]}', HOME=str(self.root), TMPDIR=str(self.root),
                        SKIP_TESTS='1', FINEWINE_COMMIT='test', FEX_RUNTIME_DIR=str(self.fex),
                        FINEWINE_BUILD_OUT=str(self.out))

    def invoke(self, *, success=False, target=None, **options):
        env = {k: str(v) for k, v in {**self.env, **options}.items() if v is not None}
        command = [self.build] if target is None else [self.wrapper, target]
        result = subprocess.run(['/bin/bash', *command], cwd=self.root, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        if 'FINEWINE_BUILD_OUT' in env or 'FEX_RUNTIME_DIR' in env:
            self.assertEqual(self.sentinel.read_text(), 'keep this app')
        return result.stdout

    def test_default_remains_arm_only(self):
        self.invoke(success=True, FEX_RUNTIME_DIR=None, FINEWINE_BUILD_OUT=None)
        resources = self.default / 'Contents/Resources'
        self.assertTrue((resources / 'Runtime/bin/wine').is_file())
        self.assertFalse((resources / 'Runners').exists())
        info = plistlib.loads((self.default / 'Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], APP_ID)
        self.assertNotIn('FineWineIsolatedDevelopment', info)
        self.assertEqual(info['CFBundleURLTypes'], [{'CFBundleURLName': APP_ID + '.launch',
                                                  'CFBundleURLSchemes': ['finewine']}])
        self.assertEqual([entry['LSItemContentTypes'] for entry in info['CFBundleDocumentTypes']], [
            ['com.microsoft.windows-executable', 'io.github.stoicswe.finewine.msi-installer'],
            ['io.github.stoicswe.finewine.profile']])
        for key, ext in [('UTExportedTypeDeclarations', 'finewine'), ('UTImportedTypeDeclarations', 'msi')]:
            self.assertEqual(info[key][0]['UTTypeTagSpecification']['public.filename-extension'], [ext])

    def test_dual_defaults_to_isolated_identity_without_handlers(self):
        self.invoke(success=True, FEX_RUNTIME_DIR='', FINEWINE_BUILD_DATE='2026-01-01T00:00:00Z')
        plain = plistlib.loads((self.out / 'FineWine.app/Contents/Info.plist').read_bytes())
        self.assertEqual(plain['CFBundleIdentifier'], APP_ID)
        self.assertNotIn('FineWineIsolatedDevelopment', plain)
        dual = self.root / 'dual output'
        self.invoke(success=True, FINEWINE_BUILD_OUT=dual, FINEWINE_BUILD_DATE=plain['FineWineBuildDate'])
        info = plistlib.loads((dual / 'FineWine.app/Contents/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleIdentifier'], APP_ID + '.DualDev')
        self.assertIs(info['FineWineIsolatedDevelopment'], True)
        for key in HANDLERS:
            self.assertNotIn(key, info)
            del plain[key]
        plain.update(CFBundleIdentifier=APP_ID + '.DualDev', FineWineIsolatedDevelopment=True)
        self.assertEqual(info, plain)

    def test_app_entry_opt_in_preserves_normal_identity_and_both_runtimes(self):
        # Compare the entire plist, including the finewine:// and document registrations.
        options = dict(target='app', success=True, FINEWINE_VERSION='1.2.3', FINEWINE_BUILD_DATE='2026-01-01T00:00:00Z')
        self.invoke(**options, FEX_RUNTIME_DIR=None)
        plain = plistlib.loads((self.out / 'FineWine.app/Contents/Info.plist').read_bytes())
        self.assertEqual(plain['CFBundleIdentifier'], APP_ID)
        self.assertEqual(plain['CFBundleVersion'], '1.2.3')
        arm = self.arm.rename(self.root / 'custom ARM runtime')
        original = {p: p.read_bytes() for p in (arm / 'runtime.json', self.manifest)}
        for out in (self.root / 'normal dual 1', self.root / 'normal dual 2'):
            output = self.invoke(**options, FINEWINE_ISOLATED_DEVELOPMENT='0', RUNTIME_DIR=arm, FINEWINE_BUILD_OUT=out)
            app = out / 'FineWine.app'
            self.assertEqual(output.splitlines()[-1].strip(), str(app))
            self.assertEqual(plistlib.loads((app / 'Contents/Info.plist').read_bytes()), plain)
            resources = app / 'Contents/Resources'
            self.assertEqual((resources / 'Runtime/runtime.json').read_bytes(), original[arm / 'runtime.json'])
            self.assertEqual((resources / 'Runners' / RUNNER / 'runtime.json').read_bytes(), original[self.manifest])
            self.assertEqual(output.count('Verified ARM64 wsd'), 2)
            self.assertIn('--verify --deep --strict ' + str(app), (self.root / 'sign.log').read_text())
            self.assertIn('FINEWINE_BUILD_OUT', self.invoke(target='app', FINEWINE_ISOLATED_DEVELOPMENT='0',
                                                           RUNTIME_DIR=arm, FINEWINE_BUILD_OUT=out))
        for path, data in original.items():
            self.assertEqual(path.read_bytes(), data)

    def test_dual_mode_requires_an_explicit_switch_and_app_target(self):
        for value in ('false', '00', 'yes', '2'):
            with self.subTest(value=value):
                self.assertIn('FINEWINE_ISOLATED_DEVELOPMENT', self.invoke(FINEWINE_ISOLATED_DEVELOPMENT=value))
        for target in ('all', 'runtime'):
            self.assertIn('FEX_RUNTIME_DIR', self.invoke(target=target, FINEWINE_ISOLATED_DEVELOPMENT='0'))
        self.assertFalse((self.root / 'swift.log').exists())
        self.assertFalse(self.out.exists())

    def test_default_never_removes_through_a_link(self):
        build = self.default.parent
        other = build.rename(self.root / 'other')
        build.symlink_to(other)
        self.assertIn('unsafe build destination', self.invoke(FEX_RUNTIME_DIR=None, FINEWINE_BUILD_OUT=None))
        self.assertEqual(self.sentinel.read_text(), 'keep this app')

    def test_dual_runtime_copy_and_checks(self):
        original = self.manifest.read_bytes()
        output = self.invoke(success=True)
        resources = self.out / 'FineWine.app/Contents/Resources'
        runner = resources / 'Runners' / RUNNER
        self.assertEqual((runner / 'runtime.json').read_bytes(), original)
        self.assertEqual(self.manifest.read_bytes(), original)
        self.assertEqual((resources / 'Runtime/runtime.json').read_bytes(), (self.arm / 'runtime.json').read_bytes())
        self.assertTrue((runner / 'opt/wine-devel/bin/wine').is_symlink())
        self.assertTrue((runner / 'sysroot/bin/sh').is_symlink())
        self.assertEqual(output.count('Verified ARM64 wsd'), 2)
        signatures = (self.root / 'sign.log').read_text()
        self.assertIn(str(runner / 'FineWine FEX Display.app'), signatures)
        self.assertIn('--verify --deep --strict ' + str(self.out / 'FineWine.app'), signatures)
        self.assertIn('FINEWINE_BUILD_OUT', self.invoke())  # no second build into the same directory
        self.assertEqual((runner / 'runtime.json').read_bytes(), original)

    def test_policy_rejections_precede_build(self):
        for options in (dict(CODESIGN_ID='Developer ID Application: Example'), dict(NOTARIZE='1'),
                        dict(FINEWINE_CHANNEL='release'), dict(FINEWINE_CHANNEL='nightly'), dict(BUNDLE_RUNTIME='0'),
                        dict(FINEWINE_BUILD_OUT=None), dict(FINEWINE_BUILD_OUT='')):
            for mode in (None, '0'):
                with self.subTest(options=options, mode=mode):
                    self.assertIn('FEX_RUNTIME_DIR', self.invoke(**options, FINEWINE_ISOLATED_DEVELOPMENT=mode))
        self.assertFalse(self.out.exists())
        self.assertFalse((self.root / 'swift.log').exists())

    def test_output_is_new_owned_not_redirected_or_inside_inputs(self):
        existing = self.root / 'existing'
        existing.mkdir()
        shared = self.root / 'writable'
        shared.mkdir()
        shared.chmod(0o777)
        alias = self.root / 'link'
        alias.symlink_to(existing)
        dangling = self.root / 'dangling'
        dangling.symlink_to(self.out)
        for output in (existing, alias, alias / 'new', dangling, self.default / 'Contents', 'relative',
                       existing / '..' / 'new', shared / 'new', self.fex / 'bin/new', self.arm / 'new'):
            with self.subTest(output=output):
                self.assertIn('FINEWINE_BUILD_OUT', self.invoke(FINEWINE_BUILD_OUT=output))
        self.assertEqual(list(existing.iterdir()), [])
        self.assertEqual(list(shared.iterdir()), [])
        self.assertTrue(dangling.is_symlink())
        self.assertFalse(self.out.exists())
        self.assertFalse((self.root / 'swift.log').exists())

    def test_output_claimed_during_swift_is_not_replaced(self):
        script(self.tools / 'swift', '''
if [ ! -L "$FINEWINE_BUILD_OUT" ]; then ln -s "$HOME/finewine-app/build" "$FINEWINE_BUILD_OUT"; fi
echo "$HOME/tools"''')
        self.assertIn('cannot reserve FINEWINE_BUILD_OUT', self.invoke())
        self.assertTrue(self.out.is_symlink())

    def test_foreign_output_parent_without_touching_another_users_files(self):
        # Simulate a different owner entirely inside the disposable test tree.
        script(self.tools / 'python3', '''exec "$PYTHON" -IB -c '
import os, sys
os.getuid = lambda: -1
sys.argv = sys.argv[2:]
exec(sys.stdin.read())' "$@"''')
        self.assertIn('owned, non-shared parent', self.invoke(PYTHON=sys.executable))
        self.assertFalse(self.out.exists())

    def test_reject_redirected_runtime_and_external_links(self):
        alias = self.root / 'alias'
        alias.symlink_to(self.fex)
        self.assertIn('plain runtime', self.invoke(FEX_RUNTIME_DIR=alias, FINEWINE_BUILD_OUT=self.root / 'one'))
        (self.fex / 'extra').symlink_to(self.sentinel)
        self.assertIn('link outside runtime', self.invoke())
        self.assertFalse((self.root / 'swift.log').exists())

    def test_require_arm_and_exact_runner_identity(self):
        self.assertIn('missing', self.invoke(RUNTIME_DIR=self.root / 'missing', FINEWINE_BUILD_OUT=self.root / 'one'))
        arm = self.arm / 'runtime.json'
        original = arm.read_bytes()
        arm.write_text('{"id":"test-arm","architecture":"x86_64"}')
        self.assertIn('ARM64 Wine', self.invoke())
        arm.write_bytes(original)
        self.manifest.write_text(json.dumps({**json.loads(self.manifest.read_text()), 'runner': '../runner.py'}))
        self.assertIn('invalid FEX runtime manifest', self.invoke())
        self.assertFalse(self.out.exists())
        self.assertFalse((self.root / 'swift.log').exists())

    def test_reject_malformed_image_even_with_dummy_package_checker(self):
        (self.fex / 'verify-images.py').write_text('pass\n')
        (self.fex / 'windows/dxgi.dll').write_bytes(b'not a PE')
        self.assertIn('verify-images: windows: dxgi.dll', self.invoke())
        self.assertFalse((self.root / 'swift.log').exists())

    def test_recheck_copied_images_before_signing_app(self):
        script(self.tools / 'ditto', '''
cp -a "$1" "$2"
if [ "$1" = "$FEX_RUNTIME_DIR" ]; then echo broken > "$2/windows/d3d11.dll"; fi''')
        source = self.fex / 'windows/d3d11.dll'
        original = source.read_bytes()
        self.assertIn('verify-images: windows: d3d11.dll', self.invoke())
        self.assertNotIn('--force --sign', (self.root / 'sign.log').read_text())
        self.assertEqual(source.read_bytes(), original)

    def test_require_signature_and_real_hello(self):
        self.invoke(FAIL_SIGNATURE='1', FINEWINE_BUILD_OUT=self.root / 'one')
        self.assertIn('--verify --strict', (self.root / 'sign.log').read_text())
        bad = json.dumps(dict(runner='wrong', protocol=1, features=['fex.darwin.v1']))
        script(self.fex / 'runner.py', f'''test "$1" = hello; echo '{bad}' ''')
        self.assertIn('invalid FEX runner hello', self.invoke())
        self.assertFalse((self.root / 'swift.log').exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'requires Apple codesign')
    def test_real_signatures_on_tiny_local_bundles(self):
        # Exercise actual ad-hoc signing with inert stand-ins, never an installed app.
        (self.tools / 'codesign').unlink()
        (self.tools / 'lipo').unlink()
        exe, lib = self.tools / 'FineWine', self.tools / 'stub.dylib'
        for binary, flags in ((exe, []), (lib, ['-dynamiclib'])):
            subprocess.run(['/usr/bin/clang', '-arch', 'arm64', *flags, '-x', 'c', '-', '-o', binary],
                           input=b'int main(void) { return 0; }', check=True)
            subprocess.run(['/usr/bin/codesign', '-fs', '-', binary], check=True, capture_output=True)
        for path in [self.arm / 'bin/wine', self.arm / 'bin/wineserver', self.wsd, self.fex / 'bin/fexdarwin-run',
                     self.fex / 'bin/FineWineRunnerPlan', self.fex / 'graphics/bin/virgl_test_server',
                     self.fex / 'graphics/libexec/virgl_render_server']:
            shutil.copy(exe, path)
        for path in (*self.fex.glob('graphics/lib/*.dylib'), self.fex / 'graphics/dxmt-native.framework/Versions/A/dxmt-native'):
            shutil.copy(lib, path)
        info = dict(CFBundleIdentifier='org.finewine.test', CFBundleExecutable='wsd', CFBundlePackageType='APPL')
        (self.display / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        subprocess.run(['/usr/bin/codesign', '-fs', '-', self.display], check=True, capture_output=True)
        shutil.copy(self.wsd, self.fex / 'bin/wsd')
        self.invoke(success=True)


if __name__ == '__main__':
    unittest.main()
