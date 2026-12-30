# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline preparation tests. Use only tiny local Git and tar fixtures."""

import contextlib
import hashlib
import importlib.util
import io
from pathlib import Path
import platform
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts/fex-x64/prepare-display.py'
spec = importlib.util.spec_from_file_location('prepare_display', SCRIPT)
display = importlib.util.module_from_spec(spec)
spec.loader.exec_module(display)


class Pins(unittest.TestCase):
    def test_sources_and_official_macos_archives(self):
        self.assertEqual([(p.path, p.url, p.commit) for p in display.SOURCES], [
            ('voile/wine', 'https://github.com/Zagrios/voile-wine.git', '35c9bb332fc299335d6cb3d551096b831c48848d'),
            ('voile/neptune', 'https://github.com/Zagrios/neptune.git', '17da695fa814c14e78874fb47b1497ab1a9a43d1'),
        ])
        self.assertEqual(display.TOOLS, (
            ('tool/zig', 'https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz',
             'b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489'),
            ('pe-lab/llvm-mingw', 'https://github.com/mstorsjo/llvm-mingw/releases/download/20260922/'
             'llvm-mingw-20260922-ucrt-macos-universal.tar.xz',
             '52e5f5a7b131021d0c39a37a38fa380a1da7885cd04bd61afd0cd4ecfb8bc1f3'),
        ))

    def test_help_documents_native_manual_setup(self):
        text = subprocess.check_output([sys.executable, '-IB', SCRIPT, '--help'], text=True)
        for item in ('arch -arm64', 'pe-lab/py', '-m venv', 'meson==', 'Mako==', 'PyYAML==', 'Ninja'):
            self.assertIn(item, text)


# Minimal Mach-O headers for lipo only. None of these inputs are runnable.
ARM64 = struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, 2, 0, 0, 0, 0)
X64 = struct.pack('<8I', 0xfeedfacf, 0x1000007, 3, 2, 0, 0, 0, 0)


def archive(entries):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w:xz', preset=0) as tar:
        for name, value in entries.items():
            info = tarfile.TarInfo('release/' + name)
            if isinstance(value, bytes):
                info.size, info.mode = len(value), 0o755
                tar.addfile(info, io.BytesIO(value))
            else:
                info.type, info.linkname = tarfile.SYMTYPE, value
                tar.addfile(info)
    return out.getvalue()


@unittest.skipUnless((platform.system(), platform.machine()) == ('Darwin', 'arm64'), 'native Apple Silicon only')
class Prepare(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='prepare-display.', dir=REPO / 'build' if (REPO / 'build').is_dir() else None)
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name).resolve()
        self.root = self.work / 'empty root'
        self.out = io.StringIO()
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(contextlib.redirect_stdout(self.out))
        self.download = self.stack.enter_context(patch.object(display, 'download', side_effect=AssertionError('network')))
        self.stack.enter_context(patch.object(display, 'SOURCES', ()))
        self.stack.enter_context(patch.object(display, 'TOOLS', ()))
        self.data = {**{'bin/' + name: ARM64 for name in display.LLVM_BINS},
                     'bin/clang++': 'clang', 'x86_64-w64-mingw32/include': '../generic/include',
                     'generic/include/windows.h': b'header', 'x86_64-w64-mingw32/lib/libkernel32.a': b'lib',
                     'x86_64-w64-mingw32/lib/libucrt.a': b'ucrt'}

    def tool(self):
        blob = archive(self.data)
        pin = display.LLVM._replace(sha256=hashlib.sha256(blob).hexdigest())
        display.TOOLS = (pin,)
        self.dest = self.root / pin.path
        self.cache = self.dest.with_suffix('.tar.xz')
        return blob

    def test_default_check_missing_and_abbreviations_never_write(self):
        self.tool()
        for args in ([], ['--check'], ['--check', '--fetch'], ['--f']):
            err = io.StringIO()
            with patch.object(sys, 'argv', [str(SCRIPT), '--root', str(self.root), *args]), \
                    contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as caught:
                display.main()
            self.assertIn('--fetch' if args != ['--f'] else 'unrecognized arguments', err.getvalue() + str(caught.exception))
            self.assertFalse(self.root.exists())
        self.download.assert_not_called()

    def test_fetch_and_recheck_no_second_download_or_writes(self):
        blob = self.tool()
        self.download.side_effect = lambda url, path: path.write_bytes(blob)
        display.prepare(self.root, True)
        self.assertEqual(self.download.call_args.args[0], display.LLVM.url)
        self.assertEqual(self.cache.read_bytes(), blob)
        self.assertTrue((self.dest / 'bin/clang++').is_symlink())
        self.assertEqual((self.dest / 'x86_64-w64-mingw32/include/windows.h').read_bytes(), b'header')
        before = {p: p.lstat().st_mtime_ns for p in self.root.rglob('*')}
        display.prepare(self.root, False)
        display.prepare(self.root, True)
        self.assertEqual(before, {p: p.lstat().st_mtime_ns for p in self.root.rglob('*')})
        self.download.assert_called_once()
        (self.dest / 'generic/include/windows.h').write_bytes(b'edited')
        with self.assertRaisesRegex(ValueError, 'cannot verify'):
            display.prepare(self.root, True)
        self.assertEqual((self.dest / 'generic/include/windows.h').read_bytes(), b'edited')

    def test_cached_archive_only_extracted_on_explicit_fetch(self):
        blob = self.tool()
        self.cache.parent.mkdir(parents=True)
        self.cache.write_bytes(blob)
        with self.assertRaisesRegex(ValueError, '--fetch'):
            display.prepare(self.root, False)
        self.assertFalse(self.dest.exists())
        display.prepare(self.root, True)
        self.download.assert_not_called()
        self.assertEqual(self.cache.read_bytes(), blob)
        self.cache.unlink()
        with self.assertRaisesRegex(ValueError, 'unknown local llvm-mingw'):
            display.prepare(self.root, True)
        with patch.object(display, 'LOCAL_LLVM_TREE', display.installed_tree(self.dest)):
            display.prepare(self.root, False)
        self.assertIn('NOT the Voile', self.out.getvalue())

    def test_zig_upstream_cache_is_read_only_and_headers_are_verified(self):
        blob = archive({'zig': ARM64, 'lib/std/std.zig': b'std', 'lib/libc/include/generic-glibc/stdlib.h': b'libc'})
        pin = display.ZIG._replace(sha256=hashlib.sha256(blob).hexdigest())
        cache = self.root / 'voile/build/downloads' / pin.url.rsplit('/', 1)[1]
        cache.parent.mkdir(parents=True)
        cache.write_bytes(blob)
        display.TOOLS = (pin,)
        with patch.object(display, 'ZIG', pin), patch.object(display, 'ZIG_TREE', display.archive_tree(cache)):
            display.prepare(self.root, True)
            display.prepare(self.root, False)
            self.assertFalse((self.root / 'tool/zig.tar.xz').exists())
            self.assertEqual(cache.read_bytes(), blob)
            (self.root / pin.path / 'lib/std/std.zig').write_bytes(b'edited')
            with self.assertRaisesRegex(ValueError, 'Zig .* SHA256'):
                display.prepare(self.root, True)
        self.download.assert_not_called()

    def test_wrong_download_or_cache_never_extracted_or_overwritten(self):
        self.tool()
        self.download.side_effect = lambda url, path: path.write_bytes(b'bad')
        with patch.object(display, 'extract', side_effect=AssertionError('unverified')):
            with self.assertRaisesRegex(ValueError, 'SHA256'):
                display.prepare(self.root, True)
            self.assertEqual(list(self.cache.parent.iterdir()), [])
            self.cache.write_bytes(b'keep')
            with self.assertRaisesRegex(ValueError, 'SHA256'):
                display.prepare(self.root, True)
        self.assertEqual(self.cache.read_bytes(), b'keep')
        self.download.assert_called_once()
        self.assertFalse(self.dest.exists())

    def test_invalid_tool_architecture_and_escaping_links_are_not_published(self):
        for key, value in (('bin/clang', X64), ('escape', '/usr/bin/git'), ('escape', '../..')):
            with self.subTest(key=key, value=value):
                self.data[key] = value
                blob = self.tool()
                self.download.side_effect = lambda url, path: path.write_bytes(blob)
                with self.assertRaisesRegex(ValueError, 'arm64|unsafe archive link'):
                    display.prepare(self.root, True)
                self.assertFalse(self.dest.exists())
                self.assertFalse(self.cache.exists())
                self.data['bin/clang'] = ARM64

    def test_symlinks_in_root_group_destination_or_cache_are_refused(self):
        self.tool()
        for path in (self.root, self.dest.parent, self.dest, self.cache):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.symlink_to(self.work / 'absent')
            with self.assertRaises(ValueError):
                display.prepare(self.root, True)
            self.assertTrue(path.is_symlink())
            path.unlink()
        self.download.assert_not_called()
        self.assertFalse((self.work / 'absent').exists())

    def test_existing_directory_even_empty_is_not_replaced(self):
        self.tool()
        self.dest.mkdir(parents=True)
        staged = self.work / 'new'
        staged.mkdir()
        with self.assertRaises(FileExistsError):
            display.publish(staged, self.dest)
        self.assertTrue(staged.exists())
        self.assertTrue(self.dest.exists())
        with self.assertRaises(FileNotFoundError):
            display.prepare(self.root, True)
        self.download.assert_not_called()

    def test_preflight_bad_tool_before_missing_source_does_not_fetch(self):
        self.tool()
        self.cache.parent.mkdir(parents=True)
        self.cache.write_bytes(b'keep')
        display.SOURCES = (display.Source('voile/wine', 'https://example.invalid', 'abc', 'def', ('src',)),)
        with patch.object(display, 'git', side_effect=AssertionError('unexpected Git access')):
            with self.assertRaisesRegex(ValueError, 'SHA256'):
                display.prepare(self.root, True)
        self.assertFalse((self.root / 'voile').exists())

    def test_git_pin_fetch_detached_reuse_and_no_checkout_changes(self):
        origin = self.work / 'upstream'
        origin.mkdir()
        git = display.git
        git(origin, 'init', '-q', '--template=')
        (origin / 'source').write_text('pinned')
        git(origin, 'add', 'source')
        git(origin, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')
        pin = display.Source('voile/wine', 'https://example.invalid/test.git', git(origin, 'rev-parse', 'HEAD'),
                             git(origin, 'rev-parse', 'HEAD^{tree}'), ('source',))
        display.SOURCES = (pin,)
        dest = self.root / pin.path

        def local_git(path, *args, network=False):
            if not network:
                return git(path, *args)
            self.assertEqual(args[0], 'fetch')
            self.assertEqual(args[-2:], ('origin', pin.commit))
            subprocess.run(['/usr/bin/git', '-C', path, *args[:-2], origin.as_uri(), pin.commit], check=True,
                           env=dict(GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null'))

        with patch.object(display, 'git', local_git):
            display.prepare(self.root, True)
        self.assertEqual(git(dest, 'rev-parse', 'HEAD'), pin.commit)
        self.assertEqual((dest / 'source').read_text(), 'pinned')
        (dest / 'source').write_text('user changes')
        # As with Voile submodules, use an external Git directory and .git file.
        gitdir = self.work / 'gitdir'
        (dest / '.git').rename(gitdir)
        (dest / '.git').write_text(f'gitdir: {gitdir}\n')
        display.prepare(self.root, True)
        self.assertEqual((dest / 'source').read_text(), 'user changes')
        with self.assertRaisesRegex(ValueError, 'wrong tree'):
            display.check_source(dest, pin._replace(tree='0' * 40))
        with self.assertRaisesRegex(ValueError, 'missing pinned commit'):
            display.check_source(dest, pin._replace(commit='0' * 40))
        git(dest, 'remote', 'set-url', 'origin', 'https://example.invalid/unrelated.git')
        with self.assertRaisesRegex(ValueError, 'expected origin'):
            display.prepare(self.root, True)
        self.assertEqual((dest / 'source').read_text(), 'user changes')


if __name__ == '__main__':
    unittest.main()
