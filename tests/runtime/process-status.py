#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check 0240 server records against process-status.c's signaled handles.

Use the two output streams from one run in a fresh, dedicated prefix. No
application log is needed. An exit code of 259 is valid after the wait.
"""

import argparse
from pathlib import Path
import re
import sys


HANDLE = re.compile(r'orchard-exit: pid=(\d+) parent=(\d+) expected=0x([0-9a-f]{8}) observed=0x([0-9a-f]{8})')
EVENT = re.compile(r'\d+\.\d{3}:([0-9a-f]{4,8}):process-status:(exit|self-request|external-request) '
                   r'parent=([0-9a-f]{4,8}) status=([0-9a-f]{8})')
CODES = (0, 259, 0x80000000, 0xffffffff, 0x81234567)


def check(handles, trace, quiet):
    cases = []
    for line in handles:
        if not (match := HANDLE.fullmatch(line.strip())):
            raise ValueError('unexpected probe output')
        pid, parent = int(match[1]), int(match[2])
        if not pid or not parent or pid == parent or match[3] != match[4]:
            raise ValueError('invalid process identity or exit code mismatch')
        cases.append((pid, parent, int(match[3], 16)))
    if tuple(item[2] for item in cases) != CODES or len({item[1] for item in cases}) != 1:
        raise ValueError('expected five ordered children of one probe')

    # Match in creation order within this parent. A PID may be reused as soon
    # as the previous child's final handle closes. Repeated requests are normal.
    # Wine may start its own bootstrap helper as another child of this parent.
    children = {(pid, parent) for pid, parent, _ in cases}
    index = 0
    requested = False
    for line in trace:
        if ':process-status:' not in line:
            continue
        if quiet:
            raise ValueError('unexpected process-status record with tracing off')
        if not (match := EVENT.fullmatch(line.strip())):
            raise ValueError('malformed process-status record')
        identity = int(match[1], 16), int(match[3], 16)
        if identity not in children:
            continue
        item = (*identity, int(match[4], 16))
        if index >= len(cases) or item != cases[index] or match[2] == 'external-request':
            raise ValueError('unexpected probe child, request or status')
        if match[2] == 'self-request':
            requested = True
        else:
            if not requested:
                raise ValueError('missing child exit request')
            index += 1
            requested = False
    if not quiet and index != len(cases):
        raise ValueError('missing final process exits')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('handles', type=Path, help='probe stdout')
    parser.add_argument('trace', type=Path, help='server stderr')
    parser.add_argument('--quiet', action='store_true', help='expect no process-status records')
    args = parser.parse_args()
    try:
        with args.handles.open(encoding='utf-8') as handles, args.trace.open(encoding='utf-8', errors='replace') as trace:
            check(handles, trace, args.quiet)
    except (OSError, ValueError) as error:
        print(f'process-status: {error}', file=sys.stderr)
        return 1
    print('process-status: five signaled handles, ' + ('tracing off' if args.quiet else 'five matching exits'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
