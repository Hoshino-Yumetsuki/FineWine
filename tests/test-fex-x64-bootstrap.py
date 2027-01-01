#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run wine-session.sh with a synthetic home and stub Wine commands, never FEX or Wine."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SESSION = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/wine-session.sh'
NORMAL = 'winemenubuilder.exe=d;winedbg.exe=d'
BOOT = NORMAL + ';mscoree,mshtml='
WINE = r'''
case "$1" in
    cmd.exe|wineboot.exe)
        printf '%s|%s\n' "$*" "$WINEDLLOVERRIDES" >> "$HOME/calls"
        # Like wineboot, the timestamp can advance before installation fails.
        if [ "$MODE" != stale ]; then
            printf '%s\r\n' "$MTIME" > "$WINEPREFIX/.update-timestamp"
        fi
        if [ "$MODE" = fail ]; then exit 23; fi
        printf 'registry\n' > "$WINEPREFIX/system.reg"
        windows=$WINEPREFIX/drive_c/windows
        touch "$windows/system32/kernel32.dll"
        if [ -n "${PROTON_EAC_RUNTIME:-}" ]; then
            mkdir -p "$windows/syswow64"
            printf 'amd64\n' > "$windows/system32/easyanticheat.dll"
            printf 'amd64\n' > "$windows/system32/easyanticheat_x64.dll"
            if [ "$MODE" != incomplete ]; then
                printf 'i386\n' > "$windows/syswow64/easyanticheat_x86.dll"
            fi
        fi
        ;;
    'C:\windows\system32\fex-x64-launch.exe')
        printf 'app|%s\n' "$WINEDLLOVERRIDES" >> "$HOME/calls" ;;
    *) exit 99 ;;
esac
'''
SERVER = r'''
printf 'server %s|%s\n' "$1" "$WINEDLLOVERRIDES" >> "$HOME/calls"
if [ "$MODE" = wait-fail ] && [ "$1" = -w ]; then exit 24; fi
'''


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.prefix = self.home / 'private prefix'
        self.stamp = self.prefix / '.update-timestamp'
        self.ready = self.prefix / '.finewine-ready'
        self.windows = self.prefix / 'drive_c/windows'
        (self.windows / 'system32').mkdir(parents=True)
        self.refresh = self.home / 'request/proton-refresh'
        self.refresh.parent.mkdir()
        devices = self.prefix / 'dosdevices'
        devices.mkdir()
        (devices / 'c:').symlink_to('../drive_c')
        (devices / 'z:').symlink_to('/')  # readlink only, never traversed
        self.inf = self.home / 'wine.inf'
        self.inf.touch()
        os.utime(self.inf, (1700000000, 1700000000))
        self.bin = self.home / 'bin'
        self.bin.mkdir()
        (self.bin / 'probe.exe').touch()
        # Translate only the guest's absolute paths and GNU stat syntax.
        self.script = (SESSION.read_text().replace('/opt/finewine/', '"$HOME/bin"/')
                       .replace('/request/', '"$HOME/request"/'))
        flags = '-f %m' if sys.platform == 'darwin' else '-c %Y'
        links = '-f %l' if sys.platform == 'darwin' else '-c %h'
        stat = f'''if [ "$1 $2" = '-c %h' ]; then exec /usr/bin/stat {links} "$3"; fi
[ "$*" = '-c %Y /opt/wine/share/wine/wine.inf' ] || exit 98
exec /usr/bin/stat {flags} "$HOME/wine.inf"\n'''
        for name, code in [('wine', WINE), ('wineserver', SERVER), ('stat', stat)]:
            tool = self.bin / name
            tool.write_text('#!/bin/sh\nset -eu\n' + code)
            tool.chmod(0o700)

    def session(self, mode='ok', status=0, overrides=NORMAL, proton=False):
        calls = self.home / 'calls'
        calls.write_text('')
        env = dict(PATH=f'{self.bin}:/usr/bin:/bin', HOME=str(self.home), WINEPREFIX=str(self.prefix),
                   WINEDLLOVERRIDES=overrides, MTIME=str(int(self.inf.stat().st_mtime)), MODE=mode)
        if proton:
            env['PROTON_EAC_RUNTIME'] = '/request/proton-eac'
        shell = '/bin/dash' if Path('/bin/dash').is_file() else '/bin/sh'
        result = subprocess.run([shell, '-s'], input=self.script, text=True, env=env,
                                cwd=self.home, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, status, result.stderr)
        return calls.read_text().splitlines()

    boot = [f'cmd.exe /d /c exit 0|{BOOT}', f'server -w|{NORMAL}']
    update = [f'wineboot.exe --update --restart|{BOOT}', f'server -w|{NORMAL}']
    launch = [f'server -p0|{NORMAL}', f'app|{NORMAL}', f'server -w|{NORMAL}']

    def test_first_boot_then_normal_launch(self):
        self.assertEqual(self.session(), self.boot + self.launch)
        self.assertTrue(self.ready.is_file())
        self.assertEqual(self.session(), self.launch)

    def test_replaced_runtime_restores_explicit_dotnet_policy(self):
        self.session()
        os.utime(self.inf, (1750000000, 1750000000))
        policy = NORMAL + ';mscoree=n,b'
        self.assertEqual(self.session(overrides=policy),
                         [call.replace(NORMAL, policy) for call in self.boot + self.launch])
        self.assertEqual(self.stamp.read_bytes(), b'1750000000\r\n')
        self.assertEqual(self.session(overrides=policy), [call.replace(NORMAL, policy) for call in self.launch])

    def test_upgrade_downgrade_and_missing_stamp(self):
        self.session()
        for stamp in (b'1699999999\r\n', b'1700000001\n', b'bad', b'', None):
            with self.subTest(stamp=stamp):
                if stamp is None:
                    self.stamp.unlink()
                else:
                    self.stamp.write_bytes(stamp)
                self.assertEqual(self.session(), self.boot + self.launch)
                self.assertEqual(self.session(), self.launch)

    def test_current_or_wine_disabled_stamp_is_untouched(self):
        self.session()
        for stamp in (b'1700000000\n', b'1700000000\r\n', b'1700000000', b'disable\r\n'):
            with self.subTest(stamp=stamp):
                self.stamp.write_bytes(stamp)
                self.assertEqual(self.session(), self.launch)
                self.assertEqual(self.stamp.read_bytes(), stamp)

    def test_failed_upgrade_never_launches_or_leaves_ready(self):
        self.session()
        for mode, code in [('stale', 4), ('fail', 23), ('wait-fail', 24)]:
            with self.subTest(mode=mode):
                self.stamp.write_bytes(b'123\r\n')
                self.assertEqual(self.session(mode, code), self.boot)
                self.assertFalse(self.ready.exists())
                retry = self.boot if mode == 'stale' else self.update
                self.assertEqual(self.session(), retry + self.launch)
                self.assertEqual(self.session(), self.launch)

    def test_proton_refreshes_current_prefix_once(self):
        self.session()
        self.refresh.touch()
        self.assertEqual(self.session(proton=True), self.update + self.launch)
        self.assertTrue(self.ready.is_file())
        # The next request has all three DLLs and no refresh marker.
        self.refresh.unlink()
        self.assertEqual(self.session(proton=True), self.launch)

    def test_proton_uses_one_boot_for_fresh_stale_and_interrupted_prefixes(self):
        self.refresh.touch()
        self.assertEqual(self.session(proton=True), self.boot + self.launch)
        x86 = self.windows / 'syswow64/easyanticheat_x86.dll'
        x86.unlink()
        self.stamp.write_bytes(b'123\r\n')
        self.assertEqual(self.session(proton=True), self.boot + self.launch)
        x86.unlink()
        self.ready.unlink()
        self.assertEqual(self.session(proton=True), self.update + self.launch)

    def test_proton_refuses_refresh_when_wine_updates_are_disabled(self):
        self.session(proton=True)
        self.stamp.write_bytes(b'disable-by-user\r\n')
        self.assertEqual(self.session(proton=True), self.launch)
        (self.windows / 'system32/easyanticheat.dll').unlink()
        self.refresh.touch()
        self.assertEqual(self.session(status=4, proton=True), [])
        self.assertTrue(self.ready.is_file())
        self.ready.unlink()
        self.assertEqual(self.session(status=4, proton=True), [])
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.stamp.read_bytes(), b'disable-by-user\r\n')

    def test_proton_retries_failed_and_partial_installations(self):
        self.session()
        self.refresh.touch()
        for mode, status in [('fail', 23), ('incomplete', 4), ('wait-fail', 24)]:
            with self.subTest(mode=mode):
                self.assertEqual(self.session(mode, status, proton=True), self.update)
                self.assertFalse(self.ready.exists())
        # The files landed before the server wait failed. Readiness still
        # requires another successful boot, even without a new refresh request.
        self.refresh.unlink()
        self.assertEqual(self.session(proton=True), self.update + self.launch)
        self.assertEqual(self.session(proton=True), self.launch)

    def test_proton_rechecks_dlls_before_warm_launch(self):
        for name, damage in [
            ('system32/easyanticheat.dll', Path.touch),
            ('system32/easyanticheat_x64.dll', Path.mkdir),
            ('syswow64/easyanticheat_x86.dll', lambda dll: dll.symlink_to(self.stamp)),
            ('system32/easyanticheat_x64.dll', lambda dll: os.link(self.stamp, dll)),
        ]:
            with self.subTest(name=name):
                self.session(proton=True)
                dll = self.windows / name
                dll.unlink()
                damage(dll)
                self.assertEqual(self.session(status=4, proton=True), [])
                self.assertFalse(self.ready.exists())
                if dll.is_dir():
                    dll.rmdir()
                else:
                    dll.unlink()

    def test_proton_rejects_linked_system_directory(self):
        self.session(proton=True)
        wow64 = self.windows / 'syswow64'
        wow64.rename(self.windows / 'elsewhere')
        wow64.symlink_to('elsewhere')
        self.assertEqual(self.session(status=4, proton=True), [])
        self.assertFalse(self.ready.exists())

    def test_reject_link_without_reading_or_replacing_it(self):
        self.stamp.symlink_to(self.inf)
        self.assertEqual(self.session(status=4), [])
        self.assertTrue(self.stamp.is_symlink())
        self.assertEqual(self.inf.read_bytes(), b'')


if __name__ == '__main__':
    unittest.main()
