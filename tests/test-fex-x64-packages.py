# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline package-selection, cache and archive tests. No guest execution."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import io
from pathlib import Path
import runpy
import tarfile
import tempfile
from threading import Barrier
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
packages = runpy.run_path(str(REPO / 'scripts/fex-x64/packages.py'))
selection = packages['selection']
Package = packages['Package']


def sample(name='example', group='arm', graphics=False):
    return Package(group, name, 'https://example.org/example_1_arm64.deb', 3,
                   hashlib.sha256(b'deb').hexdigest(), graphics)


def filtered(pkg, *entries):
    output = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(), mode='w') as archive:
        # An entry is a filename, or a (name, type, link target) tuple.
        for item in entries:
            name, kind, link = (item, tarfile.REGTYPE, '') if isinstance(item, str) else item
            info = tarfile.TarInfo(name)
            info.type, info.linkname, info.mode = kind, link, 0o6755
            archive.addfile(info)
        data = archive.fileobj
    data.seek(0)
    with tarfile.open(fileobj=data, mode='r|') as source:
        packages['filter_payload'](source, output, pkg)
    output.seek(0)
    with tarfile.open(fileobj=output, mode='r') as result:
        return {entry.name: entry for entry in result}


class PackageTests(unittest.TestCase):
    def test_base_and_graphics_are_disjoint(self):
        base = selection(False)
        full = selection(True)
        self.assertEqual(len(base), 36)
        self.assertEqual(base, [p for p in full if not p.graphics])
        self.assertEqual(len(full), len({p.filename for p in full}))
        self.assertEqual({p.destination for p in base}, {'arm', 'x64', 'kernel', 'wine'})
        names = {(p.group, p.name) for p in base}
        self.assertTrue({('arm', 'fonts-dejavu-core'), ('arm', 'fonts-dejavu-mono'),
                         ('arm', 'fontconfig-config'), ('x64', 'libfontconfig1'), ('x64', 'libexpat1')} <= names)
        extra = {(p.group, p.name) for p in full if p.graphics}
        self.assertTrue(names.isdisjoint(extra))
        self.assertTrue({('arm', 'xserver-xorg-core'), ('arm', 'xserver-xorg-input-libinput'),
                         ('arm', 'xkb-data'), ('arm', 'x11-xkb-utils'), ('x64', 'libgnutls30t64'),
                         ('arm', 'fonts-droid-fallback'), ('arm', 'ca-certificates'),
                         ('x64', 'libusb-1.0-0'), ('x64', 'libgssapi-krb5-2'), ('x64', 'libkrb5-3'),
                         ('x64', 'libcom-err2'), ('x64', 'libkeyutils1'), ('x64', 'libkrb5support0'),
                         ('x64', 'libk5crypto3'), ('x64', 'libssl3t64'),
                         ('x64', 'libx11-6'), ('x64', 'libvulkan1'), ('x64', 'libudev1')} <= extra)
        self.assertFalse(any('mesa' in p.name for p in full))
        for pkg in full:
            if pkg.group == 'kernel':
                self.assertTrue(pkg.filename.startswith('arm-linux-'))
            if pkg.group == 'fex':
                self.assertEqual(pkg.destination, 'arm')
                self.assertTrue(pkg.filename.startswith('fex-'))

    def test_graphics_only_keeps_runtime_paths_and_copyright(self):
        copyright = 'usr/share/doc/example/copyright'
        arm = ['usr/lib/xorg/Xorg', 'usr/share/X11/xkb/symbols/us', 'usr/bin/xkbcomp',
               'usr/lib/aarch64-linux-gnu/libX11.so.6']
        amd = ['usr/lib/x86_64-linux-gnu/libvulkan.so.1']
        entries = [copyright, *arm, *amd, 'etc/unrelated.conf', 'usr/bin/other',
                   'usr/lib/aarch64-linux-gnu/dri/swrast_dri.so', 'usr/lib/x86_64-linux-gnu/gbm/dri_gbm.so']
        for arch, wanted in [('arm', arm), ('x64', amd)]:
            pkg = sample(group=arch, graphics=True)
            self.assertEqual(set(filtered(pkg, *entries)), {copyright, *wanted})
            with self.assertRaisesRegex(ValueError, 'copyright'):
                filtered(pkg, *wanted)
            with self.assertRaisesRegex(ValueError, 'no graphics payload'):
                filtered(pkg, copyright)

    def test_util_linux_and_font_links(self):
        keep = {'usr/bin/setpriv', 'usr/share/doc/util-linux/copyright'}
        result = filtered(sample('util-linux'), *keep, 'usr/bin/su', 'usr/bin/mount')
        self.assertEqual(set(result), keep)
        self.assertEqual(result['usr/bin/setpriv'].mode, 0o755)
        link = 'etc/fonts/conf.d/test.conf'
        target = '/usr/share/fontconfig/conf.avail/test.conf'
        result = filtered(sample(), (link, tarfile.SYMTYPE, target))
        self.assertEqual(result[link].linkname, '../../..' + target)

    def test_graphics_font_and_ca_paths_are_package_specific(self):
        font = 'usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf'
        config = 'etc/ca-certificates.conf'
        cert = 'usr/share/ca-certificates/mozilla/NetLock_=Főtanúsítvány.crt'
        entries = [font, config, cert, 'usr/share/fonts-droid-fallback/truetype/DroidSansFallback.ttf',
                   'usr/share/doc/ca-certificates/examples/ca-certificates-local/local/Local_Root_CA.crt',
                   'usr/share/ca-certificates/mozilla/nested/unwanted.crt', 'usr/sbin/update-ca-certificates',
                   'etc/fonts/conf.d/65-droid-sans-fallback.conf', 'etc/ssl/certs/ca-certificates.crt']
        for name, wanted in [('fonts-droid-fallback', {font}), ('ca-certificates', {config, cert})]:
            pkg = sample(name, graphics=True)
            notice = f'usr/share/doc/{name}/copyright'
            self.assertEqual(set(filtered(pkg, notice, *entries)), {notice, *wanted})
            with self.assertRaisesRegex(ValueError, 'regular file'):
                filtered(pkg, notice, (next(iter(wanted)), tarfile.SYMTYPE, 'other'))

    def test_reject_outside_paths_links_and_special_files(self):
        for entry in ['../out', '/out', 'etc/../../out', ('usr/lib/a', tarfile.SYMTYPE, '../../../out'),
                      ('a', tarfile.SYMTYPE, '/out'), ('a/b', tarfile.SYMTYPE, 'link/../out'),
                      ('a', tarfile.LNKTYPE, 'b'), ('a', tarfile.FIFOTYPE, '')]:
            with self.subTest(entry=entry), self.assertRaises(ValueError):
                filtered(sample(), entry)


class CertificateTests(unittest.TestCase):
    def setUp(self):
        build = REPO / 'build'
        build.mkdir(exist_ok=True)
        scratch = tempfile.TemporaryDirectory(dir=build, prefix='fex-ca-test.')
        self.addCleanup(scratch.cleanup)
        self.arm = Path(scratch.name)
        self.certs = self.arm / 'usr/share/ca-certificates/mozilla'
        self.certs.mkdir(parents=True)
        self.config = self.arm / 'etc/ca-certificates.conf'
        self.config.parent.mkdir()
        self.bundle = self.arm / 'etc/ssl/certs/ca-certificates.crt'
        self.pem = b'-----BEGIN CERTIFICATE-----\nYWJj\n-----END CERTIFICATE-----'
        (self.certs / 'A.crt').write_bytes(self.pem)
        (self.certs / 'B.crt').write_bytes(self.pem.replace(b'YWJj', b'ZGVm') + b'\n')
        (self.certs / 'unlisted.crt').write_bytes(b'not selected')

    def test_system_config_exclusions_override_positives_in_either_order(self):
        self.config.write_text('# Ubuntu\nmozilla/A.crt\n!mozilla/B.crt\nmozilla/B.crt\n'
                               'mozilla/A.crt\nmozilla/unlisted.crt\n!mozilla/unlisted.crt\n\n')
        packages['build_ca_bundle'](self.arm, None)
        self.assertEqual(self.bundle.read_bytes(), self.pem + b'\n')

    def test_fresh_install_uses_literal_control_list_not_a_directory_glob(self):
        @contextmanager
        def control(deb, part):
            self.assertEqual(part, 'control')
            data = io.BytesIO()
            script = b'exit 1\nCERTS_LIST="mozilla/B.crt, mozilla/A.crt"\n'
            with tarfile.open(fileobj=data, mode='w') as archive:
                info = tarfile.TarInfo('./config')
                info.size = len(script)
                archive.addfile(info, io.BytesIO(script))
            data.seek(0)
            with tarfile.open(fileobj=data, mode='r|') as archive:
                yield archive

        build = packages['build_ca_bundle']
        with patch.dict(build.__globals__, payload=control):
            build(self.arm, None)
        self.assertEqual(self.config.read_text(), 'mozilla/B.crt\nmozilla/A.crt\n')
        self.assertEqual(self.bundle.read_bytes(), (self.certs / 'B.crt').read_bytes() + self.pem + b'\n')

    def test_missing_unsafe_empty_and_malformed_selections_fail_closed(self):
        (self.certs / 'link.crt').symlink_to('A.crt')
        (self.certs / 'two.crt').write_bytes(self.pem + b'\n' + self.pem)
        for selection in ['# none', '!mozilla/A.crt', 'mozilla/nonexistent.crt', 'mozilla/link.crt',
                          'mozilla/../A.crt', '/mozilla/A.crt', 'mozilla/unlisted.crt', 'mozilla/two.crt']:
            self.config.write_text(selection + '\n')
            with self.subTest(selection=selection), self.assertRaises(ValueError):
                packages['build_ca_bundle'](self.arm, None)
            self.assertFalse(self.bundle.exists())


class CacheTests(unittest.TestCase):
    def setUp(self):
        build = REPO / 'build'
        build.mkdir(exist_ok=True)
        scratch = tempfile.TemporaryDirectory(dir=build, prefix='fex-pkg-test.')
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.cache = self.root / 'cache'
        self.cache.mkdir()
        self.pkg = sample()
        self.cached = self.cache / self.pkg.filename

    def test_concurrent_misses_publish_only_complete_verified_bytes(self):
        stages = [self.root / name for name in ('base', 'graphics')]
        for stage in stages:
            stage.mkdir()
        ready = Barrier(2, timeout=10)

        def download(command, check):
            partial = command[command.index('-o') + 1]
            partial.write_bytes(b'd')
            self.assertFalse(self.cached.exists())
            ready.wait()
            partial.write_bytes(b'deb')

        with patch('subprocess.run', side_effect=download), ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(lambda stage: packages['fetch'](self.pkg, self.cache, stage), stages))
        self.assertEqual(list(self.cache.iterdir()), [self.cached])
        self.assertEqual(self.cached.read_bytes(), b'deb')
        for stage in stages:
            private = stage / self.pkg.filename
            self.assertEqual(private.read_bytes(), b'deb')
            self.assertFalse(private.samefile(self.cached))

    def test_bad_download_is_not_published(self):
        def download(command, check):
            command[command.index('-o') + 1].write_bytes(b'bad')

        output = self.root / 'out'
        with patch('subprocess.run', side_effect=download), self.assertRaisesRegex(ValueError, 'SHA256'):
            packages['build']([self.pkg], self.cache, output)
        self.assertEqual(list(self.cache.iterdir()), [])
        self.assertFalse(output.exists())

    def test_wrong_size_digest_symlink_and_existing_output(self):
        output = self.root / 'out'
        for bad in (b'short or long', b'bad'):
            self.cached.write_bytes(bad)
            with self.assertRaises(ValueError):
                packages['build']([self.pkg], self.cache, output)
            self.assertFalse(output.exists())
            self.assertEqual(self.cached.read_bytes(), bad)
        self.cached.unlink()
        other = self.root / 'other.deb'
        other.write_bytes(b'deb')
        self.cached.symlink_to(other)
        with self.assertRaises(OSError):
            packages['build']([self.pkg], self.cache, output)
        self.assertFalse(output.exists())
        output.mkdir()
        marker = output / 'marker'
        marker.write_bytes(b'keep')
        with self.assertRaises(FileExistsError):
            packages['build']([self.pkg], self.cache, output)
        self.assertEqual(marker.read_bytes(), b'keep')


if __name__ == '__main__':
    unittest.main()
