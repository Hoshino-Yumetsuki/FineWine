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
TRACE = r'''
record() {
    printf '%s|%s%s%s\n' "$1" "$WINEDLLOVERRIDES" \
        "${PROTON_EAC_RUNTIME+|$PROTON_EAC_RUNTIME}" "${WINEDLLPATH+|$WINEDLLPATH}" >> "$HOME/calls"
}
'''
WINE = TRACE + r'''
detach_dll() {
    dll=$WINEPREFIX/drive_c/windows/syswow64/easyanticheat_x86.dll
    mv "$dll" "$dll.mounted"
    cp "$dll.mounted" "$dll"
}
case "$1" in
    cmd.exe|wineboot.exe)
        record "$*"
        if [ "$MODE" = repair-restart-fail ] && [ "$*" = 'wineboot.exe --restart' ]; then exit 26; fi
        if [ ! -d "$WINEPREFIX" ]; then
            mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/dosdevices"
            ln -s ../drive_c "$WINEPREFIX/dosdevices/c:"
            ln -s / "$WINEPREFIX/dosdevices/z:"
        fi
        # Like wineboot, the timestamp can advance before installation fails.
        if [ "$MODE" != stale ]; then
            printf '%s\r\n' "$MTIME" > "$WINEPREFIX/.update-timestamp"
        fi
        if [ "$MODE" = fail ]; then exit 23; fi
        printf 'registry\n' > "$WINEPREFIX/system.reg"
        windows=$WINEPREFIX/drive_c/windows
        touch "$windows/system32/kernel32.dll"
        if [ "$MODE" = detach ]; then detach_dll; fi
        ;;
    regedit.exe)
        record "$*"
        if [ "$MODE" = import-fail ]; then exit 25; fi
        if [ "$MODE" = detach-regedit ]; then detach_dll; fi
        ;;
    'C:\windows\system32\fex-x64-launch.exe')
        printf '%s\n' "$@" > "$HOME/launch-arguments"
        record app ;;
    *) exit 99 ;;
esac
'''
SERVER = TRACE + r'''
record "server $1"
if [ "$MODE" = start-fail ] && [ "$1" = -p0 ]; then exit 22; fi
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
        self.runtime = self.home / 'request/proton-eac'
        self.dllpath = f'{self.runtime}/v2/lib32:{self.runtime}/v2/lib64'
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
        # Translate guest paths and GNU stat syntax. Only the exact fixture
        # inodes registered below report their bound file's identity.
        self.script = (SESSION.read_text().replace('/opt/finewine/', '"$HOME/bin"/')
                       .replace('/request', '"$HOME/request"')
                       .replace('/result/', '"$HOME/result"/'))
        if sys.platform == 'darwin':
            # The registry fixture uses only regular files as destinations.
            self.script = (self.script.replace('cp --remove-destination ', 'cp ')
                           .replace('mv -fT ', 'mv -f '))
        flags = '-f %m' if sys.platform == 'darwin' else '-c %Y'
        identity = '-f %l:%d:%i' if sys.platform == 'darwin' else '-c %h:%d:%i'
        stat = f'''if [ "$1 $2" = '-c %h:%d:%i' ]; then
    id=$(/usr/bin/stat {identity} "$3")
    if [ -f "$HOME/binds/$id" ]; then read -r id < "$HOME/binds/$id"; fi
    echo "$id"
    exit
fi
[ "$*" = '-c %Y /opt/wine/share/wine/wine.inf' ] || exit 98
exec /usr/bin/stat {flags} "$HOME/wine.inf"\n'''
        for name, code in [('wine', WINE), ('wineserver', SERVER), ('stat', stat)]:
            tool = self.bin / name
            tool.write_text('#!/bin/sh\nset -eu\n' + code)
            tool.chmod(0o700)

    def mount_runtime(self):
        def identity(path):
            info = path.stat()
            return f'{info.st_nlink}:{info.st_dev}:{info.st_ino}'

        # Model file binds without privileges or hard links. A replacement
        # file has its own inode, even if it contains exactly the same bytes.
        binds = self.home / 'binds'
        binds.mkdir()
        for lib, system, name in [
            ('lib64', 'system32', 'easyanticheat.dll'),
            ('lib64', 'system32', 'easyanticheat_x64.dll'),
            ('lib32', 'syswow64', 'easyanticheat_x86.dll'),
        ]:
            source = self.runtime / 'v2' / lib / name
            mounted = self.windows / system / name
            source.parent.mkdir(parents=True, exist_ok=True)
            mounted.parent.mkdir(exist_ok=True)
            source.write_bytes(name.encode())
            mounted.write_bytes(source.read_bytes())
            (binds / identity(mounted)).write_text(identity(source) + '\n')

    def request_registry(self):
        request = self.home / 'request'
        request.mkdir(exist_ok=True)
        (request / 'fonts.list').touch()
        (request / 'fonts.reg').touch()
        (request / 'registry-owner').write_bytes(b'new names')
        (request / 'font-id').write_bytes(b'new fonts')

    def session(self, mode='ok', status=0, overrides=NORMAL, proton=False, dllpath=None):
        calls = self.home / 'calls'
        calls.write_text('')
        env = dict(PATH=f'{self.bin}:/usr/bin:/bin', HOME=str(self.home), WINEPREFIX=str(self.prefix),
                   WINEDLLOVERRIDES=overrides, MTIME=str(int(self.inf.stat().st_mtime)), MODE=mode)
        if proton:
            env.update(PROTON_EAC_RUNTIME=str(self.runtime), WINEDLLPATH=self.dllpath)
        if dllpath is not None:
            env['WINEDLLPATH'] = dllpath
        shell = '/bin/dash' if Path('/bin/dash').is_file() else '/bin/sh'
        result = subprocess.run([shell, '-s'], input=self.script, text=True, env=env,
                                cwd=self.home, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, status, result.stderr)
        return calls.read_text().splitlines()

    boot = [f'cmd.exe /d /c exit 0|{BOOT}', f'server -w|{NORMAL}']
    update = [f'wineboot.exe --update --restart|{BOOT}', f'server -w|{NORMAL}']
    prepare_restart = [f'server -p0|{NORMAL}', f'wineboot.exe --restart|{BOOT}', f'server -w|{NORMAL}']
    prepare_repair = [f'server -p0|{NORMAL}', *update, *prepare_restart]
    registry_import = [fr'regedit.exe /S Z:\request\fonts.reg|{NORMAL}', f'server -w|{NORMAL}']
    launch = [f'server -p0|{NORMAL}', f'app|{NORMAL}', f'server -w|{NORMAL}']

    def test_checked_app_id_is_an_argument_only_after_the_last_bootstrap(self):
        app = self.home / 'request/steam-app-id'
        app.parent.mkdir(exist_ok=True)
        args = self.home / 'launch-arguments'
        app.write_text('42\n')
        calls = self.session()
        self.assertTrue(all('42' not in line for line in calls))
        self.assertEqual(args.read_text().splitlines()[-2:], ['--steam-app-id', '42'])
        app.unlink()
        self.session()
        self.assertNotIn('--steam-app-id', args.read_text())
        for value in ('00', '0', '4294967296', '228980', '99999999999999999999999999', '123 --bad'):
            app.write_text(value + '\n')
            args.unlink(missing_ok=True)
            self.session(status=4)
            self.assertFalse(args.exists())

    def test_prepare_avoids_double_install_and_drains_the_registry_before_exit(self):
        self.request_registry()
        (self.home / 'request/prepare').touch()
        (self.home / 'result').mkdir()
        self.prefix.rename(self.home / 'unused')
        cold = [f'wineboot.exe --restart|{BOOT}', f'server -w|{NORMAL}']
        setup = [f'server -p0|{NORMAL}', *self.registry_import]
        self.assertEqual(self.session(), cold + setup)
        self.assertTrue(self.ready.is_file())
        self.assertEqual((self.home / 'result/exit-code').read_text().strip(), '0')
        self.assertFalse((self.windows / 'system32/probe.exe').exists())
        self.ready.unlink()
        self.assertEqual(self.session(), self.prepare_repair + setup)
        self.assertEqual(self.session(), setup)

    def test_prepare_completed_prefix_installs_once_on_upgrade_and_downgrade(self):
        self.session()
        (self.home / 'request').mkdir(exist_ok=True)
        prepare = self.home / 'request/prepare'
        prepare.touch()
        (self.home / 'result').mkdir()
        for version in (1750000000, 1600000000):
            with self.subTest(version=version):
                os.utime(self.inf, (version, version))
                self.assertEqual(self.session(), self.prepare_restart)
                self.assertEqual(self.stamp.read_text().strip(), str(version))
                self.assertTrue(self.ready.is_file())
                self.assertEqual(self.session(), [])
        prepare.unlink()
        self.assertEqual(self.session(), self.launch)

    def test_prepare_failed_upgrade_retries_even_after_stamp_advanced(self):
        self.session()
        (self.home / 'request').mkdir(exist_ok=True)
        (self.home / 'request/prepare').touch()
        (self.home / 'result').mkdir()
        result = self.home / 'result/exit-code'
        for mode, code in [('start-fail', 22), ('stale', 4), ('fail', 23), ('wait-fail', 24)]:
            with self.subTest(mode=mode):
                self.stamp.write_text('123\n')
                result.unlink(missing_ok=True)
                self.session(mode, status=code)
                self.assertFalse(result.exists())
                self.assertFalse(self.ready.exists())
                self.assertEqual(self.session('repair-restart-fail', status=26), self.prepare_repair)
                self.assertFalse(result.exists())
                self.assertFalse(self.ready.exists())
                self.assertEqual(self.session(), self.prepare_repair)
                self.assertTrue(self.ready.is_file())
                self.assertEqual(result.read_text().strip(), '0')

    def test_preparation_never_publishes_failed_import(self):
        self.session()
        self.request_registry()
        (self.home / 'request/prepare').touch()
        (self.home / 'result').mkdir()
        for mode, code in [('start-fail', 22), ('import-fail', 25), ('wait-fail', 24)]:
            with self.subTest(mode=mode):
                self.session(mode, status=code)
                self.assertFalse((self.home / 'result/exit-code').exists())
                self.assertFalse((self.prefix / '.finewine-registry').exists())
                self.assertFalse((self.prefix / '.finewine-fonts').exists())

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

    @property
    def proton_launch(self):
        return [f'{call}|{self.runtime}|{self.dllpath}' for call in self.launch]

    def test_unselected_boot_keeps_inherited_dllpath(self):
        self.request_registry()
        dllpath = '/opt/custom/wine'
        self.assertEqual(self.session(dllpath=dllpath),
                         [f'{call}|{dllpath}' for call in self.boot + self.registry_import + self.launch])

    def test_proton_registry_import_isolated_until_launch(self):
        self.mount_runtime()
        self.request_registry()
        policy = NORMAL + ';mscoree=n,b'
        calls = self.boot + self.registry_import + self.proton_launch
        self.assertEqual(self.session(proton=True, overrides=policy),
                         [call.replace(NORMAL, policy) for call in calls])

    def test_proton_rechecks_mounts_before_publishing_registry(self):
        self.mount_runtime()
        self.session(proton=True)
        self.request_registry()
        owner = self.prefix / '.finewine-registry'
        fonts = self.prefix / '.finewine-fonts'
        owner.write_bytes(b'old names')
        fonts.write_bytes(b'old fonts')
        for mode, status in [('wait-fail', 24), ('detach-regedit', 4)]:
            with self.subTest(mode=mode):
                self.assertEqual(self.session(mode, status, proton=True), self.registry_import)
                self.assertEqual(owner.read_bytes(), b'old names')
                self.assertEqual(fonts.read_bytes(), b'old fonts')
                self.assertTrue(self.ready.is_file())
        dll = self.windows / 'syswow64/easyanticheat_x86.dll'
        dll.with_suffix('.dll.mounted').replace(dll)
        self.assertEqual(self.session(proton=True), self.registry_import + self.proton_launch)
        self.assertEqual(owner.read_bytes(), b'new names')
        self.assertEqual(fonts.read_bytes(), b'new fonts')

    def test_proton_selection_never_updates_a_ready_prefix(self):
        self.session()
        self.mount_runtime()
        for stamp in (b'1700000000\n', b'disable-by-user\r\n'):
            with self.subTest(stamp=stamp):
                self.stamp.write_bytes(stamp)
                self.assertEqual(self.session(proton=True), self.proton_launch)
                self.assertEqual(self.stamp.read_bytes(), stamp)
                self.assertTrue(self.ready.is_file())
        (self.windows / 'system32/easyanticheat.dll').unlink()
        self.assertEqual(self.session(status=4, proton=True), [])
        self.assertTrue(self.ready.is_file())
        self.assertEqual(self.stamp.read_bytes(), b'disable-by-user\r\n')
        self.assertEqual(self.session(), self.launch)

    def test_proton_boot_isolated_for_fresh_stale_and_interrupted_prefixes(self):
        self.mount_runtime()
        policy = NORMAL + ';mscoree=n,b'
        self.assertEqual(self.session(proton=True, overrides=policy),
                         [call.replace(NORMAL, policy) for call in self.boot + self.proton_launch])
        self.stamp.write_bytes(b'123\r\n')
        self.assertEqual(self.session(proton=True), self.boot + self.proton_launch)
        self.ready.unlink()
        self.assertEqual(self.session(proton=True), self.update + self.proton_launch)

    def test_proton_boot_failure_requires_a_successful_retry(self):
        self.mount_runtime()
        self.assertEqual(self.session('fail', 23, proton=True), self.boot)
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.session('wait-fail', 24, proton=True), self.update)
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.session(proton=True), self.update + self.proton_launch)

    def test_proton_requires_all_mounts_before_boot(self):
        self.mount_runtime()
        for name in ('system32/easyanticheat.dll', 'system32/easyanticheat_x64.dll',
                     'syswow64/easyanticheat_x86.dll'):
            with self.subTest(name=name):
                dll = self.windows / name
                bound = dll.rename(dll.with_suffix('.mounted'))
                self.assertEqual(self.session(status=4, proton=True), [])
                dll.write_bytes(bound.read_bytes())
                self.assertEqual(self.session(status=4, proton=True), [])
                bound.replace(dll)
        self.assertFalse(self.stamp.exists())
        self.assertFalse(self.ready.exists())
        self.assertEqual(self.session(status=4, proton=True, dllpath='/other'), [])

    def test_proton_rechecks_mounts_after_boot_before_launch(self):
        self.mount_runtime()
        self.assertEqual(self.session('detach', 4, proton=True), self.boot)
        dll = self.windows / 'syswow64/easyanticheat_x86.dll'
        dll.with_suffix('.dll.mounted').replace(dll)
        self.assertEqual(self.session(proton=True), self.proton_launch)

    def test_proton_rejects_hard_link_even_with_matching_identity(self):
        self.mount_runtime()
        dll = self.windows / 'system32/easyanticheat.dll'
        dll.unlink()
        os.link(self.runtime / 'v2/lib64/easyanticheat.dll', dll)
        self.assertEqual(self.session(status=4, proton=True), [])

    def test_proton_rechecks_both_files_before_warm_launch(self):
        self.mount_runtime()
        self.assertEqual(self.session(proton=True), self.boot + self.proton_launch)
        for directory in (self.windows / 'system32', self.runtime / 'v2/lib64'):
            dll = directory / 'easyanticheat_x64.dll'
            data = dll.read_bytes()
            with self.subTest(directory=directory):
                dll.write_bytes(b'')
                self.assertEqual(self.session(status=4, proton=True), [])
                dll.write_bytes(data)
                original = dll.rename(directory / 'original')
                self.assertEqual(self.session(status=4, proton=True), [])
                dll.symlink_to(original)
                self.assertEqual(self.session(status=4, proton=True), [])
                dll.unlink()
                dll.mkdir()
                self.assertEqual(self.session(status=4, proton=True), [])
                dll.rmdir()
                original.rename(dll)
                self.assertTrue(self.ready.is_file())
                self.assertEqual(self.session(proton=True), self.proton_launch)

    def test_proton_rejects_redirected_directories(self):
        self.mount_runtime()
        for directory in (self.windows / 'syswow64', self.runtime / 'v2/lib64'):
            with self.subTest(directory=directory):
                elsewhere = directory.rename(directory.with_name('elsewhere'))
                directory.symlink_to(elsewhere)
                self.assertEqual(self.session(status=4, proton=True), [])
                directory.unlink()
                elsewhere.rename(directory)

    def test_reject_link_without_reading_or_replacing_it(self):
        self.stamp.symlink_to(self.inf)
        self.assertEqual(self.session(status=4), [])
        self.assertTrue(self.stamp.is_symlink())
        self.assertEqual(self.inf.read_bytes(), b'')


if __name__ == '__main__':
    unittest.main()
