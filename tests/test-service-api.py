# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline serviceapi verifier tests. Only synthetic bytes; never start Wine."""

from pathlib import Path
import runpy
import subprocess
import sys
import unittest


VERIFIER = Path(__file__).parent / 'runtime' / 'service-api-check.py'
check = runpy.run_path(str(VERIFIER))['check']

# Minimal successful service-configuration.c run, including both marked()
# paths and the nested Ex calls made by wait_state(). No service identity.
EVENTS = b'''CreateServiceW type=16 start=3 win32=0
CreateServiceW type=16 start=3 win32=0
StartServiceW win32=1072
StartServiceW win32=5
StartServiceW win32=1072
CreateServiceW type=16 start=4 win32=0
StartServiceW win32=1058
StartServiceW win32=1072
StartServiceW win32=5
StartServiceW win32=1072
CreateServiceW type=1 start=3 win32=0
StartServiceW win32=0
QueryServiceStatusEx type=1 state=4 win32=0
QueryServiceStatus type=1 state=4 win32=0
StartServiceW win32=1072
ControlService control=1 type=1 state=3 win32=0
QueryServiceStatusEx type=1 state=1 win32=0
QueryServiceStatus type=1 state=1 win32=0'''.splitlines()


def records(events=EVENTS, caller=b'002c:0030'):
    return [b'%3d.%03d:%s:trace:serviceapi:%s\n' % (i, i, caller, event) for i, event in enumerate(events)]


def cli(data, *args):
    return subprocess.run([sys.executable, '-B', str(VERIFIER), *args], input=data, capture_output=True)


class ServiceApi(unittest.TestCase):
    def test_probe_and_interleaved_polling(self):
        check(records())
        pending = [e.replace(b'state=4', b'state=2') for e in EVENTS[12:14]]
        stopping = [e.replace(b'state=1', b'state=3') for e in EVENTS[-2:]]
        for state in (b'1', b'3', b'4'):
            stop = EVENTS[15].replace(b'state=3', b'state=' + state)
            events = EVENTS[:12] + pending * 2 + EVENTS[12:15] + [stop] + stopping + EVENTS[-2:]
            lines = []
            for line in records(events, b'10000:ffffffff'):
                lines.extend([line, b'unrelated\xff\n', records([EVENTS[3]])[0]])
            check(lines)

    def test_missing_and_wrong_caller(self):
        for i in range(len(EVENTS)):
            for caller in (None, b'002c:0034', b'0040:0030'):
                lines = records()
                lines[i:i + 1] = records([EVENTS[i]], caller) if caller else []
                with self.subTest(i=i, caller=caller), self.assertRaisesRegex(ValueError, 'missing'):
                    check(lines)

    def test_wrong_order_or_result(self):
        for events in (EVENTS[::-1], EVENTS[:13] + [EVENTS[3]] + EVENTS[13:]):
            with self.assertRaisesRegex(ValueError, 'missing'):
                check(records(events))
        for i, old, new in ((6, b'1058', b'1072'), (10, b'type=1', b'type=16'),
                            (12, b'state=4', b'state=2'), (15, b'control=1', b'control=2'),
                            (15, b'state=3', b'state=2'), (17, b'state=1', b'state=3')):
            events = EVENTS.copy()
            events[i] = events[i].replace(old, new)
            with self.subTest(i=i, old=old), self.assertRaisesRegex(ValueError, 'missing'):
                check(records(events))

    def test_public_failure_and_sentinel_formats(self):
        extra = [b'CreateServiceW type=0 start=4294967295 win32=6',
                 b'CreateServiceW type=272 start=0 win32=87', b'StartServiceW win32=4294967295',
                 b'ControlService control=0 type=0 state=0 win32=87',
                 b'ControlService control=15 type=32 state=7 win32=0',
                 b'QueryServiceStatus type=0 state=0 win32=487',
                 b'QueryServiceStatusEx type=0 state=0 win32=122']
        check(records(extra + EVENTS))
        check(records(extra), format_only=True)
        check([b'4294967.295:abcd:1234:trace:serviceapi:StartServiceW win32=0'], format_only=True)
        for mode in (False, True):
            with self.assertRaisesRegex(ValueError, 'missing'):
                check([b'other channel\n'], format_only=mode)

    def test_wine_prefix_is_required(self):
        for prefix in (b'', b'002c:0030:', b'123.456:0030:', b'123.456:0000:0030:',
                       b'123.456:002c:0000:', b'123.456:02c:0030:', b'123.456:0002c:0030:',
                       b'123.456:100000000:0030:', b'123.456:002c:0030:0040:',
                       b'4294967.296:002c:0030:', b'123.45:002c:0030:', b'PRIVATE:002c:0030:'):
            with self.subTest(prefix=prefix), self.assertRaisesRegex(ValueError, 'public format'):
                check(records() + [prefix + b'trace:serviceapi:' + EVENTS[0]])

    def test_reject_extra_fields_and_nonpublic_values_after_success(self):
        bad = [EVENTS[0] + b' name=PRIVATE', EVENTS[0] + b' password=PRIVATE',
               EVENTS[11] + b' argc=1', EVENTS[11] + b' argv=PRIVATE', EVENTS[11] + b'\x00PRIVATE',
               EVENTS[12] + b' pid=123', EVENTS[13] + b' specific=123', EVENTS[15] + b' handle=0x1234',
               b'CreateServiceW type=64 start=3 win32=0', b'CreateServiceW type=1 start=5 win32=6',
               b'StartServiceW win32=4294967296', b'StartServiceW win32=00', b'StartServiceA win32=0',
               b'ControlService control=128 type=1 state=1 win32=0', b'ControlService control=1 win32=0',
               b'ControlService control=1 type=1 state=4 win32=5', b'QueryServiceStatus type=1 state=8 win32=0',
               b'QueryServiceStatusEx type=0 state=4 win32=122', b'QueryServiceStatus type=1 state=0 win32=6']
        for event in bad:
            with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'public format'):
                check(records(EVENTS + [event]))

    def test_cli_no_echo_and_format_only(self):
        data = b'UNRELATED\xff\n' + b''.join(records()).replace(b'\n', b'\r\n')
        result = cli(data)
        self.assertEqual((result.returncode, result.stderr), (0, b''))
        self.assertNotIn(b'UNRELATED', result.stdout)
        self.assertEqual(cli(records()[0]).returncode, 1)
        self.assertEqual(cli(records()[0], '--format-only').returncode, 0)
        data += b'trace:serviceapi:PRIVATE\xff\n' + b''.join(records([EVENTS[1] + b' SECRET']))
        for args in ([], ['--format-only']):
            result = cli(data, *args)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b'2 serviceapi record(s) outside the public format', result.stderr)
            for secret in (b'UNRELATED', b'PRIVATE', b'SECRET', b'002c', b'CreateServiceW'):
                self.assertNotIn(secret, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
