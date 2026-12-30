# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check the shared patch transformation without a Wine tree or build."""

from pathlib import Path
import re
import runpy
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PATCHES = ROOT / 'patches/runtime'
MODULE = runpy.run_path(str(ROOT / 'scripts/fex-x64/driver-series.py'))
read_patch = MODULE['read_patch']


def original(number):
    path, = PATCHES.glob(f'{number}-*.patch')
    data = path.read_bytes()
    return path.name, data[data.index(b'diff --git a/'):].decode('utf-8')


def hunks(diff):
    # Keep every header and +/- line byte-for-byte, and count context per hunk.
    for part in re.split(r'(?m)(?=^@@ -|^diff --git )', diff):
        lines = part.splitlines(keepends=True)
        yield len(lines), [line for line in lines if not line.startswith(' ')]


class DriverSeriesTests(unittest.TestCase):
    def test_shared_diffs(self):
        targets = {
            '0214': {'dlls/ntoskrnl.exe/ntoskrnl.c', 'dlls/ntoskrnl.exe/ntoskrnl_private.h'},
            '0218': {'include/ddk/wdm.h', 'dlls/ntoskrnl.exe/ntoskrnl_private.h'},
            '0242': {'dlls/ntoskrnl.exe/ntoskrnl.c'},
            '0250': {'include/ddk/wdm.h', 'dlls/ntoskrnl.exe/ntoskrnl.exe.spec'},
        }
        for number in MODULE['SERIES']:
            with self.subTest(number=number):
                name, raw = original(number)
                actual, diff = read_patch(PATCHES, number)
                self.assertEqual(actual, name)
                if number not in targets:
                    self.assertEqual(diff, raw)
                    continue
                self.assertEqual(list(hunks(diff)), list(hunks(raw)))
                pairs = zip(raw.split('diff --git a/'), diff.split('diff --git a/'))
                changed = {a.split()[0] for a, b in pairs if a != b}
                self.assertEqual(changed, targets[number])

    def test_0218_wine12_after_0197(self):
        _, diff = read_patch(PATCHES, '0218')
        self.assertIn(' PKTHREAD  WINAPI KeGetCurrentThread(void);\n', diff)
        self.assertIn(' void      WINAPI KeInitializeTimer(KTIMER*);\n BOOLEAN   WINAPI KeInsertDeviceQueue(', diff)
        self.assertIn(' void      WINAPI KeQuerySystemTime(LARGE_INTEGER*);\n', diff)
        self.assertIn('     KAFFINITY user_affinity;\n     void *teb;\n', diff)

    def test_only_transformed_diffs_are_pinned(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            name = '0197-revised.patch'
            body = 'diff --git a/example b/example\n--- a/example\n+++ b/example\n@@ -1 +1 @@\n-a\n+b\n'
            (root / name).write_text('Subject: example diff --git a/x b/x\n\n' + body)
            self.assertEqual(read_patch(root, '0197'), (name, body))
            for number in ('0214', '0218', '0242', '0250'):
                with self.subTest(number=number):
                    name, body = original(number)
                    (root / name).write_text('Subject: revised mail header\n\n' + body)
                    self.assertEqual(read_patch(root, number), read_patch(PATCHES, number))
                    for marker in (r'^ ', r'^\+(?!\+\+ b/)'):
                        changed = re.sub(marker, r'\g<0>changed', body, count=1, flags=re.MULTILINE)
                        self.assertNotEqual(body, changed)
                        (root / name).write_text(changed)
                        with self.assertRaisesRegex(ValueError, number):
                            read_patch(root, number)

    def test_reject_invalid_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(ValueError):
                read_patch(root, '0218')
            with self.assertRaises(ValueError):
                read_patch(PATCHES, '0256')  # selected separately by the shared queue
            link = root / '0197-link.patch'
            link.symlink_to(next(PATCHES.glob('0197-*.patch')))
            with self.assertRaises(ValueError):
                read_patch(root, '0197')
            link.unlink()
            (root / '0197-empty.patch').write_text('no diff\n')
            with self.assertRaises(ValueError):
                read_patch(root, '0197')
            name, body = original('0197')
            (root / name).write_text(body)
            with self.assertRaises(ValueError):
                read_patch(root, '0197')


if __name__ == '__main__':
    unittest.main()
