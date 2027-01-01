# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests of the Wine trace and the headless sync-mode verifier."""

import json
from pathlib import Path
import runpy
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SYNC = runpy.run_path(str(ROOT / 'tests/runtime/fex-x64-sync.py'))
PATCH, = (ROOT / 'patches/fex-darwin/abi12').glob('0013-*.patch')
PASS = b'fex-x64-sync: PASS parent=00ac child=0120\r\n'


def handshake(pid, backend):
    return f'{pid:04x}:0048:trace:fexsync:server_init_process_done backend={backend}\n'.encode()


class SyncMode(unittest.TestCase):
    def test_trace_reports_the_negotiated_fd_not_a_requested_mode(self):
        # Run the actual added statement. A descriptor of zero is valid; a
        # failed handshake must not be evidence for either backend.
        diff = PATCH.read_text().splitlines()
        self.assertEqual([line for line in diff if line.startswith('+++ ')], ['+++ b/dlls/ntdll/unix/server.c'])
        self.assertFalse(any(line.startswith('-') and not line.startswith('--- ') for line in diff))
        declaration, trace = [line[1:] for line in diff if line.startswith('+') and not line.startswith('+++ ')]
        self.assertEqual(declaration, 'WINE_DECLARE_DEBUG_CHANNEL(fexsync);')
        self.assertIn('TRACE_(fexsync)', trace)
        source = '''
#include <stdio.h>
#define TRACE_(channel) printf
static void handshake(unsigned int status, int inproc_device_fd)
{
''' + trace + '''
}
int main(void)
{
    handshake(0, -1);
    handshake(0, 0);
    handshake(0, 7);
    handshake(1, -1);
    handshake(1, 7);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / 'test'
            subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-x', 'c', '-', '-o', exe],
                           input=source, cwd=tmp, text=True, check=True, timeout=30)
            lines = subprocess.check_output([exe], cwd=tmp, timeout=5).splitlines()
        self.assertEqual(lines, [b'backend=server', b'backend=ntsync', b'backend=ntsync'])

    def test_saved_spelling_and_strict_plan_boolean(self):
        smoke = SimpleNamespace(runner=ROOT / 'scripts/fex-x64/runner.py', env={})
        for answers in ([True, False, True], [True, 0, True], [True, False, 'true'], [None], [True, True]):
            outputs = [json.dumps({'ntSync': value}).encode() for value in answers]
            with self.subTest(answers=answers), patch.object(subprocess, 'check_output', side_effect=outputs) as call:
                if not all(type(value) is bool for value in answers) or len(answers) != 3:
                    with self.assertRaises(ValueError):
                        SYNC['check_plans'](smoke)
                    continue
                SYNC['check_plans'](smoke)
                settings = [json.loads(c.kwargs['input']) for c in call.call_args_list]
                trace = {'debugChannels': '-all,+pid,trace+fexsync'}
                self.assertEqual(settings, [trace, dict(trace, syncMode='standard'), dict(trace, syncMode='msync')])

    def test_requires_matching_parent_and_child_not_just_boot_services(self):
        verify = SYNC['verify']
        for backend in ('ntsync', 'server'):
            parent, child, service = [handshake(pid, backend) for pid in (0xac, 0x120, 0x30)]
            other = handshake(0x120, 'server' if backend == 'ntsync' else 'ntsync')
            self.assertEqual(verify(PASS, service + child + parent, backend.encode()), 3)
            for out, log in [(PASS, b''), (PASS, service), (PASS, parent + service), (PASS, child + service),
                             (PASS, parent + other), (PASS, parent + child * 2), (PASS, parent + child + other),
                             (PASS, parent + handshake(0x120, 'msync')), (PASS * 2, parent + child),
                             (PASS.replace(b'0120', b'00ac'), parent + child), (b'', parent + child)]:
                with self.subTest(out=out, log=log), self.assertRaises(ValueError):
                    verify(out, log, backend.encode())


if __name__ == '__main__':
    unittest.main()
