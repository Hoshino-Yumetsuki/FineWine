#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline Proton runtime selection with inert, path-specific file contents."""

import hashlib
import os
from pathlib import Path
import runpy
import shutil
import stat
import unittest
from unittest.mock import patch


BUILD = b'10437216\n'
DLLS = {
    'v2/lib32/easyanticheat_x86.dll': 'syswow64',
    'v2/lib64/easyanticheat.dll': 'system32',
    'v2/lib64/easyanticheat_x64.dll': 'system32',
}
FILES = {name: b'offline fixture: ' + name.encode() for dll in DLLS for name in (dll, dll[:-4] + '.so')}
GUEST = {'PROTON_EAC_RUNTIME': '/request/proton-eac',
         'WINEDLLPATH': '/request/proton-eac/v2/lib32:/request/proton-eac/v2/lib64'}
BASE = {'WINEPREFIX': '/home/user/prefix'}
PROGRAM = {'nativeSyscalls': True, 'programLaunch': True}


def dll_bindings(request):
    return {f'/home/user/prefix/drive_c/windows/{folder}/{Path(name).name}': request / 'proton-eac' / name
            for name, folder in DLLS.items()}


def populate(directory):
    for name, contents in FILES.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        path.write_bytes(contents)


class ProtonRuntime(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.umask, os.umask(0o077))
        # Reuse the offline session boundary that captures FEX arguments without launching it.
        runner = runpy.run_path(str(Path(__file__).with_name('test-fex-x64-locale.py')))['LocaleTransport']()
        self.addCleanup(runner.doCleanups)
        runner.setUp()
        self.launch = runner.launch
        self.prepare = runner.session.__globals__['prepare_proton_runtime']
        self.prepare.__globals__['PROTON_RUNTIME'] = {name: hashlib.sha256(data).hexdigest()
                                                       for name, data in FILES.items()}
        self.root = runner.root
        supervisor = patch.dict(os.environ, HOME=str(self.root))
        supervisor.start()
        self.addCleanup(supervisor.stop)
        self.state = self.root / 'state'
        self.home = self.state / 'home'
        self.request = self.state / 'request-test'
        self.session_request = self.root / 'request'
        self.anchor = self.root / 'Library/Application Support/FineWine-FEX-Darwin' / self.state.name
        self.anchor.mkdir(parents=True, mode=0o700)
        self.marker = self.anchor / 'proton-eac.enabled'
        self.package = self.anchor / 'proton-eac'
        self.windows = self.home / 'prefix/drive_c/windows'
        for path in (self.state, self.home, self.request, self.windows / 'system32', self.windows / 'syswow64'):
            path.mkdir(parents=True, mode=0o700)
        (self.home / 'prefix/.finewine-ready').touch()
        self.targets = {self.windows / folder / Path(name).name: FILES[name] for name, folder in DLLS.items()}
        self.variables = BASE.copy()
        self.file_bindings = {}
        self.marker.write_bytes(BUILD)
        populate(self.package)

    def assert_unselected(self):
        self.assertEqual(self.variables, BASE)
        self.assertEqual(self.file_bindings, {})
        self.assertEqual(list(self.request.iterdir()), [])

    def assert_rejected(self):
        with self.assertRaises((ValueError, OSError)):
            self.prepare(self.state, self.request, self.home, PROGRAM, self.variables, self.file_bindings)
        self.assert_unselected()

    def assert_snapshot(self, request):
        snapshot = request / 'proton-eac'
        contents = {}
        for path in snapshot.rglob('*'):
            info = path.lstat()
            if not stat.S_ISDIR(info.st_mode):
                self.assertTrue(stat.S_ISREG(info.st_mode), path)
                self.assertEqual(info.st_nlink, 1, path)
                contents[path.relative_to(snapshot).as_posix()] = path.read_bytes()
        self.assertEqual(contents, FILES)

    def capture(self, native=True):
        # LocaleTransport uses a fixed path. The runner starts each launch with a new request.
        if self.session_request.exists():
            shutil.rmtree(self.session_request)
        with patch.dict(os.environ, PROTON_EAC_RUNTIME=str(self.package), WINEDLLPATH=str(self.home),
                        FEXDARWIN_FILE_BIND=f'/home/user/foreign.dll={self.package}/foreign.dll'):
            (command, env), = self.launch(nativeSyscalls=native, programLaunch=True)
        return command, env

    def assert_launch(self, expected, *, native=True):
        command, env = self.capture(native)
        self.assertFalse(GUEST.keys() & env.keys())
        guest = [command[i + 1] for i, arg in enumerate(command) if arg == '--env']
        self.assertEqual('WINE_HACK_NATIVE_SYSCALLS=1' in guest, native)
        self.assertCountEqual([v for v in guest if v.partition('=')[0] in GUEST],
                              [f'{k}={v}' for k, v in expected.items()])
        mounts = env['FEXDARWIN_BIND'].split(';')
        self.assertIn(f'/home/user={self.home}', mounts)
        self.assertIn(f'/request={self.session_request}:ro', mounts)
        self.assertFalse(any(m.startswith('/home/user/') for m in mounts))
        if expected:
            self.assertCountEqual(env['FEXDARWIN_FILE_BIND'].split(';'),
                                  [f'{guest}={source}' for guest, source in dll_bindings(self.session_request).items()])
            self.assert_snapshot(self.session_request)
        else:
            self.assertNotIn('FEXDARWIN_FILE_BIND', env)
            self.assertFalse(os.path.lexists(self.session_request / 'proton-eac'))
        return env['FEXDARWIN_BIND']

    def test_only_explicit_opt_in_inspects_the_package(self):
        shutil.rmtree(self.home / 'prefix')
        (self.package / 'v2/lib32/easyanticheat_x86.so').unlink()
        for build in (BUILD, b'wrong'):
            self.marker.write_bytes(build)
            for options in ({}, {'nativeSyscalls': True}, {'programLaunch': True},
                            *(dict(PROGRAM, nativeSyscalls=value) for value in (False, 1, 'true')),
                            *(dict(PROGRAM, programLaunch=value) for value in (False, 1, 'true'))):
                with self.subTest(build=build, options=options):
                    self.prepare(self.state, self.request, self.home, options, self.variables, self.file_bindings)
                    self.assert_unselected()
                    self.assertEqual(list(self.home.iterdir()), [])

    def test_non_program_launch_ignores_a_broken_selection(self):
        self.marker.write_bytes(b'bad')
        (command, env), = self.launch(nativeSyscalls=True, programLaunch=False)
        self.assertNotIn('FEXDARWIN_FILE_BIND', env)
        guest = [command[i + 1] for i, arg in enumerate(command) if arg == '--env']
        self.assertFalse(any(v.partition('=')[0] in GUEST for v in guest))
        self.assertFalse((self.session_request / 'proton-eac').exists())

    def test_same_uuid_move_uses_only_the_local_anchor(self):
        local_home = self.home.rename(self.anchor / 'home')
        local_request = self.anchor / 'request-local'
        local_request.mkdir()
        self.prepare(self.anchor, local_request, local_home, PROGRAM, self.variables, self.file_bindings)
        self.assert_snapshot(local_request)
        local_home.rename(self.home)
        self.assert_launch(GUEST)
        self.assertFalse((self.state / self.marker.name).exists())
        self.assertFalse((self.state / self.package.name).exists())
        self.marker.rename(self.state / self.marker.name)
        self.package.rename(self.state / self.package.name)
        self.assert_launch({})

    def test_missing_marker_ignores_even_a_redirected_package(self):
        self.marker.unlink()
        outside = self.package.rename(self.root / 'outside')
        self.package.symlink_to(outside)
        self.assert_launch({})

    def test_enabled_requires_a_package_in_this_state(self):
        self.package.rename(self.home / 'proton-eac')
        self.assert_rejected()

    def test_marker_requires_the_exact_build_record(self):
        for data in (b'', b'10437215\n', BUILD[:-1], BUILD + b'\0'):
            with self.subTest(data=data):
                self.marker.write_bytes(data)
                self.assert_rejected()

    def test_marker_must_be_private(self):
        for mode in (0o640, 0o604, 0o620):
            with self.subTest(mode=oct(mode)):
                self.marker.chmod(mode)
                self.assert_rejected()

    def assert_owner_checked(self, entry):
        # Simulate a foreign owner without requiring chown privileges.
        original = entry.stat()
        real_lstat, real_fstat = Path.lstat, os.fstat

        def foreign_owner(info):
            if not os.path.samestat(info, original):
                return info
            fields = list(info)
            fields[stat.ST_UID] += 1
            return os.stat_result(fields)

        with patch.object(Path, 'lstat', lambda path: foreign_owner(real_lstat(path))), \
             patch.object(os, 'fstat', lambda fd: foreign_owner(real_fstat(fd))):
            self.assert_rejected()

    def test_marker_must_belong_to_the_current_user(self):
        self.assert_owner_checked(self.marker)

    def test_every_source_directory_must_be_private_and_owned(self):
        for path in (self.package, self.package / 'v2', self.package / 'v2/lib32', self.package / 'v2/lib64'):
            with self.subTest(directory=path):
                self.assert_owner_checked(path)
                for mode in (0o750, 0o702, 0o720):
                    path.chmod(mode)
                    self.assert_rejected()
                path.chmod(0o700)

    def test_marker_aliases_are_not_silent_opt_outs(self):
        self.marker.unlink()
        for name in ('Proton-EAC.Enabled', 'proton-eac.enabled. '):
            alias = self.anchor / name
            alias.write_bytes(BUILD)
            with self.subTest(alias=name):
                self.assert_rejected()
            alias.unlink()

    def test_marker_must_be_a_direct_regular_file(self):
        outside = self.marker.rename(self.root / 'outside')
        os.link(outside, self.marker)
        self.assert_rejected()
        self.marker.unlink()
        self.marker.symlink_to(outside)
        self.assert_rejected()
        outside.unlink()
        self.assert_rejected()
        self.marker.unlink()
        self.marker.mkdir()
        self.assert_rejected()

    def test_selection_does_not_follow_another_prefix_or_guest_home(self):
        populate(self.home / 'proton-eac')
        (self.home / self.marker.name).write_bytes(BUILD)
        self.assert_launch(GUEST)
        other = self.root / 'other-state'
        self.anchor.with_name(other.name).mkdir(mode=0o700)
        request, home = other / 'request-test', other / 'home'
        request.mkdir(parents=True, mode=0o700)
        shutil.copytree(self.home, home)
        variables = BASE.copy()
        file_bindings = {}
        self.prepare(other, request, home, PROGRAM, variables, file_bindings)
        self.assertEqual(file_bindings, {})
        self.assertEqual(variables, BASE)
        self.assertEqual(list(request.iterdir()), [])

    def test_same_state_keeps_selection_but_rechecks_the_restored_home(self):
        self.assert_launch(GUEST)
        restored = self.root / 'restored'
        shutil.copytree(self.home, restored)
        (restored / self.marker.name).write_bytes(b'not a host selection')
        target = self.windows / 'system32/easyanticheat.dll'
        (restored / target.relative_to(self.home)).write_bytes(b'foreign copy')
        self.home.rename(self.root / 'previous-home')
        restored.rename(self.home)
        self.assert_rejected()
        target.write_bytes(self.targets[target])
        self.assert_launch(GUEST)
        self.assertEqual(list(self.windows.rglob('*.dll')), [target])

    def test_warm_launch_rereads_selection_without_replacing_matching_files(self):
        original = {}
        for target, contents in self.targets.items():
            target.write_bytes(contents)
            os.utime(target, (1000000000, 1000000000))
            original[target] = target.lstat()
        self.assert_launch(GUEST)
        self.marker.unlink()
        self.assert_launch({})
        self.marker.write_bytes(BUILD)
        self.assert_launch(GUEST)
        for target, before in original.items():
            after = target.lstat()
            self.assertTrue(os.path.samestat(before, after), target)
            self.assertEqual(after.st_mtime_ns, before.st_mtime_ns, target)
            self.assertEqual(target.read_bytes(), self.targets[target])

    def test_session_exports_only_the_read_only_snapshot(self):
        shutil.rmtree(self.home / 'prefix')
        disabled = self.assert_launch({}, native=False)
        self.assertEqual(list(self.home.iterdir()), [])
        self.assertEqual(self.assert_launch(GUEST), disabled)
        self.assertEqual(self.assert_launch(GUEST), disabled)
        for target in self.targets:
            self.assertFalse(os.path.lexists(target))
        for name, data in FILES.items():
            (self.package / name).write_bytes(data.swapcase())
        self.assert_snapshot(self.session_request)
        with self.assertRaises(ValueError):
            self.capture()
        self.assertFalse(os.path.lexists(self.session_request / 'proton-eac'))
        self.assertEqual(list(self.windows.rglob('*.dll')), [])
        populate(self.package)
        self.assertEqual(self.assert_launch(GUEST), disabled)

    def test_cold_selection_creates_only_safe_mount_parents_in_home(self):
        prefix = self.home / 'prefix'
        shutil.rmtree(prefix)
        self.prepare(self.state, self.request, self.home, PROGRAM, self.variables, self.file_bindings)
        self.assertEqual(self.variables, {**BASE, **GUEST})
        self.assertEqual(self.file_bindings, dll_bindings(self.request))
        self.assert_snapshot(self.request)
        directories = {prefix, prefix / 'drive_c', self.windows, self.windows / 'system32', self.windows / 'syswow64'}
        self.assertEqual(set(self.home.rglob('*')), directories)
        for directory in directories:
            info = directory.lstat()
            self.assertTrue(stat.S_ISDIR(info.st_mode), directory)
            self.assertEqual(info.st_mode & 0o022, 0, directory)

    def test_missing_or_changed_file_leaves_no_partial_snapshot(self):
        for name, data in FILES.items():
            path = self.package / name
            path.unlink()
            with self.subTest(missing=name):
                self.assert_rejected()
            path.write_bytes(data.swapcase())
            with self.subTest(changed=name):
                self.assert_rejected()
            path.write_bytes(data)

    def test_unapproved_siblings_are_not_accepted(self):
        extra = self.package / 'v2/lib64/other.so'
        extra.write_bytes(b'unlisted')
        self.assert_rejected()
        extra.unlink()
        (self.package / 'v2/lib16').mkdir()
        self.assert_rejected()

    def test_linked_runtime_directories_and_files_are_not_sources(self):
        outside = self.root / 'outside'
        library = self.package / 'v2/lib64/easyanticheat_x64.so'
        for path in (self.package, library.parent, library):
            path.rename(outside)
            path.symlink_to(outside)
            with self.subTest(link=path):
                self.assert_rejected()
            path.unlink()
            outside.rename(path)
        os.link(library, outside)
        self.assert_rejected()

    def test_foreign_windows_files_block_selection_even_if_other_copies_are_missing(self):
        for target in self.targets:
            target.write_bytes(b'keep existing file')
            with self.subTest(conflict=target):
                self.assert_rejected()
                self.assertEqual(target.read_bytes(), b'keep existing file')
                self.assertEqual(list(self.windows.rglob('*.dll')), [target])
            target.unlink()

    def test_windows_aliases_cannot_hide_mount_points(self):
        target = self.windows / 'system32/easyanticheat.dll'
        for name in ('EasyAntiCheat.DLL', 'easyanticheat.dll. '):
            alias = target.with_name(name)
            alias.write_bytes(self.targets[target])
            with self.subTest(alias=name):
                self.assert_rejected()
                self.assertEqual(alias.read_bytes(), self.targets[target])
            alias.unlink()
        for directory, name in ((target.parent, 'System32'), (self.windows, 'windows. ')):
            alias = directory.rename(directory.with_name(name))
            with self.subTest(alias=name):
                self.assert_rejected()
            alias.rename(directory)

    def test_other_writable_inputs_and_mount_points_are_rejected(self):
        name = 'v2/lib64/easyanticheat_x64.dll'
        source = self.package / name
        target = self.windows / 'system32' / source.name
        target.write_bytes(FILES[name])
        for path in (source.parent, source, target.parent, target):
            mode = stat.S_IMODE(path.stat().st_mode)
            path.chmod(mode | stat.S_IWOTH)
            with self.subTest(path=path):
                self.assert_rejected()
            path.chmod(mode)

    def test_windows_links_are_not_missing_or_trusted_copies(self):
        target = self.windows / 'syswow64/easyanticheat_x86.dll'
        outside = self.root / 'outside'
        target.symlink_to(outside)
        self.assert_rejected()
        self.assertTrue(target.is_symlink())
        self.assertFalse(outside.exists())
        outside.write_bytes(self.targets[target])
        self.assert_rejected()
        target.unlink()
        os.link(outside, target)
        self.assert_rejected()
        self.assertTrue(outside.samefile(target))
        target.unlink()
        target.parent.rmdir()
        target.parent.symlink_to(self.root)
        self.assert_rejected()


if __name__ == '__main__':
    unittest.main()
