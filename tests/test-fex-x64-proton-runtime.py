#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline Proton runtime selection with inert, path-specific file contents."""

import hashlib
import os
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch


DLLS = {
    'v2/lib32/easyanticheat_x86.dll': 'syswow64',
    'v2/lib64/easyanticheat.dll': 'system32',
    'v2/lib64/easyanticheat_x64.dll': 'system32',
}
FILES = {name: b'offline fixture: ' + name.encode() for dll in DLLS for name in (dll, dll[:-4] + '.so')}
GUEST = {'PROTON_EAC_RUNTIME': '/request/proton-eac',
         'WINEDLLPATH': '/request/proton-eac/v2/lib32:/request/proton-eac/v2/lib64'}
BASE = {'WINEPREFIX': '/home/user/prefix'}


def populate(directory):
    for name, contents in FILES.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        path.write_bytes(contents)


class ProtonRuntime(unittest.TestCase):
    def setUp(self):
        # Reuse the offline session boundary that captures FEX arguments without launching it.
        runner = runpy.run_path(str(Path(__file__).with_name('test-fex-x64-locale.py')))['LocaleTransport']()
        self.addCleanup(runner.doCleanups)
        runner.setUp()
        self.launch = runner.launch
        self.prepare = runner.session.__globals__['prepare_proton_runtime']
        self.prepare.__globals__['PROTON_RUNTIME'] = {name: hashlib.sha256(data).hexdigest()
                                                       for name, data in FILES.items()}
        self.root = runner.root
        self.state = self.root / 'state'
        self.home = self.state / 'home'
        self.request = self.state / 'request-test'
        self.package = self.state / 'proton-eac'
        self.windows = self.home / 'prefix/drive_c/windows'
        for path in (self.state, self.home, self.request, self.windows / 'system32', self.windows / 'syswow64'):
            path.mkdir(parents=True, mode=0o700)
        (self.home / 'prefix/.finewine-ready').touch()
        self.targets = {self.windows / folder / Path(name).name: FILES[name] for name, folder in DLLS.items()}
        self.variables = BASE.copy()
        populate(self.package)

    def assert_unselected(self):
        self.assertEqual(self.variables, BASE)
        self.assertEqual(list(self.request.iterdir()), [])

    def assert_rejected(self):
        with self.assertRaises((ValueError, OSError)):
            self.prepare(self.state, self.request, self.home, {'nativeSyscalls': True}, self.variables)
        self.assert_unselected()

    def test_only_explicit_opt_in_inspects_the_package(self):
        (self.package / 'v2/lib32/easyanticheat_x86.so').unlink()
        for options in ({}, {'nativeSyscalls': False}, {'nativeSyscalls': 1}, {'nativeSyscalls': 'true'}):
            with self.subTest(options=options):
                self.prepare(self.state, self.request, self.home, options, self.variables)
                self.assert_unselected()

    def test_selection_does_not_follow_another_prefix_or_guest_home(self):
        self.prepare(self.state, self.request, self.home, {'nativeSyscalls': True}, self.variables)
        self.assertEqual(self.variables, {**BASE, **GUEST})
        other = self.root / 'other-state'
        request, home = other / 'request-test', other / 'home'
        request.mkdir(parents=True, mode=0o700)
        populate(home / 'proton-eac')
        variables = BASE.copy()
        self.prepare(other, request, home, {'nativeSyscalls': True}, variables)
        self.assertEqual(variables, BASE)
        self.assertEqual(list(request.iterdir()), [])

    def test_session_exports_only_the_read_only_snapshot(self):
        request = self.root / 'request'
        with patch.dict(os.environ, PROTON_EAC_RUNTIME=str(self.package), WINEDLLPATH=str(self.home)):
            (off, disabled), = self.launch(nativeSyscalls=False)
            (on, enabled), = self.launch(nativeSyscalls=True)
        for command, env, expected in ((off, disabled, {}), (on, enabled, GUEST)):
            self.assertFalse(GUEST.keys() & env.keys())
            guest = [command[i + 1] for i, arg in enumerate(command) if arg == '--env']
            self.assertCountEqual([v for v in guest if v.partition('=')[0] in GUEST],
                                  [f'{k}={v}' for k, v in expected.items()])
        self.assertEqual(enabled['FEXDARWIN_BIND'], disabled['FEXDARWIN_BIND'])
        self.assertIn(f'/request={request}:ro', enabled['FEXDARWIN_BIND'].split(';'))
        snapshot = request / 'proton-eac'
        for name in FILES:
            (self.package / name).write_bytes(b'changed after selection')
        self.assertEqual({p.relative_to(snapshot).as_posix(): p.read_bytes()
                          for p in snapshot.rglob('*') if p.is_file()}, FILES)
        self.assertTrue((request / 'proton-refresh').is_file())

    def test_warm_prefix_needs_refresh_only_for_missing_windows_copies(self):
        for target, contents in self.targets.items():
            target.write_bytes(contents)
        for missing in (None, *self.targets):
            with self.subTest(missing=missing):
                if missing:
                    missing.unlink()
                request = self.state / ('request-' + (missing.name if missing else 'warm'))
                request.mkdir(mode=0o700)
                variables = BASE.copy()
                self.prepare(self.state, request, self.home, {'nativeSyscalls': True}, variables)
                self.assertEqual(variables, {**BASE, **GUEST})
                self.assertEqual((request / 'proton-refresh').is_file(), missing is not None)
                if missing:
                    self.assertFalse(os.path.lexists(missing))
                    missing.write_bytes(self.targets[missing])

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

    def test_foreign_windows_files_block_refresh_even_if_other_copies_are_missing(self):
        for target in self.targets:
            target.write_bytes(b'keep existing file')
            with self.subTest(conflict=target):
                self.assert_rejected()
                self.assertEqual(target.read_bytes(), b'keep existing file')
            target.unlink()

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
