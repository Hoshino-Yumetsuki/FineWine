# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check that projecting an AMD64 driver build does not fork the implementations."""

from pathlib import Path
import runpy
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BUILD = runpy.run_path(str(ROOT / 'scripts/fex-x64/shared-wine.py'))
WDM = BUILD['WDM']


def changes(diff):
    return [line for line in diff.splitlines() if line.startswith(('+', '-'))]


class DriverSeriesTests(unittest.TestCase):
    def setUp(self):
        _, self.queue = BUILD['profile']()
        self.patches = {p.name[:4]: p for p in self.queue if WDM['required'](p)}

    def test_shared_series(self):
        numbers = [int(p.name[:4]) for p in self.queue if p.parent == BUILD['RUNTIME']]
        self.assertEqual([n for n in numbers if n >= 197],
                         [n for n in range(197, 287) if n not in (205, 269, 282)] + [295, 297, 298])
        self.assertNotIn(150, numbers)
        self.assertEqual(set(self.patches), WDM['REBASE'] | {'0012'})
        # Include kernel-mode DriverInit return address, without placeholder MmCopyMemory.
        self.assertTrue(any(p.name[:4] == '0003' for p in self.queue))
        self.assertFalse(any(p.name[:4] == '0004' for p in self.queue))
        for p in self.queue:
            with self.subTest(patch=p.name):
                self.assertEqual(WDM['required'](p), BUILD['record'](p).get('adapter') == 'driver-series.py')

    def test_reanchor_preserves_original_changes(self):
        for key in ('0204', '0208', '0226', '0228', '0246', '0247', '0262'):
            p = self.patches[key]
            with self.subTest(patch=p.name):
                self.assertEqual(changes(WDM['adapt'](p)), changes(p.read_text()))
        p = self.patches['0199']
        self.assertEqual(changes(WDM['adapt'](p)), [s for s in changes(p.read_text()) if 'memtrace_event(' not in s])

    def test_shared_token_query(self):
        body = WDM['adapt'](self.patches['0012'])
        self.assertIn('+@ stdcall SeQueryInformationToken(ptr long ptr)\n', body)
        self.assertNotIn('SeCaptureSecurityDescriptor', body)
        shared, = (p for p in self.queue if p.name.startswith('0295-'))
        self.assertFalse(WDM['required'](shared))

    def test_callbacks_are_not_optional(self):
        for key in ('0277', '0278', '0280'):
            body = WDM['adapt'](self.patches[key])
            self.assertNotIn('ace_callbacks_enabled()', body)
            self.assertIn('TRACE_(drivernotify)', body)
        self.assertIn('else mask |= kind == THREAD_NOTIFY', WDM['adapt'](self.patches['0278']))
        self.assertIn('type != PsThreadType) return FALSE;', WDM['adapt'](self.patches['0280']))
        kernel = (ROOT / 'patches/runtime/0283-ntoskrnl-process-open-system-threads.patch').read_text()
        self.assertIn('+NTSTATUS WINAPI ZwOpenProcess(', kernel)
        self.assertIn('ObOpenObjectByPointer( process,', kernel)
        self.assertIn('+__ASM_GLOBAL_FUNC( PsGetContextThread,', kernel)
        self.assertIn('+    thread->process = PsInitialSystemProcess;', kernel)

    def test_ambiguous_or_missing_context_is_fatal(self):
        original = self.patches['0208']
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / 'runtime' / original.name
            dest.parent.mkdir()
            for text in ('', original.read_text() * 2, 'unrecognized input'):
                dest.write_text(text)
                with self.assertRaises(ValueError):
                    WDM['adapt'](dest)


if __name__ == '__main__':
    unittest.main()
