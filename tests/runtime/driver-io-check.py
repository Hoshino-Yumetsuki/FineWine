# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check traces from a successful full driver-checks.sh --trace-driver-io run.

Read only stdin, e.g. python3 tests/runtime/driver-io-check.py < stderr.log
By default require 0261 evidence. Use --paths to additionally require 0281
CREATE claims and driverpath traces. All modes validate these when present.
Use --legacy for complete 0254-0260 logs predating separate drive lookups.
The caller can also stream stderr directly without saving it (Bash):

    set -o pipefail
    { bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-driver-io 2>&1 >&3 |
      python3 tests/runtime/driver-io-check.py; } 3>&1
"""

import re
import sys


# Validate the whole line, including the emitting function and the 32-bit
# %#lx status. Never print input, even on a malformed or non-ASCII record.
REQUEST = r'(?:create|cleanup|close|read|write|set-info|flush|control|volume|query-info|cancel|other)'
RECORD = re.compile(
    r'(?:[0-9]+\.[0-9]+:)?(?:[0-9a-fA-F]+:){0,2}trace:driverio:'
    rf'(dispatch_request Begin {REQUEST}|(?:'
    r'IoCreateDevice Register (?:named|unnamed|generated) device|'
    r'IoCreateDeviceSecure Register (?:named|generated) device|'
    r'IoDeleteDevice Delete device|'
    r'IoCreate(?:Unprotected)?SymbolicLink Publish link|'
    r'IoDeleteSymbolicLink Open link for deletion|'
    r'open_local_file Local lookup|ObReferenceObjectByName Driver lookup|'
    rf'dispatch_request Return {REQUEST}|dispatch_irp_completion Complete {REQUEST}'
    r') status (?:0|0x[1-9a-f][0-9a-f]{0,7}))\.\r?\n?'
)

# Server IDs use %04x (minimum width, not a fixed PID size). A lookup
# failure has no known target; every later stage has a driver host.
SERVER_ID = r'(?:[0-9a-f]{4}|[1-9a-f][0-9a-f]{4,7})'
DEVICE_OPEN = re.compile(
    r'(?:0|[1-9][0-9]*)\.[0-9]{3}:'
    rf'{SERVER_ID}:device-open:(lookup(?:-dos|-drive|-device|-pipe)?|open|handle|fd|prepare|handoff|claim)'
    rf' host=({SERVER_ID})' r' status=([0-9a-f]{8})(?:\r?\n)?'
)

# Wine prints seconds with %3u, then milliseconds, PID and TID.
DRIVER_PATH = re.compile(
    r'(?:  [0-9]| [1-9][0-9]|[1-9][0-9]{2,})\.[0-9]{3}:'
    rf'(?i:{SERVER_ID}:{SERVER_ID}):trace:driverpath:trace_driver_path '
    r'(scope=(?:dos|global|device|relative|other) kind=(?:guid|drive|other) tail=(?:leaf|child) '
    r'route=(?:server|drive-fallback) status=[0-9a-f]{8} handle=(?:none|returned))\.(?:\r?\n)?'
)

# Require evidence, not counts or a particular host/thread ordering. In
# particular, completion can precede return and some requests have no IRP.
REQUIRED = {
    # driver-pointer: both attempts to republish the existing alias must fail.
    'IoCreateDevice Register named device status 0',
    'IoCreateDevice Register unnamed device status 0',
    'IoCreateSymbolicLink Publish link status 0',
    'IoCreateSymbolicLink Publish link status 0xc0000035',
    'IoCreateUnprotectedSymbolicLink Publish link status 0xc0000035',
    'IoDeleteSymbolicLink Open link for deletion status 0',
    'IoDeleteDevice Delete device status 0',
    'open_local_file Local lookup status 0',
    'open_local_file Local lookup status 0xc0000034',  # missing
    'open_local_file Local lookup status 0xc00000bb',  # foreign host
    # driver-security, driver-register and driver-nested (gated load/unload)
    'IoCreateDeviceSecure Register named device status 0',
    'IoCreateDeviceSecure Register generated device status 0',
    'IoCreateDeviceSecure Register named device status 0xc000000d',
    'IoCreateDeviceSecure Register named device status 0xc0000079',
    'ObReferenceObjectByName Driver lookup status 0',
    'ObReferenceObjectByName Driver lookup status 0x80000011',
    'ObReferenceObjectByName Driver lookup status 0xc0000056',
    # driver-query and driver-hid: pending dispatch is not the final status.
    'dispatch_request Begin query-info',
    'dispatch_request Return query-info status 0x103',
    'dispatch_irp_completion Complete query-info status 0',
    'dispatch_irp_completion Complete query-info status 0x80000005',
    'dispatch_request Begin read',
    'dispatch_request Return read status 0x103',
    'dispatch_irp_completion Complete read status 0xc0000120',
    'dispatch_request Begin cancel',
    'dispatch_request Return cancel status 0',
}
for operation in ('create', 'control', 'cleanup', 'close'):
    REQUIRED.update({
        f'dispatch_request Begin {operation}',
        f'dispatch_request Return {operation} status 0',
        f'dispatch_irp_completion Complete {operation} status 0',
    })


def check(lines, legacy=False, paths=False):
    if legacy and paths:
        raise ValueError('--legacy and --paths are mutually exclusive')
    missing = REQUIRED.copy()
    # A pending handoff is the server's initial result, not CREATE completion.
    missing_open = {'lookup', 'open status=c0000022', 'handle status=c0000022', 'handoff status=00000103'}
    missing_paths = set()
    if paths:
        # A claim reports a collected CREATE result. Do not pair it with a handoff.
        missing_open.update({'claim status=00000000', 'claim status=c0000034'})
        missing_paths = {
            'scope=dos kind=drive tail=child route=drive-fallback status=00000000 handle=returned',
            'scope=dos kind=guid tail=leaf route=server status=00000000 handle=returned',
        }
    missing_leaves = {'lookup-dos', 'lookup-drive', 'lookup-device', 'lookup-pipe'}
    seen_leaves = set()
    require_open = not legacy
    invalid = 0
    for line in lines:
        if b'trace:driverio:' in line:
            match = RECORD.fullmatch(line.decode('ascii', errors='replace'))
            if match:
                missing.discard(match[1])
                continue
        elif b'driverpath:' in line or b'trace:driverpath' in line:
            match = DRIVER_PATH.fullmatch(line.decode('ascii', errors='replace'))
            if match:
                missing_paths.discard(match[1])
                continue
        elif b'device-open:' in line:
            require_open = True  # --legacy never excuses partial or malformed records.
            match = DEVICE_OPEN.fullmatch(line.decode('ascii', errors='replace'))
            if match:
                stage, host, status = match.groups()
                lookup = stage.startswith('lookup')
                if lookup and host == '0000' and int(status, 16) & 0x80000000:
                    if stage == 'lookup':
                        missing_open.discard(stage)
                    else:
                        seen_leaves.add(stage)  # Even a different failure identifies the trace format.
                        if status == 'c0000034':
                            missing_leaves.discard(stage)
                    continue
                if not lookup and host != '0000':
                    missing_open.discard(f'{stage} status={status}')
                    continue
        else:
            continue
        invalid += 1  # Drain the stream even on failure.
    if invalid:
        raise ValueError(f'{invalid} driverio/device-open/driverpath record(s) outside the public format')
    if missing == REQUIRED:
        raise ValueError('missing driverio evidence; check the run used --trace-driver-io')
    if missing:
        raise ValueError('missing driverio evidence: ' + '; '.join(sorted(missing)))
    if not legacy or seen_leaves:
        if legacy and 'lookup-drive' not in seen_leaves:  # 0259/0260
            missing_leaves.discard('lookup-drive')
        missing_open.update(f'{stage} status=c0000034' for stage in missing_leaves)
    if require_open and missing_open:
        raise ValueError('missing device-open evidence: ' + '; '.join(sorted(missing_open)))
    if missing_paths:
        raise ValueError('missing driverpath evidence: ' + '; '.join(sorted(missing_paths)))


if __name__ == '__main__':
    if sys.argv[1:] not in ([], ['--legacy'], ['--paths']):
        sys.exit('usage: driver-io-check.py [--legacy | --paths]')
    try:
        check(sys.stdin.buffer, legacy='--legacy' in sys.argv[1:], paths='--paths' in sys.argv[1:])
    except ValueError as error:
        sys.exit(str(error))
    print('driverio: required trace events and privacy format passed')
