# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check stderr from the private service-configuration.c probe, not its exit status.

Set WINEDEBUG=-all,+timestamp,+pid,trace+serviceapi on the probe invocation
inside the disposable C:-only harness (its env -i resets inherited options).
Pass stderr to python3 -B tests/runtime/service-api-check.py on stdin. For
other synthetic SCM tests, --format-only checks the trace without requiring
this probe's sequence. Neither mode prints input or identifies a service.
"""

import re
import sys


# Wine's PE header: %3lu.%03lu:%04lx:%04lx: (minimum widths, tick count in ms).
ID = rb'(?:[0-9a-f]{4}|[1-9a-f][0-9a-f]{4,7})'
TYPE = rb'(?:0|[1-9][0-9]{0,2})'
DWORD_MAX = 0xffffffff
RECORD = re.compile(
    rb'(?P<seconds>  [0-9]| [1-9][0-9]|[1-9][0-9]{2,6})\.(?P<ms>[0-9]{3}):'
    rb'(?P<pid>' + ID + rb'):(?P<tid>' + ID + rb'):trace:serviceapi:'
    rb'(?P<event>(?:CreateServiceW type=(?P<create>' + TYPE + rb') start=(?:[0-4]|4294967295)'
    rb'|StartServiceW|(?:ControlService control=(?:[0-9]|1[0-5])|QueryServiceStatus(?:Ex)?)'
    rb' type=(?P<type>' + TYPE + rb') state=(?P<state>[0-7]))'
    rb' win32=(?P<error>0|[1-9][0-9]{0,9}))(?:\r?\n)?'
)


def valid(record):
    if not record or b'0000' in (record['pid'], record['tid']):
        return False
    if int(record['seconds'] + record['ms']) > DWORD_MAX or int(record['error']) > DWORD_MAX:
        return False
    if int(record['create'] or record['type'] or b'0') & ~0x13f:  # SERVICE_TYPE_ALL
        return False
    # No status output is trustworthy on failure. Create's type is an input.
    if record['state'] is not None and record['error'] != b'0':
        return record['type'] == record['state'] == b'0'
    return True


# Ordered subsequence for one main thread. Do not tie different callers
# together, infer a service identity, or require a fixed number of polls.
DEMAND = rb'CreateServiceW type=16 start=3 win32=0'
MARKED = rb'StartServiceW win32=1072'
DENIED = rb'StartServiceW win32=5'
STEPS = (
    DEMAND,  # dependencies()
    DEMAND, MARKED, DENIED, MARKED,  # marked(demand): original, limited, old
    rb'CreateServiceW type=16 start=4 win32=0',
    rb'StartServiceW win32=1058', MARKED, DENIED, MARKED,
    rb'CreateServiceW type=1 start=3 win32=0',  # driver_host()
    rb'StartServiceW win32=0',
    rb'QueryServiceStatus type=1 state=4 win32=0',
    MARKED,
    # STOP can return before STOPPED. Require the later query separately.
    rb'ControlService control=1 type=1 state=[134] win32=0',
    rb'QueryServiceStatus type=1 state=1 win32=0',
)


def check(lines, format_only=False):
    progress = {}
    invalid = best = 0
    seen = False
    for line in lines:
        if b'serviceapi:' not in line and b'trace:serviceapi' not in line:
            continue
        record = RECORD.fullmatch(line)
        if not valid(record):
            invalid += 1  # Drain the stream; never include a bad line in an error.
            continue
        seen = True
        if format_only or best == len(STEPS):
            continue
        caller = record['pid'], record['tid']
        index, previous = progress.get(caller, (0, None))
        event = record['event']
        # The outer query must immediately follow its own nested Ex result
        # on this thread, even when other threads' lines are interleaved.
        if re.fullmatch(STEPS[index], event):
            if not event.startswith(b'QueryServiceStatus ') or previous == event.replace(b'Status ', b'StatusEx '):
                index += 1
                best = max(best, index)
        progress[caller] = index, event

    if invalid:
        raise ValueError(f'{invalid} serviceapi record(s) outside the public format')
    if not seen:
        raise ValueError('missing serviceapi trace; use -all,+timestamp,+pid,trace+serviceapi')
    if not format_only and best < len(STEPS):
        raise ValueError(f'missing same-caller service-configuration evidence at step {best + 1} of {len(STEPS)}')


if __name__ == '__main__':
    if sys.argv[1:] not in ([], ['--format-only']):
        sys.exit('usage: service-api-check.py [--format-only]')
    try:
        check(sys.stdin.buffer, format_only='--format-only' in sys.argv)
    except ValueError as error:
        sys.exit(str(error))
    print('serviceapi: public format passed' if '--format-only' in sys.argv else
          'serviceapi: same-caller service-configuration evidence and public format passed')
