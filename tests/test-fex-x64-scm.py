# SPDX-License-Identifier: LGPL-2.1-or-later
"""Synthetic SCM controller traces; no Wine installation or live service required."""

from pathlib import Path
import runpy
import unittest


SCM = runpy.run_path(str(Path(__file__).parent / 'runtime' / 'fex-x64-scm.py'))
CREATE = b'CreateServiceW type=16 start=3 win32=0'
START = b'StartServiceW win32=0'
TIMEOUT = b'StartServiceW win32=1053'
STOP = b'ControlService control=1 type=16 state=4 win32=0'


def query(state):
    return b'QueryServiceStatusEx type=16 state=%d win32=0' % state


def record(event, caller=b'00dc:00e0'):
    return b'123.456:%s:trace:serviceapi:%s\n' % (caller, event)


def check(lines, code=0):
    SCM['API']['check'](lines, format_only=True)
    return SCM['controller_trace'](lines, b'00dc', b'00e0', code)


class ServiceController(unittest.TestCase):
    def test_async_stop(self):
        for reply, states in ((1, [1]), (3, [3, 1]), (4, [1]), (4, [4, 4, 1]), (4, [4, 3, 3, 1])):
            with self.subTest(reply=reply, states=states):
                events = [CREATE, b'StartServiceW win32=1055', START, query(2), query(4),
                          STOP.replace(b'state=4', b'state=%d' % reply), *map(query, states)]
                self.assertTrue(check([record(e) for e in events]))

    def test_missing_or_wrong_caller(self):
        events = [CREATE, START, query(4), STOP, query(1)]
        lines = [record(e) for e in events]
        self.assertTrue(check(lines + [record(query(4), b'00dc:00e4')]))
        for i, event in enumerate(events):
            for caller in (None, b'00dc:00e4', b'00e4:00e0'):
                with self.subTest(event=event, caller=caller):
                    other = [record(event, caller)] if caller else []
                    self.assertFalse(check(lines[:i] + other + lines[i + 1:]))

    def test_reject_incomplete_or_regressing_stop(self):
        for tail in ([STOP], [STOP, query(4)], [STOP, query(4), query(3)],
                     [STOP, query(3), query(4), query(1)], [STOP, query(2), query(1)],
                     [STOP.replace(b'state=4', b'state=1'), query(3), query(1)],
                     [STOP.replace(b'state=4', b'state=3'), query(4), query(1)],
                     [b'ControlService control=1 type=0 state=0 win32=5', query(1)],
                     [STOP, b'QueryServiceStatusEx type=0 state=0 win32=5', query(1)]):
            with self.subTest(tail=tail):
                self.assertFalse(check([record(e) for e in [CREATE, START, query(4), *tail]]))

    def test_failed_start_cannot_borrow_stop_path(self):
        for states in ([1], [2, 3, 1]):
            self.assertTrue(check([record(e) for e in [CREATE, TIMEOUT, *map(query, states)]], 1053))
        for tail in ([], [query(4), query(1)], [query(4), STOP, query(1)], [STOP, query(1)]):
            with self.subTest(tail=tail):
                self.assertFalse(check([record(e) for e in [CREATE, TIMEOUT, *tail]], 1053))


if __name__ == '__main__':
    unittest.main()
