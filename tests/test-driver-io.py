# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline checks for the driver trace options and verifier. Never start Wine."""

from pathlib import Path
import runpy
import subprocess
import sys
import unittest


RUNTIME = Path(__file__).parent / 'runtime'
VERIFIER = RUNTIME / 'driver-io-check.py'
check = runpy.run_path(str(VERIFIER))['check']


class TraceOptions(unittest.TestCase):
    def options(self, *args):
        # Execute only option parsing, stopping before even resolving paths.
        source = (RUNTIME / 'driver-checks.sh').read_text()
        start = source.index('export WINEDEBUG=-all\n')
        end = source.index('\nhere=', start)
        code = source[start:end] + """
/bin/bash -euc '
    [ "${WINELOADER-unset}:${FINEWINE_LOADER-unset}" = unset:unset ]
    [ "$FINEWINE_DOCK_NAMES:$FINEWINE_GAME_PRESENCE" = 0:0 ]
    printf "%s:%s" "$WINEDEBUG" "${FINEWINE_DEVICE_OPEN-unset}"
'
"""
        env = {} if '--trace-driver-io' in args else {'WINEDEBUG': '+all', 'FINEWINE_DEVICE_OPEN': '1'}
        env.update(WINELOADER='other', FINEWINE_LOADER='other.app/Contents/MacOS/wine',
                   FINEWINE_DOCK_NAMES='1', FINEWINE_GAME_PRESENCE='1')
        return subprocess.run(['/bin/bash', '-euc', code, 'options', 'rt', 'src', 'obj', *args],
                              env=env, capture_output=True, text=True)

    def test_channels(self):
        io, wdf = '--trace-driver-io', '--trace-wdf'
        base = '-all,+timestamp,+pid'
        framework = base + ',trace+wdfldr,trace+driverinit'
        both = framework + ',trace+driverio'
        for args, expected in [((), '-all'), ((wdf,), framework), ((io,), base + ',trace+driverio'),
                               ((wdf, io), both), ((io, wdf), both), ((io, wdf, wdf, io), both)]:
            with self.subTest(args=args):
                result = self.options(*args)
                expected += ':1' if io in args else ':unset'
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, expected, ''))

    def test_unknown_option(self):
        self.assertEqual(self.options('--trace-driver-io', '--unknown').returncode, 2)


# Synthetic single-architecture evidence, independent of the checker's allowlist.
EVENTS = '''IoCreateDevice Register named device status 0.
IoCreateDevice Register unnamed device status 0.
IoCreateDeviceSecure Register named device status 0.
IoCreateDeviceSecure Register generated device status 0.
IoCreateDeviceSecure Register named device status 0xc000000d.
IoCreateDeviceSecure Register named device status 0xc0000079.
IoCreateSymbolicLink Publish link status 0.
IoCreateSymbolicLink Publish link status 0xc0000035.
IoCreateUnprotectedSymbolicLink Publish link status 0xc0000035.
IoDeleteSymbolicLink Open link for deletion status 0.
IoDeleteDevice Delete device status 0.
open_local_file Local lookup status 0.
open_local_file Local lookup status 0xc0000034.
open_local_file Local lookup status 0xc00000bb.
ObReferenceObjectByName Driver lookup status 0.
ObReferenceObjectByName Driver lookup status 0x80000011.
ObReferenceObjectByName Driver lookup status 0xc0000056.
dispatch_irp_completion Complete query-info status 0x80000005.'''.splitlines()
for op, returned, completed in [('create', '0', '0'), ('control', '0', '0'), ('cleanup', '0', '0'),
                                ('close', '0', '0'), ('query-info', '0x103', '0'),
                                ('read', '0x103', '0xc0000120'), ('cancel', '0', None)]:
    EVENTS.extend([f'dispatch_request Begin {op}.', f'dispatch_request Return {op} status {returned}.'])
    if completed:
        EVENTS.append(f'dispatch_irp_completion Complete {op} status {completed}.')


def records(events):
    prefixes = ('', 'af:', '123abc:0005:', '123.456:01:abcd0:')
    return [f'{prefixes[i % len(prefixes)]}trace:driverio:{event}\r\n'.encode()
            for i, event in enumerate(events)]


LEGACY_SERVER = [
    b'0.001:abcd:device-open:lookup host=0000 status=c000003a\n',
    b'154.999:0004:device-open:handle host=12345 status=c0000022\n',
    b'154.999:abcd1234:device-open:open host=0024 status=c0000022\r\n',
    b'155.000:abcd:device-open:handoff host=0024 status=00000103\n',
]
LEAVES = [b'0.002:abcd:device-open:lookup-' + ns + b' host=0000 status=c0000034\n'
          for ns in (b'dos', b'drive', b'device', b'pipe')]
SERVER = LEGACY_SERVER + LEAVES


class TraceEvidence(unittest.TestCase):
    def test_interleaved_and_unrelated(self):
        extra = ['dispatch_request Begin write.', 'IoCreateDevice Register generated device status 0.']
        other = [b'00ab:trace:wdfldr:unrelated\xff\n', b'other diagnostics\n',
                 b'1.020:0012:device-open:fd host=1234 status=c0000001\n',
                 b'1.023:0012:device-open:prepare host=1234 status=c0000022\n',
                 b'1.234:0012:device-open:lookup-device host=0000 status=c0000022\n']
        check(SERVER[::-1] + records(reversed(EVENTS)) + other + records(extra + extra) + SERVER)

    def test_missing_evidence(self):
        for i, event in enumerate(EVENTS):
            with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'missing'):
                check(records(EVENTS[:i] + EVENTS[i + 1:]) + SERVER)
        with self.assertRaisesRegex(ValueError, 'missing'):
            check([b'00ab:trace:driverinit:unrelated\n'])

    def test_privacy_even_after_all_required_events(self):
        for extra in (r'IoCreateDevice Register named device \\Device\\PRIVATE status 0.',
                      'dispatch_request Begin control code 0x1234.',
                      'dispatch_request Return control status 0. size 12',
                      'dispatch_request Complete control status 0.',
                      'dispatch_irp_completion Complete read status 0x100000000.',
                      'dispatch_request Begin PRIVATE.', 'PRIVATE Begin read.',
                      'open_local_file Local lookup status 0.\x00PRIVATE'):
            with self.subTest(extra=extra), self.assertRaisesRegex(ValueError, 'public format'):
                check(records(EVENTS + [extra]) + SERVER)

    def test_server_evidence_by_stage(self):
        check(records(EVENTS) + SERVER)
        for i, event in enumerate(SERVER):
            remaining = SERVER[:i] + SERVER[i + 1:]
            if event in LEAVES:
                remaining.append(event.replace(b'c0000034', b'c000003a'))
            elif b':lookup ' not in event:
                remaining.append(event.split(b'status=')[0] + b'status=00000000\n')
            for legacy in (False, True):
                with self.subTest(event=event, legacy=legacy), self.assertRaisesRegex(ValueError, 'missing device-open'):
                    check(records(EVENTS) + remaining, legacy=legacy)

    def test_server_format_and_host(self):
        for bad in (b'lookup host=0004 status=c0000034', b'lookup host=0000 status=00000000',
                    b'lookup-dos host=0004 status=c0000034', b'lookup-device host=0000 status=00000103',
                    b'lookup-drive host=0004 status=c0000034', b'lookup-drive host=0000 status=00000000',
                    b'lookup-drive host=0000 status=c0000034 name=X:',
                    b'lookup-pipe host=0000 status=00000000', b'lookup-PRIVATE host=0000 status=c0000034',
                    b'open host=0000 status=c0000022', b'fd host=0000 status=c0000001',
                    b'handle host=0000 status=c0000022', b'handoff host=0000 status=00000103',
                    b'prepare host=0000 status=c0000001', b'handoff host=0abc status=0x103',
                    b'handle host=123 status=c0000022', b'open host=0001 status=c0000022 name=PRIVATE',
                    b'unknown host=0004 status=c0000022', b'open host=0004 status=c00000220'):
            for legacy in (False, True):
                with self.subTest(bad=bad, legacy=legacy), self.assertRaisesRegex(ValueError, 'public format'):
                    check(records(EVENTS) + SERVER + [b'1.023:0012:device-open:' + bad + b'\n'], legacy=legacy)

    def test_legacy_requires_complete_evidence(self):
        # 0259/0260 reported missing drive letters as ordinary DOS names.
        old_dos = [line.replace(b'lookup-drive', b'lookup-dos') for line in SERVER]
        for server in ([], LEGACY_SERVER, old_dos):
            with self.assertRaisesRegex(ValueError, 'missing device-open'):
                check(records(EVENTS) + server)
            check(records(EVENTS) + server, legacy=True)
        check(records(EVENTS) + SERVER, legacy=True)
        for partial in (LEGACY_SERVER[:1], LEGACY_SERVER + LEAVES[:1],
                        LEGACY_SERVER + [LEAVES[0].replace(b'c0000034', b'c0000022')]):
            with self.assertRaisesRegex(ValueError, 'missing device-open'):
                check(records(EVENTS) + partial, legacy=True)

    def test_no_input_echo(self):
        data = b''.join(records(EVENTS) + SERVER) + b'UNRELATED\xff\ntrace:driverio:PRIVATE\xff\n'
        data += b'1.023:0012:device-open:open host=0001 status=c0000022 SERVER_SECRET\xff\n'
        result = subprocess.run([sys.executable, '-B', str(VERIFIER)], input=data, capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b'public format', result.stderr)
        for secret in (b'UNRELATED', b'PRIVATE', b'SERVER_SECRET'):
            self.assertNotIn(secret, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
