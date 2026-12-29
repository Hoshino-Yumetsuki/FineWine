# SPDX-License-Identifier: LGPL-2.1-or-later
from pathlib import Path
import runpy
import unittest


check = runpy.run_path(str(Path(__file__).parent / 'runtime/process-status.py'))['check']
PARENT = 0x104
# The second and last children reuse a PID after the second exits.
CHILDREN = ((0x210, 0), (0x214, 259), (0x218, 0x80000000),
            (0x21c, 0xffffffff), (0x214, 0x81234567))
HANDLES = [f'orchard-exit: pid={pid} parent={PARENT} expected=0x{code:08x} observed=0x{code:08x}'
           for pid, code in CHILDREN]


def event(kind, pid, code, parent=PARENT):
    return f'1.000:{pid:04x}:process-status:{kind} parent={parent:04x} status={code:08x}'


TRACE = [event(kind, pid, code) for pid, code in CHILDREN for kind in ('self-request', 'exit')]


class ProcessStatus(unittest.TestCase):
    def test_matching_lifecycle_and_reused_pid(self):
        check(HANDLES, TRACE, quiet=False)

    def test_repeated_requests_and_unrelated_children(self):
        bootstrap = (event('self-request', 0x200, 0), event('exit', 0x200, 0))
        other_parent = event('exit', CHILDREN[0][0], 0, parent=0x108)
        check(HANDLES, [TRACE[0], *bootstrap, other_parent, TRACE[0], *TRACE[1:]], quiet=False)

    def test_invalid_exit_sequence(self):
        for name, trace in (
            ('out of order', TRACE[2:4] + TRACE[:2] + TRACE[4:]),
            ('missing exit', TRACE[:-1]),
            ('duplicate exit', TRACE + [TRACE[-1]]),
            ('missing request', TRACE[:2] + TRACE[3:]),
            ('external request', [TRACE[0].replace('self-request', 'external-request'), *TRACE]),
        ):
            with self.subTest(name=name), self.assertRaises(ValueError):
                check(HANDLES, trace, quiet=False)

    def test_status_must_match_at_full_width(self):
        for status in ('00000000', '8000'):
            with self.subTest(status=status), self.assertRaises(ValueError):
                check(HANDLES, [*TRACE[:5], TRACE[5].replace('80000000', status), *TRACE[6:]], quiet=False)
        for status in ('00000000', '8000'):
            with self.subTest(observed=status), self.assertRaises(ValueError):
                check([*HANDLES[:2], HANDLES[2].replace('observed=0x80000000', f'observed=0x{status}'),
                       *HANDLES[3:]], TRACE, quiet=False)

    def test_quiet_rejects_even_unrelated_records(self):
        check(HANDLES, ['unrelated diagnostic'], quiet=True)
        with self.assertRaises(ValueError):
            check(HANDLES, [event('exit', 0x200, 0)], quiet=True)
        with self.assertRaises(ValueError):
            check(HANDLES[:-1], [], quiet=True)


if __name__ == '__main__':
    unittest.main()
