#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test the packaged Darwin FEX runner: python3 -IB fex-x64-smoke.py ROOT [--work NEW_DIR].

Graphics probes open native macOS windows. --work keeps stdout, stderr and
result files, not the disposable HOME or Wine prefixes.
"""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
import uuid


RUNTIME = 'fex-darwin-x64'
TARGET = 'x64'
QUERY_TIMEOUT = 15
RUN_TIMEOUT = 300
FEX_MAPPINGS = {
    b'wineserver': b'bin/wineserver',
    b'services.exe': b'lib/wine/x86_64-unix/ntdll.so',
    b'winedevice.exe': b'lib/wine/x86_64-unix/ntdll.so',
}
ECHO_CODE = 0xFEDCBA98
ECHO_ARGS = ('0xFEDCBA98', '葡萄酒 🍇', '', '--something', '$HOME & | ; < > %PATH% ^ !',
             'a "quoted" path ending in \\', '')
# These are the only command strings in this test. Never insert CLI or host data.
CMD = r'C:\windows\system32\cmd.exe'
WRITE = r'echo FEX_SMOKE_A>C:\FineWineSmoke.txt'
READ = r'if exist C:\FineWineSmoke.txt (type C:\FineWineSmoke.txt) else (echo FEX_SMOKE_ABSENT)'


class Smoke:
    def __init__(self, root, work, home):
        self.runner = root / 'runner.py'
        self.echo = root / 'fex-x64-echo.exe'
        self.cjk = root / 'fex-x64-cjk.exe'
        self.probes = {
            'architecture': b'fex-x64-guest: PASS result=0',
            'driver': b'OrchardFexProbe: PASS',
        }
        backend = root / 'backend.json'
        info = json.loads(backend.read_bytes()) if backend.is_file() else {}
        if info.get('graphics') is True:
            self.probes['display'] = b'fex-x64-window: PASS'
            self.probes['d3d11'] = b'fex-x64-d3d: PASS'
            if info.get('d3d12'):
                self.probes['d3d12'] = b'd3d12-clear: ok'
        self.work = work
        self.jobs = {}
        tmp = home / 'tmp'
        tmp.mkdir()
        self.env = {k: os.environ[k] for k in ('PATH', 'LANG', 'LC_ALL', 'USER', 'LOGNAME', 'SHELL')
                    if k in os.environ}
        self.env.update(HOME=str(home), TMPDIR=str(tmp))
        self.prefixes = {}
        for name in ('A', 'B'):
            prefix = home / name
            prefix.mkdir()
            (prefix / 'runner-icons').mkdir()
            metadata = dict(id=str(uuid.uuid4()), name=name, runtimeID=RUNTIME, runnerTarget=TARGET)
            (prefix / 'finewine.json').write_text(json.dumps(metadata), encoding='utf-8')
            self.prefixes[name] = prefix

    def log(self, tag, suffix):
        return self.work / (tag + '.' + suffix)

    def start(self, tag, command, prefix=None, *options, args=()):
        argv = [sys.executable, '-IB', self.runner, command]
        if prefix:
            argv.extend(['--prefix', self.prefixes[prefix], '--target', TARGET])
        argv.extend(options)
        if command in ('launch', 'run-file'):
            for arg in args:
                argv.extend(['--arg', arg])
            argv.extend(['--wait', 'tree', '--result', self.log(tag, 'result.json')])
        print(f'[{tag}] {command}', flush=True)
        # Separate files preserve binary stdout and isolate concurrent launches.
        with self.log(tag, 'stdout').open('xb') as out, self.log(tag, 'stderr').open('xb') as err:
            child = subprocess.Popen(argv, env=self.env, cwd=self.prefixes.get(prefix, self.work),
                                     stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True)
            self.jobs[tag] = (child, time.monotonic())

    def failure(self, tag, reason):
        with self.log(tag, 'stderr').open('rb') as err:
            err.seek(max(0, os.fstat(err.fileno()).st_size - 2048))
            tail = err.read(2048).decode('utf-8', 'replace').strip()
        return RuntimeError(f'{tag}: {reason}' + (f'\n{tail}' if tail else ''))

    def require(self, tag, condition, reason):
        if not condition:
            raise self.failure(tag, reason)

    def wait(self, tag, timeout, code):
        child, started = self.jobs[tag]
        try:
            status = child.wait(timeout=max(0, started + timeout - time.monotonic()))
        except subprocess.TimeoutExpired:
            # Do not kill the controller before its stop command gets a chance.
            raise self.failure(tag, f'timed out after {timeout}s')
        self.require(tag, status == (code & 0xff), f'runner exited {status}, expected {code & 0xff}')
        return self.log(tag, 'stdout').read_bytes()

    def query(self, command, prefix=None, *options):
        tag = f'{prefix}-{command}' if prefix else command
        self.start(tag, command, prefix, *options)
        output = self.wait(tag, QUERY_TIMEOUT, 0)
        try:
            answer = json.loads(output)
        except ValueError:
            raise self.failure(tag, f'invalid JSON: {output[:256]!r}')
        self.require(tag, isinstance(answer, dict), 'expected a JSON object')
        return answer

    def finish(self, tag, code=0):
        output = self.wait(tag, RUN_TIMEOUT, code)
        try:
            result = json.loads(self.log(tag, 'result.json').read_bytes())
        except (OSError, ValueError) as e:
            raise self.failure(tag, f'missing or invalid --result: {e}')
        self.require(tag, isinstance(result, dict) and result.get('protocol') == 1
                     and result.get('status') == 'exited' and result.get('failure') is None
                     and type(result.get('exitCode')) is int and result['exitCode'] == code
                     and result.get('exitCodeHex') == f'0x{code:08X}', f'unexpected --result: {result!r}')
        return output

    def check_fex_mappings(self):
        lines = self.log('architecture', 'stderr').read_bytes().splitlines()
        for name, image in FEX_MAPPINGS.items():
            pattern = re.compile(rb'fex-darwin-x64: ' + re.escape(name) + rb' pid=[1-9][0-9]* via FEX, mapped '
                                 + re.escape(image))
            self.require('architecture', any(pattern.fullmatch(line) for line in lines),
                         f'missing live FEX mapping for {name.decode()}: {image.decode()}')

    def check_graphics(self, tag):
        # Match the same window within this launch. The overlay counter can
        # reset at destruction, so retain evidence from earlier wsd snapshots.
        shown, presented, two_frames = set(), set(), set()
        for line in self.log(tag, 'stderr').read_bytes().splitlines():
            if match := re.fullmatch(rb'wsd: window (\d+) shown by macOS', line):
                shown.add(match[1])
            elif match := re.fullmatch(rb'wsd: window (\d+) \[[^]]+\]: (.*)', line):
                fields = dict(re.findall(rb'\b(presented|overlay_presented)=(\d+)(?=\s|$)', match[2]))
                if int(fields.get(b'presented', 0)) >= 1:
                    presented.add(match[1])
                if int(fields.get(b'overlay_presented', 0)) >= 2:
                    two_frames.add(match[1])
            elif match := re.fullmatch(rb'neptune unixlib wsi \(wsd\): .*?\b(\d+) shown events\b.*'
                                       rb', window (\d+)', line):
                if int(match[1]) >= 2:
                    two_frames.add(match[2])

        self.require(tag, shown, 'missing wsd window shown by macOS')
        if tag == 'd3d12':
            # These flip-model windows have no GDI base layer. Both the
            # resized and waitable chain must reach the native compositor.
            self.require(tag, len(shown & two_frames) >= 2, 'expected at least two shown frames on each D3D12 window')
            return
        self.require(tag, shown & presented, 'no shown wsd window with presented >= 1')
        if tag == 'd3d11':
            self.require(tag, shown & presented & two_frames,
                         'expected overlay_presented >= 2 or at least two Neptune shown events for the same window')

    def run(self):
        hello = self.query('hello')
        self.require('hello', hello.get('protocol') == 1 and hello.get('runner') == RUNTIME, repr(hello))
        targets = self.query('targets').get('targets')
        self.require('targets', isinstance(targets, list) and len(targets) == 1 and isinstance(targets[0], dict)
                     and targets[0].get('id') == TARGET and targets[0].get('state') != 'unavailable', repr(targets))
        for name, prefix in self.prefixes.items():
            check = self.query('check', name)
            self.require(f'{name}-check', check.get('ok') is True, repr(check))
            programs = self.query('programs', name, '--icons', prefix / 'runner-icons').get('programs')
            self.require(f'{name}-programs', isinstance(programs, list) and len(programs) == len(self.probes)
                         and all(any(isinstance(p, dict) and p.get('key') == key for p in programs)
                                 for key in self.probes), repr(programs))

        for key, marker in self.probes.items():
            self.start(key, 'launch', 'A', '--app-key', key)
            output = self.finish(key)
            self.require(key, marker in output.splitlines(), f'missing {marker!r} in stdout: {output[-512:]!r}')
            if key == 'architecture':
                self.check_fex_mappings()
            elif key in ('display', 'd3d11', 'd3d12'):
                self.check_graphics(key)

        # Exercise file-based fonts, GDI and DirectWrite in an isolated prefix.
        self.start('cjk', 'run-file', 'A', '--file', self.cjk, args=('0',))
        output = self.finish('cjk')
        self.require('cjk', b'cjk: all checks passed' in output.splitlines(), 'missing CJK result')

        self.start('echo', 'run-file', 'A', '--file', self.echo, args=ECHO_ARGS)
        output = self.finish('echo', ECHO_CODE)
        expected = b''.join(s.encode('utf-8') + b'\0' for s in (r'C:\FineWineInput\input.exe', *ECHO_ARGS))
        self.require('echo', output == expected, f'expected {expected!r}, got {output[:512]!r}')

        self.start('A-write', 'launch', 'A', '--path', CMD, args=('/d', '/c', WRITE))
        self.finish('A-write')
        # Start both fresh runner invocations before waiting for either one.
        for name in self.prefixes:
            self.start(f'{name}-read', 'launch', name, '--path', CMD, args=('/d', '/c', READ))
        for tag, marker in (('A-read', b'FEX_SMOKE_A'), ('B-read', b'FEX_SMOKE_ABSENT')):
            output = self.finish(tag)
            self.require(tag, output.rstrip(b'\r\n') == marker, f'expected {marker!r}, got {output[:512]!r}')

    def cleanup(self):
        errors = []
        for name in self.prefixes:
            try:
                reply = self.query('stop', name, '--force')
                if reply.get('stopped') not in (0, 1):
                    errors.append(f'{name}-stop: {reply!r}')
            except Exception as e:
                errors.append(str(e))
        # A failed or timed-out stop must not skip the other prefix or leave a
        # controller behind. TERM lets the runner shut its own backend down first.
        for tag, (child, _) in self.jobs.items():
            if child.poll() is not None:
                continue
            try:
                child.terminate()
                try:
                    child.wait(timeout=QUERY_TIMEOUT)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired) as e:
                errors.append(f'{tag}: {e}')
        for error in errors:
            print(f'cleanup: {error}', file=sys.stderr)
        return not errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime_root', type=Path)
    parser.add_argument('--work', type=Path, help='new directory in which to keep logs and JSON results')
    args = parser.parse_args()
    root = args.runtime_root.resolve(strict=True)
    for name in ('runner.py', 'fex-x64-echo.exe', 'fex-x64-cjk.exe'):
        if not (root / name).is_file():
            parser.error(f'missing {root / name}')
    with ExitStack() as stack:
        if args.work is None:
            work = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='fex-x64-smoke-'))).resolve()
        else:
            work = args.work.absolute()
            if work.resolve().is_relative_to(root):
                parser.error('--work must be outside the runtime')
            work.mkdir(mode=0o700, exist_ok=False)
            print(f'Logs: {work}', flush=True)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=work, prefix='home-')))
        smoke = Smoke(root, work, home)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            smoke.run()
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            clean = smoke.cleanup()
        if not clean:
            raise RuntimeError('runner cleanup failed')
    print('fex-x64-smoke: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, json.JSONDecodeError) as error:
        sys.exit(f'fex-x64-smoke: FAIL: {error}')
