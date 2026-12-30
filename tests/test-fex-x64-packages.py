# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests of the Voile pin, selection, and extraction boundaries."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import tarfile
import tempfile
from threading import Barrier
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
packages = runpy.run_path(str(REPO / 'scripts/fex-x64/packages.py'))
VERSION = 'v26.3.0-29.beta2'
ROOT = 'voile-' + VERSION
ARCHIVE = ROOT + '.tar.xz'
WINE = 'opt/wine-devel'
UNIX = 'lib/wine/x86_64-unix'
PE = 'lib/wine/x86_64-windows'
DXMT = 'graphics/dxmt-native.framework'
MANIFEST = json.dumps({'version': VERSION, 'contract': 1, 'linux': {'fex': 'test'}}).encode()
ALIASES = {
    'linux/wine/bin/wine': '../lib/wine/x86_64-unix/wine',
    f'linux/wine/{UNIX}/wine-preloader': 'wine64-preloader',
    f'linux/wine/{UNIX}/wine64': 'wine',
}


def fixture():
    files = {
        'runtime.json': MANIFEST,
        'licenses/wine.txt': b'Wine',
        'licenses/linux/lock.json': b'{}',
        'licenses/linux/virglrenderer.txt': b'Neptune',
        'linux/root/usr/share/doc/libc6/copyright': b'libc notice',
        'linux/root/usr/bin/dash': b'shell',
        'linux/root/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2': b'ELF loader',
        'linux/root/usr/lib/x86_64-linux-gnu/libc.so.6': b'libc',
        'linux/root/usr/share/fontconfig/conf.avail/font.conf': b'font settings',
        'linux/wine/bin/wineserver': b'wineserver',
        'linux/wine/share/wine/wine.inf': b'Wine',
        'linux/graphics/bin/virgl_test_server': b'arm64',
        'linux/graphics/libexec/virgl_render_server': b'arm64',
        'linux/graphics/lib/libepoxy.0.dylib': b'arm64',
        'linux/graphics/lib/libvirglrenderer.1.dylib': b'arm64',
        f'linux/{DXMT}/Versions/A/dxmt-native': b'DXMT',
        'linux/windows/d3d11.dll': b'd3d11',
        'linux/windows/dxgi.dll': b'dxgi',
    }
    for name in ('wine', 'wine64-preloader', 'ntdll.so', 'wineobelisk.so', 'nptunix.so'):
        files[f'linux/wine/{UNIX}/{name}'] = name.encode()
    for name in ('ntdll.dll', 'kernel32.dll', 'wineboot.exe', 'wineobelisk.drv', 'nptunix.dll'):
        files[f'linux/wine/{PE}/{name}'] = name.encode()
    links = {
        **ALIASES,
        'linux/root/bin': 'usr/bin',
        'linux/root/lib64': 'usr/lib64',
        'linux/root/usr/bin/sh': 'dash',
        'linux/root/usr/lib64/ld-linux-x86-64.so.2': '../lib/x86_64-linux-gnu/ld-linux-x86-64.so.2',
        'linux/root/etc/fonts/conf.d/font.conf': '../../../usr/share/fontconfig/conf.avail/font.conf',
        f'linux/{DXMT}/Versions/Current': 'A',
        f'linux/{DXMT}/dxmt-native': 'Versions/Current/dxmt-native',
    }
    # Links deliberately precede the real files, as they can in a release.
    return {**{name: (tarfile.SYMTYPE, target) for name, target in links.items()}, **files}


def archive_bytes(entries):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:xz', preset=0) as tar:
        for name, value in entries:
            info = tarfile.TarInfo(name)
            info.mode = 0o6755
            if isinstance(value, bytes):
                info.size = len(value)
                tar.addfile(info, io.BytesIO(value))
            else:
                info.type, info.linkname = value
                tar.addfile(info)
    return buf.getvalue()


class PackageTests(unittest.TestCase):
    def setUp(self):
        build = REPO / 'build'
        build.mkdir(exist_ok=True)
        scratch = tempfile.TemporaryDirectory(dir=build, prefix='voile-pkg-test.')
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.cache = self.root / 'cache'
        self.cache.mkdir()
        self.cached = self.cache / ARCHIVE
        self.out = self.root / 'out'
        self.build = packages['build']
        self.marker = self.root / 'outside'
        self.marker.write_bytes(b'untouched')

    def stage(self, contents, extra=()):
        entries = [(f'{ROOT}/{name}', value) for name, value in contents.items()]
        blob = archive_bytes(entries + list(extra))
        self.cached.write_bytes(blob)
        pin = dict(packages['load_lock'](), size=len(blob), sha256=hashlib.sha256(blob).hexdigest())
        with patch.dict(self.build.__globals__, load_lock=lambda: pin), patch('subprocess.run') as download:
            self.build(self.cache, self.out)
            download.assert_not_called()

    def rejected(self, contents, extra=()):
        with self.assertRaises((ValueError, OSError, RuntimeError)):
            self.stage(contents, extra)
        self.assertFalse(os.path.lexists(self.out))
        self.assertEqual(self.marker.read_bytes(), b'untouched')

    def test_release_pin(self):
        pin = packages['load_lock']()
        self.assertEqual(pin['version'], VERSION)
        self.assertEqual(pin['url'], f'https://github.com/Zagrios/Voile/releases/download/{VERSION}/{ARCHIVE}')
        self.assertEqual(pin['size'], 605157348)
        self.assertEqual(pin['sha256'], '6c145c9ff3ddfbeee2a39b45532ad9477173b3a8e8484f647a7b3b32de28a499')
        lock = self.root / 'lock.json'
        for change in ({'url': 'http://example.org/' + ARCHIVE}, {'version': 'latest'},
                       {'sha256': 'not a digest'}, {'size': -1}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                lock.write_text(json.dumps({**pin, **change}))
                packages['load_lock'](lock)

    def test_selected_tree_and_original_links(self):
        items = fixture()
        for name in ('bin/wine', 'arm64/bin/wine', 'linux/guest/steam-hostpid.so', 'linux/engine/fexdarwin-run',
                     'linux/steam/linux64/steamclient.so', 'linux/root/etc/ld.so.preload', 'linux/root/usr/bin/xdg-open',
                     'linux/root/usr/bin/wine-stable', 'linux/root/usr/lib/wine/wineserver',
                     'linux/root/usr/lib/x86_64-linux-gnu/wine/i386-windows/zlib1.dll',
                     'linux/root/usr/lib/x86_64-linux-gnu/wine/x86_64-windows/ntdll.dll',
                     'linux/root/usr/lib/x86_64-linux-gnu/libvulkan_virtio.so', 'linux/root/usr/bin/qemu',
                     'linux/wine/lib/wine/i386-windows/ntdll.dll', 'linux/wine/lib/wine/aarch64-windows/ntdll.dll',
                     f'linux/wine/{PE}/steam.exe', f'linux/wine/{PE}/lsteamclient.dll', f'linux/wine/{PE}/xgameruntime.dll',
                     f'linux/wine/{UNIX}/lsteamclient.so', f'linux/wine/{UNIX}/xgameruntime.so',
                     'linux/graphics/x86_64/bin/virgl_test_server', 'linux/graphics/lib/unrelated.dylib',
                     'linux/windows/d3d12.dll', 'linux/windows/subdir/dxgi.dll', 'licenses/steam_helper.txt'):
            items[name] = b'forbidden'
        items['linux/steam/steamclient.dll'] = (tarfile.SYMTYPE, '../../steam/steamclient.dll')
        self.stage(items)
        self.assertEqual({f.name for f in self.out.iterdir()}, {'sysroot', 'graphics', 'licenses'})
        for p in self.out.rglob('*'):
            if p.is_symlink():
                self.assertTrue(p.resolve(strict=True).is_relative_to(self.out.resolve()))
            elif p.is_file():
                self.assertNotEqual(p.read_bytes(), b'forbidden', p)
                self.assertFalse(p.stat().st_mode & 0o6000)
        # Even a complete legacy Wine + PE package cannot populate the new runtime.
        self.assertFalse((self.out / 'opt').exists())
        self.assertFalse((self.out / 'windows').exists())
        self.assertEqual((self.out / DXMT / 'dxmt-native').read_bytes(), b'DXMT')
        self.assertEqual((self.out / 'sysroot/bin/sh').read_bytes(), b'shell')
        self.assertEqual((self.out / 'sysroot/etc/fonts/conf.d/font.conf').read_bytes(), b'font settings')
        self.assertEqual((self.out / 'licenses/voile/source.json').read_bytes(), MANIFEST)
        self.assertFalse(os.access(self.out / 'licenses/voile/source.json', os.X_OK))
        self.assertEqual((self.out / 'licenses/voile/debian/libc6/copyright').read_bytes(), b'libc notice')
        self.assertEqual((self.out / 'licenses/voile/linux/virglrenderer.txt').read_bytes(), b'Neptune')

    def test_reject_member_escape_and_duplicate_names(self):
        for name in (str(self.marker), f'{ROOT}/linux/root/usr/bin/../../../../outside',
                     f'{ROOT}/linux/root/etc//hosts', f'{ROOT}/linux/root/etc/./hosts',
                     f'{ROOT}/linux/root/etc/..\\outside', 'wrong-root/linux/windows/dxgi.dll',
                     f'{ROOT}/linux/graphics/bin/virgl_test_server', f'{ROOT}/linux/root/usr/lib/x86_64-linux-gnu/LIBC.SO.6'):
            with self.subTest(name=name):
                self.rejected(fixture(), [(name, b'overwrite')])

    def test_only_exact_dxmt_aliases(self):
        for name in (f'linux/{DXMT}/Versions/Current', f'linux/{DXMT}/dxmt-native'):
            for replacement in (b'not a link', (tarfile.SYMTYPE, '../../../outside'), (tarfile.SYMTYPE, 'other')):
                with self.subTest(name=name, replacement=replacement):
                    self.rejected({**fixture(), name: replacement})
        self.rejected({**fixture(), 'linux/graphics/lib/libepoxy.0.dylib': (tarfile.SYMTYPE, 'other')})

    def test_sysroot_links_cannot_escape_or_redirect_writes(self):
        name = 'linux/root/etc/fonts/link'
        for target in ('../../../outside', '../../..', str(self.marker), '../../../opt/wine-devel/bin/wine',
                       'other/../../outside', 'missing', 'link'):
            with self.subTest(target=target):
                self.rejected({**fixture(), name: (tarfile.SYMTYPE, target)})
        for first in (True, False):
            pair = [(name, (tarfile.SYMTYPE, '../../usr/bin')), (name + '/injected', b'bad')]
            self.rejected({**fixture(), **dict(pair if first else reversed(pair))})

    def test_hardlinks_special_files_missing_and_inconsistent_payloads(self):
        for kind in (tarfile.LNKTYPE, tarfile.FIFOTYPE, tarfile.CHRTYPE, tarfile.BLKTYPE):
            with self.subTest(kind=kind):
                self.rejected({**fixture(), 'linux/graphics/bin/virgl_test_server': (kind, str(self.marker))})
        for missing in ('runtime.json', 'linux/root/usr/bin/dash', 'linux/graphics/bin/virgl_test_server', 'licenses/wine.txt'):
            items = fixture()
            del items[missing]
            self.rejected(items)
        self.rejected({**fixture(), 'runtime.json': b'{"version":"other", "contract":1}'})

    def test_header_cache_corruption_fails_before_extraction(self):
        for name in packages['load_lock']()['headers']:
            (self.cache / name).write_bytes(b'not a Debian archive')
        with patch('subprocess.run') as run, self.assertRaises(ValueError):
            self.build(self.cache, self.out, dev=True)
        run.assert_not_called()
        self.assertFalse(self.out.exists())

    def test_cache_integrity_symlink_and_existing_output(self):
        pin = dict(packages['load_lock'](), size=3, sha256=hashlib.sha256(b'xz!').hexdigest())
        with patch.dict(self.build.__globals__, load_lock=lambda: pin), patch('subprocess.run') as download:
            for bad in (b'bad', b'wrong size'):
                self.cached.write_bytes(bad)
                with self.assertRaises(ValueError):
                    self.build(self.cache, self.out)
                self.assertFalse(self.out.exists())
                self.assertEqual(self.cached.read_bytes(), bad)
            self.cached.unlink()
            self.cached.symlink_to(self.marker)
            with self.assertRaises(OSError):
                self.build(self.cache, self.out)
            self.assertFalse(self.out.exists())
            download.assert_not_called()
        self.out.symlink_to(self.cache, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.build(self.cache, self.out)
        self.out.unlink()
        self.out.mkdir()
        (self.out / 'keep').write_bytes(b'keep')
        with self.assertRaises(FileExistsError):
            self.build(self.cache, self.out)
        self.assertEqual((self.out / 'keep').read_bytes(), b'keep')

    def test_cache_cannot_overlap_output_or_redirect_extraction(self):
        link = self.root / 'alias'
        link.symlink_to(self.cache, target_is_directory=True)
        for cache, out in [(link, self.out), (self.cache, self.cache / 'subdir'),
                           (self.out / 'cache', self.out), (self.out, self.out)]:
            with self.subTest(cache=cache, output=out), self.assertRaises(ValueError):
                self.build(cache, out)
        self.assertFalse(self.out.exists())
        self.assertEqual(list(self.cache.iterdir()), [])

    def test_failed_download_is_not_published(self):
        def download(command, check):
            command[command.index('-o') + 1].write_bytes(b'bad')

        with patch('subprocess.run', side_effect=download), self.assertRaises(ValueError):
            self.build(self.cache, self.out)
        self.assertEqual(list(self.cache.iterdir()), [])
        self.assertFalse(self.out.exists())

    def test_concurrent_cache_publication_and_private_snapshot(self):
        ready = Barrier(2, timeout=10)
        pin = dict(packages['load_lock'](), size=3, sha256=hashlib.sha256(b'xz!').hexdigest())

        def download(command, check):
            self.assertEqual(command[-1], pin['url'])
            partial = command[command.index('-o') + 1]
            partial.write_bytes(b'x')
            self.assertFalse(self.cached.exists())
            ready.wait()
            partial.write_bytes(b'xz!')

        copies = [io.BytesIO(), io.BytesIO()]
        with patch('subprocess.run', side_effect=download), ThreadPoolExecutor(2) as pool:
            list(pool.map(lambda private: packages['fetch'](pin, self.cache, private), copies))
        self.assertEqual(list(self.cache.iterdir()), [self.cached])
        self.assertEqual(self.cached.read_bytes(), b'xz!')
        self.cached.write_bytes(b'bad')
        self.assertEqual([copy.read() for copy in copies], [b'xz!', b'xz!'])


if __name__ == '__main__':
    unittest.main(buffer=True)
