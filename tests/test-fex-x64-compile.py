# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline contracts for the Wine 12 cross-build. No Wine build or guest execution."""

import os
from pathlib import Path
import platform
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent / 'scripts/fex-x64'
WINE = runpy.run_path(str(SCRIPTS / 'toolchain/compile.py'))
IMAGES = runpy.run_path(str(HERE / 'test-fex-x64-images.py'))
ELF = IMAGES['elf'](62)
PE = IMAGES['pe']()


def put(path, data=b'data'):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def install_tree(stage):
    prefix = stage / 'opt/wine-devel'
    for name in ('wine', 'wineserver'):
        put(prefix / 'bin' / name, ELF).chmod(0o755)
    (prefix / 'bin/wineboot').symlink_to('wine')
    for name in ('wine', 'wine-preloader', 'ntdll.so', 'win32u.so', 'winegstreamer.so'):
        put(prefix / 'lib/wine/x86_64-unix' / name, ELF).chmod(0o755)
    for name in WINE['IMAGES']['SYSTEM_PE'] | {'winegstreamer.dll'}:
        put(prefix / 'lib/wine/x86_64-windows' / name, PE)
    put(prefix / 'share/wine/wine.inf')
    put(prefix / 'share/wine/fonts/coue1255.fon')
    return prefix


def mock_configure(cmd, cwd):
    if cmd[0] != '../src/configure':
        return
    if cwd.name == 'host':
        put(cwd / 'include/config.h', b'#define SONAME_LIBFREETYPE "libfreetype.6.dylib"\n')
    else:
        put(cwd / 'include/config.h', b'#define SONAME_LIBFREETYPE "libfreetype.so.6"\n'
                                      b'#define SONAME_LIBGNUTLS "libgnutls.so.30"\n')
        put(cwd / 'config.log', b'ac_cv_func_gst_pad_new=yes\n')
        put(cwd / 'Makefile', b'# Wine\nMSGFMT = msgfmt\n\twrc --po-dir=po\n')


class CompileWine(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='wine cross test ')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.output = self.root / 'new staging'
        self.source = self.root / 'patched src'
        put(self.source / 'VERSION', b'Wine version 12.0-rc1\n')
        put(self.source / 'configure').chmod(0o755)
        put(self.source / '.git/config')
        self.runtime = self.root / 'dependencies'
        self.lib = self.runtime / 'sysroot/usr/lib/x86_64-linux-gnu'
        for name in ('libgcc_s.so.1', 'libfreetype.so.6', 'libgnutls.so.30',
                     *(f'lib{n}.so.0' for n in WINE['GSTREAMER'])):
            put(self.lib / (name + '.real'), ELF)
            (self.lib / name).symlink_to(name + '.real')
        self.dev = self.root / 'Debian headers'
        for name in WINE['HEADERS']:
            put(self.dev / 'usr/include' / name)
        put(self.dev / WINE['LIBDIR'] / 'glib-2.0/include/glibconfig.h')
        self.argv = ['--source', str(self.source), '--runtime', str(self.runtime), '--dev', str(self.dev),
                     '--output', str(self.output)]
        self.llvm = self.root / 'llvm'
        self.llvm.mkdir()
        self.bison = put(self.root / 'bison/bin/bison')
        self.zig = put(self.root / 'zig/zig')
        self.ft = self.root / 'host freetype'
        self.ft.mkdir()
        self.msgfmt = put(self.root / 'host gettext/bin/msgfmt')
        self.env = dict(os.environ, LLVM_MINGW=str(self.llvm), BISON_ROOT=str(self.bison.parent.parent),
                        ZIG=str(self.zig), HOST_FREETYPE=str(self.ft), HOST_MSGFMT=str(self.msgfmt))
        with patch.dict(os.environ, self.env, WDF_SRC='ignored without --driver-fixtures'):
            self.args = WINE['arguments'](self.argv)
        self.assertEqual((self.args.llvm, self.args.bison, self.args.zig, self.args.freetype),
                         (self.llvm, self.bison, self.zig, self.ft))
        self.work = self.root / 'private'
        self.work.mkdir()

    def test_private_sysroot_real_libraries_and_unmodified_snapshot(self):
        existing = put(self.dev / WINE['LIBDIR'] / 'libgnutls.so', b'leave untouched')
        WINE['dependencies'](self.work, self.runtime, self.dev)
        for file in self.lib.iterdir():
            if file.is_symlink():
                alias = self.work / 'lib' / file.name.rsplit('.', 1)[0]
                self.assertTrue(alias.is_symlink())
                self.assertEqual(alias.resolve(), file.resolve())
        self.assertEqual(existing.read_bytes(), b'leave untouched')
        self.assertFalse((self.lib / 'libfreetype.so').exists())
        WINE['snapshot'](self.source, self.work / 'src')
        self.assertFalse((self.work / 'src/.git').exists())
        (self.work / 'src/VERSION').write_text('changed in copy')
        self.assertEqual((self.source / 'VERSION').read_text(), 'Wine version 12.0-rc1\n')

    def test_reject_escaping_or_non_amd64_dependency_before_build(self):
        lib = self.lib / 'libgcc_s.so.1'
        lib.unlink()
        lib.symlink_to(put(self.root / 'unrelated', ELF))
        with self.assertRaisesRegex(ValueError, 'invalid sysroot library'):
            WINE['run'](self.args)
        lib.unlink()
        put(lib, IMAGES['elf'](183))
        with self.assertRaisesRegex(ValueError, 'EM_X86_64'):
            WINE['run'](self.args)
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob('.compile-wine-*')))

    def test_reject_output_collision_input_and_prefix(self):
        for parent in (self.source, self.runtime, self.dev, self.llvm, self.ft):
            self.args.output = parent / 'absent' / 'new'
            with self.assertRaisesRegex(ValueError, 'output inside input'):
                WINE['inputs'](self.args)
            self.assertFalse(self.args.output.parent.exists())
        self.args.output = self.output
        with patch.dict(os.environ, WINEPREFIX=str(self.root)):
            with self.assertRaisesRegex(ValueError, 'Wine prefix'):
                WINE['inputs'](self.args)
        (self.root / 'drive_c').mkdir()
        with self.assertRaisesRegex(ValueError, 'Wine prefix'):
            WINE['inputs'](self.args)
        self.output.symlink_to('missing')
        with self.assertRaisesRegex(ValueError, 'already exists'):
            WINE['inputs'](self.args)
        self.assertTrue(self.output.is_symlink())

    def test_host_and_linux_commands_keep_dependencies_separate(self):
        calls = []

        def record(cmd, *, cwd, env, check):
            self.assertTrue(check)
            calls.append((cmd, cwd.name, env.copy()))
            mock_configure(cmd, cwd)

        native = Mock()
        with patch.dict(os.environ, CC='bad', MAKEFLAGS='-j99', WINEPREFIX='/not/a/build', ZIG_LIB_DIR='bad'), \
             patch.dict(WINE['PREP'], native=native), patch.object(subprocess, 'run', side_effect=record):
            self.assertIsNone(self.args.wdf_src)
            WINE['compile_wine'](self.work, self.args)
        self.assertEqual([cwd for _, cwd, _ in calls], ['host', 'host', 'linux', 'linux', 'linux'])
        host, tools, linux, build, install = [cmd for cmd, _, _ in calls]
        self.assertIn('--with-freetype', host)
        self.assertIn('--without-mingw', host)
        self.assertIn('--without-gettext', host)
        self.assertIn('nls/all', tools)
        self.assertIn('--with-gettext', linux)
        self.assertNotIn('--without-gettext', linux)
        self.assertEqual((self.work / 'bin/msgfmt').resolve(strict=True), self.msgfmt)
        self.assertEqual(calls[2][2]['PATH'].split(':')[0], str(self.work / 'bin'))
        self.assertNotIn(str(self.msgfmt.parent), calls[2][2]['PATH'])
        self.assertIn('CC=/usr/bin/clang -arch arm64', host)
        self.assertIn('tools/sfnt2fon/sfnt2fon', tools)
        native.assert_any_call(self.work / 'host/tools/sfnt2fon/sfnt2fon')
        for word in ('--with-wine-tools=../host', '--host=x86_64-linux-gnu', '--enable-archs=x86_64',
                     '--prefix=/opt/wine-devel', '--with-freetype', '--with-gnutls', '--with-gstreamer',
                     'LDFLAGS=-Wl,-z,max-page-size=16384'):
            self.assertIn(word, linux)
        self.assertNotIn('host-ft', ' '.join(linux))
        self.assertNotIn('LLVM_MINGW', calls[0][2])
        self.assertEqual(calls[2][2]['LIBGCC_S'], str(self.work / 'lib/libgcc_s.so'))
        self.assertEqual(build, ['/usr/bin/make', '-j3', 'all'])
        self.assertEqual(install, ['/usr/bin/make', '-j3', 'install-lib', 'DESTDIR=../stage'])
        for _, _, env in calls:
            self.assertFalse(set(env) & {'CC', 'MAKEFLAGS', 'WINEPREFIX', 'ZIG_LIB_DIR', 'WDF_SRC'})
            self.assertEqual(env['HOME'], str(self.work / 'home'))

    def fixture_build(self, wdf='', fail=None):
        calls = []
        pin = next(line.split('=')[1] for line in (HERE.parent / 'finewine-sources.lock').read_text().splitlines()
                   if line.startswith('KMDF_WDF_COMMIT='))

        def record(cmd, *, cwd, env, check):
            self.assertTrue(check)
            calls.append((cmd, cwd, env.copy()))
            mock_configure(cmd, cwd)
            if 'install-lib' in cmd:
                install_tree(cwd.parent / 'stage')
            if fail in (Path(cmd[0]).name, cmd[-1]) or (fail == '--token' and fail in cmd):
                raise subprocess.CalledProcessError(1, cmd)
            if cmd[0] in (HERE / 'runtime/fex-x64-notify-build.sh', HERE / 'runtime/driver-work-item-build.sh',
                          HERE / 'runtime/fex-x64-kmdf-build.sh'):
                self.assertEqual((cmd[-3] / 'VERSION').read_bytes(), (self.source / 'VERSION').read_bytes())
                put(cmd[-1] / 'fixture.exe', PE)

        with patch.dict(os.environ, self.env, WDF_SRC=wdf, MAKEFLAGS='-j99', clear=True), \
             patch.dict(WINE['PREP'], native=Mock(), git=Mock(return_value=pin), publish=Path.rename), \
             patch.dict(WINE['run'].__globals__, tools=Mock()), patch.object(subprocess, 'run', side_effect=record):
            WINE['run'](WINE['arguments']([*self.argv, '--driver-fixtures']))
        return calls

    def test_notification_work_items_and_token_without_wdf(self):
        calls = self.fixture_build()
        self.assertEqual(len(calls), 8)
        self.assertIn('install-lib', calls[-4][0])
        fixtures = self.output / 'driver-fixtures'
        expected = [('fex-x64-notify-build.sh', 'notify'), ('driver-work-item-build.sh', 'work-items'),
                    ('driver-work-item-build.sh', 'token', '--token')]
        self.assertEqual({p.name for p in fixtures.iterdir()}, {item[1] for item in expected})
        for (script, folder, *options), (cmd, work, env) in zip(expected, calls[-3:]):
            self.assertEqual(cmd, [HERE / 'runtime' / script, *options, work / 'src', work / 'linux',
                                   work / 'stage/driver-fixtures' / folder])
            self.assertEqual(env['LLVM_MINGW'], str(self.llvm))
            self.assertNotIn('WDF_SRC', env)
            self.assertFalse(work.exists())
            self.assertEqual((fixtures / folder / 'fixture.exe').read_bytes(), PE)
        self.assertFalse(list((self.output / 'opt').rglob('fixture.exe')))

    def test_kmdf_uses_same_private_wine_objects_and_scoped_environment(self):
        wdf = self.root / 'WDF checkout'
        put(wdf / '.git/HEAD', b'unchanged')
        calls = self.fixture_build(os.path.relpath(wdf))
        self.assertEqual(len(calls), 10)
        notify, work, env = calls[-5]
        self.assertEqual(calls[-4][0][0], HERE / 'runtime/driver-work-item-build.sh')
        self.assertEqual(calls[-3][0][:2], [HERE / 'runtime/driver-work-item-build.sh', '--token'])
        make, cwd, make_env = calls[-2]
        kmdf, _, kmdf_env = calls[-1]
        self.assertEqual(notify[0], HERE / 'runtime/fex-x64-notify-build.sh')
        self.assertEqual(make, [*WINE['MAKE'], 'dlls/wdfldr.sys/x86_64-windows/libwdfldr.a'])
        self.assertEqual(cwd, work / 'linux')
        self.assertEqual(kmdf, [HERE / 'runtime/fex-x64-kmdf-build.sh', work / 'src', cwd,
                                work / 'stage/driver-fixtures/kmdf'])
        self.assertEqual(kmdf[1:3], notify[1:3])
        self.assertTrue(all('WDF_SRC' not in e and 'MAKEFLAGS' not in e for _, _, e in calls[:-1]))
        self.assertEqual(make_env, env)
        self.assertEqual(kmdf_env, dict(env, WDF_SRC=str(wdf)))
        self.assertEqual(kmdf_env['LLVM_MINGW'], str(self.llvm))
        self.assertEqual((wdf / '.git/HEAD').read_bytes(), b'unchanged')
        self.assertEqual({p.relative_to(self.output).as_posix() for p in self.output.rglob('fixture.exe')},
                         {'driver-fixtures/notify/fixture.exe', 'driver-fixtures/work-items/fixture.exe',
                          'driver-fixtures/token/fixture.exe', 'driver-fixtures/kmdf/fixture.exe'})
        self.assertFalse(work.exists())

    def test_reject_bad_wdf_before_compilation(self):
        wdf = self.root / 'wdf'
        put(wdf / '.git/HEAD')
        link = self.root / 'redirected'
        link.symlink_to(wdf, target_is_directory=True)
        bad_git = self.root / 'linked git'
        bad_git.mkdir()
        (bad_git / '.git').symlink_to(wdf / '.git', target_is_directory=True)
        self.args.driver_fixtures = True
        git = Mock(return_value='0' * 40)
        with patch.dict(WINE['PREP'], git=git), patch.object(subprocess, 'run') as run:
            for path in (self.root / 'missing', self.bison, self.ft, link, bad_git, wdf):
                self.args.wdf_src = path
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'WDF_SRC'):
                    WINE['run'](self.args)
            self.args.wdf_src = wdf
            self.args.output = wdf / 'absent' / 'new'
            with self.assertRaisesRegex(ValueError, 'output inside input'):
                WINE['run'](self.args)
            git.assert_called_once_with(wdf, 'rev-parse', '--verify', 'HEAD')
            run.assert_not_called()
        self.assertFalse(self.args.output.parent.exists())

    def test_fixture_failure_does_not_publish_wine_or_partial_fixtures(self):
        wdf = self.root / 'wdf'
        put(wdf / '.git/HEAD')
        for step in ('fex-x64-notify-build.sh', 'driver-work-item-build.sh', '--token',
                     'dlls/wdfldr.sys/x86_64-windows/libwdfldr.a', 'fex-x64-kmdf-build.sh'):
            with self.subTest(step=step), self.assertRaises(subprocess.CalledProcessError):
                self.fixture_build(str(wdf), fail=step)
            self.assertFalse(self.output.exists())
            self.assertFalse(list(self.root.glob('.compile-wine-*')))

    def test_translation_tools_and_resource_rules_are_both_required(self):
        for i, rules in enumerate((b'# Wine\nMSGFMT = false\n\twrc --po-dir=po\n',
                                   b'# Wine\nMSGFMT = msgfmt\n\twrc --nostdinc\n')):
            def configure(cmd, *, cwd, **kwargs):
                mock_configure(cmd, cwd)
                if cwd.name == 'linux':
                    self.assertEqual(cmd[0], '../src/configure')
                    put(cwd / 'Makefile', rules)
            work = self.work / str(i)
            work.mkdir()
            with self.subTest(rules=rules), patch.dict(WINE['PREP'], native=Mock()), \
                 patch.object(subprocess, 'run', side_effect=configure):
                with self.assertRaisesRegex(ValueError, 'translations not enabled'):
                    WINE['compile_wine'](work, self.args)

    def test_missing_host_freetype_stops_before_make(self):
        def configure(cmd, *, cwd, **kwargs):
            put(cwd / 'include/config.h', b'/* #undef SONAME_LIBFREETYPE */')
        with patch.object(subprocess, 'run', side_effect=configure) as run:
            with self.assertRaisesRegex(ValueError, 'host FreeType'):
                WINE['compile_wine'](self.work, self.args)
            self.assertEqual(run.call_count, 1)

    @unittest.skipUnless((sys.platform, platform.machine()) == ('darwin', 'arm64'), 'needs native macOS')
    def test_public_cli_rejects_missing_headers_before_configure(self):
        (self.dev / 'usr/include/gnutls/gnutls.h').unlink()
        result = subprocess.run([SCRIPTS / 'compile-wine.sh', *self.argv], cwd=self.root, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('invalid Debian header', result.stdout)
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob('.compile-wine-*')))

    def test_installed_loader_is_relative_and_preloader_is_real(self):
        wine = install_tree(self.work)
        WINE['finish'](self.work)
        self.assertEqual(os.readlink(wine / 'bin/wine'), '../lib/wine/x86_64-unix/wine')
        self.assertEqual(sorted(p.name for p in (wine / 'bin').iterdir()), ['wine', 'wineserver'])
        unix = wine / 'lib/wine/x86_64-unix'
        self.assertFalse((unix / 'wine-preloader').is_symlink())
        self.assertFalse(os.path.lexists(unix / 'wine64'))
        self.assertEqual((unix / 'wine-preloader').read_bytes(), ELF)

    def test_wow64_stage_requires_i386_pe_and_retains_x64_loader(self):
        for wrong_machine in (True, False):
            stage = self.work / str(wrong_machine)
            wine = install_tree(stage)
            lib = wine / 'lib/wine'
            for name in WINE['IMAGES']['WOW64_HOST']:
                put(lib / 'x86_64-windows' / name, PE)
            for name in WINE['IMAGES']['WOW64_PE']:
                put(lib / 'i386-windows' / name, IMAGES['pe32']())
            if wrong_machine:
                put(lib / 'i386-windows/ntdll.dll', PE)
                with self.assertRaisesRegex(ValueError, 'i386'):
                    WINE['finish'](stage, wow64=True)
            else:
                WINE['finish'](stage, wow64=True)
                self.assertEqual((wine / 'bin/wine').resolve(), lib / 'x86_64-unix/wine')
                self.assertEqual((lib / 'i386-windows/ntdll.dll').read_bytes(), IMAGES['pe32']())

    def test_cross_routes_shared_link_to_private_libgcc_only(self):
        cc = self.work / 'x86_64-linux-gnu-gcc'
        cc.symlink_to(SCRIPTS / 'toolchain/cross')
        lib = str(self.work / 'lib/libgcc_s.so')
        env = dict(ZIG='/bin/echo', LIBGCC_S=lib, PATH='/usr/bin:/bin')
        for flags in (['-c', 'core.c'], ['-shared', 'core.o']):
            with self.subTest(flags=flags):
                output = subprocess.check_output([cc, *flags], cwd=self.work, env=env, text=True)
                expected = ['cc', '-target', 'x86_64-linux-gnu.2.36', *flags]
                if '-shared' in flags:
                    expected += ['-Wl,--as-needed', lib]
                self.assertEqual(output.strip(), ' '.join(expected))

    def test_reject_symlinked_preloader_and_wrong_pe(self):
        wine = install_tree(self.work)
        preloader = wine / 'lib/wine/x86_64-unix/wine-preloader'
        preloader.unlink()
        preloader.symlink_to('wine')
        with self.assertRaisesRegex(ValueError, 'wine-preloader'):
            WINE['finish'](self.work)
        wine = install_tree(self.root / 'bad-arch')
        put(wine / 'lib/wine/x86_64-windows/ntdll.dll', IMAGES['pe'](0xaa64))
        with self.assertRaisesRegex(ValueError, 'AMD64'):
            WINE['finish'](self.root / 'bad-arch')

    @unittest.skipUnless(sys.platform == 'darwin', 'RENAME_EXCL is Darwin-specific')
    def test_publish_never_replaces_a_racing_output(self):
        def race(work, args):
            install_tree(work / 'stage')
            args.output.mkdir()
        with patch.dict(WINE['run'].__globals__, tools=Mock(), compile_wine=race):
            with self.assertRaises(FileExistsError):
                WINE['run'](self.args)
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertFalse(list(self.root.glob('.compile-wine-*')))


if __name__ == '__main__':
    unittest.main()
