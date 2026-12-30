#!/usr/bin/env python3
"""Offline contract tests. Only the copied runner and a fake run-fex are executed."""

import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


RUNNER = Path(__file__).resolve().parents[1] / 'scripts/fex-x64/runner.py'
RUNTIME = 'fex-darwin-x64'
FAKE_BACKEND = r'''
import json, os, signal, subprocess, sys, time
from pathlib import Path

if len(sys.argv) == 2:
    # The wrapper exits immediately on TERM, but its guest takes time to stop.
    state = Path(sys.argv[1])
    def shutdown(*args):
        (state / 'draining').touch()
        deadline = time.monotonic() + 10
        while not (state / 'release').exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        (state / 'drained').touch()
        sys.exit(0)
    signal.signal(signal.SIGTERM, shutdown)
    (state / 'ready').touch()
    time.sleep(20)
    sys.exit(0)

root = Path(__file__).parent
state, request = map(Path, sys.argv[1:])
assert state.is_absolute() and request.is_absolute()
assert 'WINEPREFIX' not in os.environ
assert not (state / 'exit-code').exists()
config = json.loads((root / 'behavior').read_text())
if config.get('ignore_term'):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
record = dict(state=str(state), request=str(request), files=sorted(p.name for p in request.iterdir()),
              argv=(request / 'argv').read_bytes().decode('utf-8'),
              cwd=(request / 'cwd').read_bytes().decode('utf-8'),
              settings=json.loads((request / 'options').read_bytes()))
if (request / 'input.exe').exists():
    record['input'] = (request / 'input.exe').read_bytes().hex()
with (root / 'calls').open('a') as f:
    print(json.dumps(record), file=f)
sys.stdout.buffer.write(b'guest\x00\xffoutput')
sys.stderr.write(config.get('diagnostic', 'backend diagnostic\n'))
if config.get('wrapper'):
    # Do not rely on inheriting the lock FD or a pipe to detect the slow child.
    subprocess.run([sys.executable, __file__, state], close_fds=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
elif config.get('wait'):
    (state / 'ready').touch()
    time.sleep(30)
if config.get('code', '0\n') is not None:
    (state / 'exit-code').write_bytes(config.get('code', '0\n').encode())
sys.exit(config.get('status', 0))
'''


class RunnerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / 'Installed FEX'
        self.home = self.base / ('Long home ' * 10 + '用户')
        self.root.mkdir()
        self.home.mkdir()
        self.runner = self.root / 'runner.py'
        shutil.copy(RUNNER, self.runner)
        self.assets = ('bin/fexdarwin-run', 'bin/wsd', 'probes/wine-session.sh', 'verify-images.py',
                       'sysroot/bin/sh', 'opt/wine-devel/bin/wine', 'opt/wine-devel/bin/wineserver')
        for name in self.assets:
            item = self.root / name
            item.parent.mkdir(parents=True, exist_ok=True)
            item.touch(mode=0o700)
        backend = self.root / 'run-fex'
        backend.write_text('#!' + sys.executable + '\n' + FAKE_BACKEND)
        backend.chmod(0o700)
        self.behavior()
        self.prefix = self.base / 'FineWine prefix'
        self.metadata = dict(id=str(uuid.uuid4()).upper(), runtimeID=RUNTIME, runnerTarget='x64')
        self.state_root = self.home / 'Library/Application Support/FineWine-FEX-Darwin'
        self.state = self.state_root / self.metadata['id'].lower()
        self.write_prefix(self.prefix)
        self.result = self.base / 'run.result.json'
        self.env = dict(HOME=str(self.home), TMPDIR=str(self.base), PATH=str(self.root),
                        WINEPREFIX=str(self.base / 'must not inherit'))

    def write_prefix(self, directory, **changes):
        directory.mkdir(exist_ok=True)
        (directory / 'finewine.json').write_text(json.dumps(dict(self.metadata, **changes)))

    def behavior(self, **kwargs):
        (self.root / 'behavior').write_text(json.dumps(kwargs))

    def calls(self):
        return [json.loads(line) for line in (self.root / 'calls').read_text().splitlines()]

    def argv(self, command, *args, prefix=None, target='x64'):
        argv = [sys.executable, '-B', self.runner, command]
        if command not in ('hello', 'targets'):
            argv.extend(['--prefix', prefix or self.prefix])
            if command != 'running':
                argv.extend(['--target', target])
        return [*argv, *args]

    def call(self, *args, status=0, **kwargs):
        p = subprocess.run(self.argv(*args, **kwargs), env=self.env, cwd=self.prefix,
                           capture_output=True, timeout=8)
        self.assertEqual(p.returncode, status, (args, p.stdout, p.stderr))
        self.assertNotIn(b'Traceback', p.stderr)
        return p

    def query(self, *args, **kwargs):
        return json.loads(self.call(*args, **kwargs).stdout)

    def test_queries_are_offline(self):
        hello = self.query('hello')
        self.assertEqual((hello['protocol'], hello['runner'], hello['features']), (1, RUNTIME, ['fex.darwin.v1']))
        self.assertEqual([t['id'] for t in self.query('targets')['targets']], ['x64'])
        self.assertTrue(self.query('check')['ok'])
        programs = self.query('programs', '--icons', self.base / 'icons')['programs']
        self.assertEqual({p['key']: p['path'] for p in programs}, {
            'architecture': r'C:\windows\system32\fex-x64-guest.exe',
            'driver': r'C:\windows\system32\fex-x64-driver.exe',
            'display': r'C:\windows\system32\fex-x64-window.exe',
            'd3d11': r'C:\windows\system32\fex-x64-d3d.exe',
        })
        for program in programs:
            self.assertTrue(program['path'].startswith('C:\\windows\\'))
            self.assertEqual(program['source'], 'start_menu')
        self.assertEqual(self.query('running'), {'running': []})
        self.assertEqual(self.query('stop', '--force'), {'stopped': 0})
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def assert_invalid_prefix(self, **kwargs):
        answer = self.query('check', status=1, **kwargs)
        self.assertFalse(answer['ok'])
        self.assertTrue(answer['reason'])
        self.call('launch', '--app-key', 'architecture', status=126, **kwargs)

    def test_dedicated_runner_prefix_only(self):
        self.assert_invalid_prefix(target='other')
        metadata = self.prefix / 'finewine.json'
        metadata.unlink()
        self.assert_invalid_prefix()
        for data in ('{', '[]', '{}', 'null'):
            metadata.write_text(data)
            self.assert_invalid_prefix()
        for changes in [dict(id=None), dict(id='../../x'), dict(id='0' * 32),
                        dict(runtimeID='wine'), dict(runnerTarget=None), dict(runnerTarget='arm64')]:
            with self.subTest(changes=changes):
                self.write_prefix(self.prefix, **changes)
                self.assert_invalid_prefix()
        self.write_prefix(self.prefix)
        for marker in ('system.reg', 'drive_c', 'dosdevices'):
            path = self.prefix / marker
            if marker == 'dosdevices':
                path.symlink_to('missing')
            else:
                path.touch()
            self.assert_invalid_prefix()
            path.unlink()
        self.assertFalse(self.state_root.exists())
        self.assertFalse((self.root / 'calls').exists())

    def test_incomplete_installation(self):
        for name in (*self.assets, 'run-fex'):
            with self.subTest(name=name):
                component = self.root / name
                missing = component.rename(self.root / 'missing')
                self.assertIn(name, self.query('check', status=1)['reason'])
                self.call('tool', '--tool', 'cmd', '--result', self.result, status=125)
                self.assertEqual(json.loads(self.result.read_text())['failure'], 'runner')
                missing.rename(component)
        (self.root / 'run-fex').chmod(0o600)
        self.call('launch', '--app-key', 'architecture', status=125)
        self.assertFalse((self.root / 'calls').exists())

    def test_launch_bytes_streams_and_result(self):
        self.behavior(code='3221225477\n', diagnostic='backend diagnostic')
        path, cwd = r'C:\Program Files\测试.exe', r'C:\工作 目录'
        args = ['--something', 'two words', '', '$HOME; $(touch surprise) & "x"', '--result', 'other', '🍇', '']
        p = self.call('launch', '--path', path, '--cwd', cwd, *[s for a in args for s in ('--arg', a)],
                      '--wait', 'tree', '--result', self.result, status=5)
        self.assertEqual(p.stdout, b'guest\x00\xffoutput')
        self.assertIn(b'backend diagnostic', p.stderr)
        self.assertEqual(p.stderr.splitlines()[-1], b'fex-darwin-x64: exit 3221225477 (0xC0000005)')
        result = json.loads(self.result.read_text())
        self.assertEqual((result['protocol'], result['status'], result['exitCode'], result['exitCodeHex']),
                         (1, 'exited', 3221225477, '0xC0000005'))
        self.assertIsNone(result['failure'])
        self.assertEqual(stat.S_IMODE(self.result.stat().st_mode), 0o600)
        call, = self.calls()
        self.assertEqual(Path(call['state']), self.state)
        self.assertFalse(Path(call['request']).exists())
        self.assertEqual(call['files'], ['argv', 'cwd', 'options'])
        self.assertEqual(call['argv'], '\0'.join([path, *args, '']))
        self.assertEqual(call['cwd'], cwd)
        self.assertEqual([p.name for p in self.prefix.iterdir()], ['finewine.json'])

    def test_verification_app_keys(self):
        self.call('launch', '--app-key', 'architecture')
        self.call('launch', '--app-key', 'driver')
        calls = self.calls()
        self.assertEqual([c['argv'] for c in calls], [
            r'C:\windows\system32\fex-x64-guest.exe' + '\0--services\0',
            r'C:\windows\system32\fex-x64-driver.exe' + '\0'])
        self.assertEqual(len({c['request'] for c in calls}), len(calls))
        self.assertTrue(all(c['cwd'] == '' and not Path(c['request']).exists() for c in calls))

    def test_fex_options_are_typed_and_isolated(self):
        self.write_prefix(self.prefix, settings={'fastX87': True, 'translateSingleBlocks': True,
                                                'checkRewrittenCode': 'yes', 'unknown': 'ignored', 'compactBlockRecords': False})
        self.call('launch', '--app-key', 'architecture')
        other = self.base / 'other'
        self.write_prefix(other, id=str(uuid.uuid4()), settings={'checkRewrittenCode': True})
        self.call('launch', '--app-key', 'driver', prefix=other)
        a, b = self.calls()
        self.assertEqual(a['settings'], dict(fastX87=True, translateSingleBlocks=True,
                                             checkRewrittenCode=False, compactBlockRecords=False, graphics=False, probe=True))
        self.assertFalse(b['settings']['fastX87'])
        self.assertTrue(b['settings']['compactBlockRecords'])
        self.assertTrue(b['settings']['checkRewrittenCode'])
        self.assertNotEqual(a['state'], b['state'])

    def test_graphical_probes_and_tools_are_explicit(self):
        self.call('launch', '--app-key', 'display')
        self.call('tool', '--tool', 'notepad')
        self.call('tool', '--tool', 'cmd', status=126)
        display, notepad = self.calls()
        self.assertTrue(display['settings']['graphics'])
        self.assertTrue(notepad['settings']['graphics'])
        self.assertFalse(notepad['settings']['probe'])
        self.assertEqual(notepad['argv'], r'C:\windows\system32\notepad.exe' + '\0')

    def test_no_legacy_backend_fallback(self):
        self.write_prefix(self.prefix, runtimeID='fex-linux-x64')
        self.assert_invalid_prefix()
        self.assertFalse((self.root / 'calls').exists())

    def test_only_one_explicit_regular_exe_is_copied(self):
        exe = self.base / 'installer 安装.EXE'
        exe.write_bytes(b'MZ\0\xff')
        (self.base / 'other.exe').write_bytes(b'other')
        self.call('run-file', '--file', exe, '--arg', '--quiet', '--arg', '', '--wait', 'tree')
        call, = self.calls()
        self.assertEqual(call['files'], ['argv', 'cwd', 'input.exe', 'options'])
        self.assertEqual(call['argv'], r'C:\FineWineInput\input.exe' + '\0--quiet\0\0')
        self.assertEqual(call['cwd'], '')
        self.assertEqual(call['input'], exe.read_bytes().hex())
        self.assertFalse(Path(call['request']).exists())
        (self.base / 'link.exe').symlink_to(exe)
        (self.base / 'directory.exe').mkdir()
        (self.base / 'setup.msi').touch()
        os.mkfifo(self.base / 'pipe.exe')
        for name in ('link.exe', 'directory.exe', 'setup.msi', 'pipe.exe', 'absent.exe'):
            self.call('run-file', '--file', self.base / name, status=126)
        self.call('run-file', '--file', '../other.exe', status=126)
        self.assertEqual(len(self.calls()), 1)

    def test_invalid_selections_never_fall_back(self):
        for status, command, *args in [
            (126, 'tool', '--tool', 'arbitrary'), (126, 'launch', '--app-key', 'architecture.exe'),
            (127, 'launch', '--path', '/tmp/host.exe'), (127, 'launch', '--path', r'Z:\test.exe'),
            (127, 'launch', '--path', r'C:\..\test.exe'), (127, 'launch', '--path', 'C:relative.exe'),
            (127, 'launch', '--app-key', 'driver', '--cwd', r'\\host\share'),
            (127, 'launch', '--app-key', 'driver', '--path', r'C:\test.exe'),
            (127, 'launch', '--app-key', 'driver', '--wait', 'none'), (127, 'run-file')]:
            with self.subTest(args=args):
                self.result.unlink(missing_ok=True)
                p = self.call(command, *args, '--result', self.result, status=status)
                result = json.loads(self.result.read_text())
                self.assertEqual(result['status'], 'failed')
                self.assertEqual(result['failure'], 'refused' if status == 126 else 'usage')
                self.assertIn(f"failed {result['failure']}: ".encode(), p.stderr)
        self.assertFalse((self.root / 'calls').exists())

    def test_exit_code_is_fresh_strict_and_independent_of_backend_status(self):
        for code in (125, 126, 127, 137, 143, 4294967295):
            self.behavior(code=str(code))
            self.call('launch', '--app-key', 'driver', '--result', self.result, status=code & 255)
            result = json.loads(self.result.read_text())
            self.assertEqual((result['status'], result['exitCode']), ('exited', code))
        for code, status in [(None, 0), ('0\n', 1), ('', 0), ('-1', 0), ('4294967296', 0),
                             ('0x1', 0), (' 1 ', 0), ('2\n3', 0), ('3\n\n', 0)]:
            with self.subTest(code=code, status=status):
                self.behavior(code=code, status=status)
                p = self.call('launch', '--app-key', 'driver', '--result', self.result, status=125)
                self.assertIn(b'fex-darwin-x64: failed runner:', p.stderr.splitlines()[-1])
                result = json.loads(self.result.read_text())
                self.assertEqual((result['status'], result['failure'], result['exitCode']),
                                 ('failed', 'runner', None))
        self.assertTrue(all(not Path(c['request']).exists() for c in self.calls()))

    def background(self, *args, prefix):
        p = subprocess.Popen(self.argv(*args, prefix=prefix), env=self.env, cwd=prefix,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        def cleanup():
            if p.poll() is None:
                p.terminate()
            p.communicate(timeout=15)

        self.addCleanup(cleanup)
        return p

    def wait_for(self, path, p):
        end = time.monotonic() + 5
        while not path.exists():
            if p.poll() is not None:
                self.fail(p.communicate())
            if time.monotonic() > end:
                self.fail(f'fake backend did not create {path.name}')
            time.sleep(0.02)

    def start(self, prefix, state, result, **options):
        self.behavior(wait=True, **options)
        p = self.background('launch', '--path', r'C:\Test\Wait.exe', '--result', result, prefix=prefix)
        self.wait_for(state / 'ready', p)
        return p

    def assert_terminated(self, process, result, code):
        _, err = process.communicate(timeout=5)
        self.assertEqual(process.returncode, code, err)
        self.assertEqual(err.splitlines()[-1], b'fex-darwin-x64: terminated')
        data = json.loads(result.read_text())
        self.assertEqual(data['status'], 'terminated')
        self.assertIsNone(data['exitCode'])

    def test_exclusive_uuid_durable_owner_and_scoped_stop(self):
        p = self.start(self.prefix, self.state, self.result)
        launch, = self.query('running')['running']
        self.assertEqual(launch['name'], 'Wait.exe')
        self.assertTrue(launch['launch'])
        self.call('launch', '--app-key', 'driver', status=126)
        copy = self.base / 'copy'
        self.write_prefix(copy, id=self.metadata['id'].lower())
        self.assert_invalid_prefix(prefix=copy)
        self.call('stop', '--force', prefix=copy, status=126)
        self.call('running', prefix=copy, status=126)
        other = self.base / 'second'
        other_id = str(uuid.uuid4())
        self.write_prefix(other, id=other_id)
        other_result = self.base / 'second.json'
        q = self.start(other, self.state_root / other_id, other_result, ignore_term=True)
        self.assertEqual(self.query('stop', '--force', prefix=other), {'stopped': 1})
        self.assert_terminated(q, other_result, 137)
        self.assertEqual(self.query('running')['running'], [launch])
        self.assertEqual(self.query('stop'), {'stopped': 1})
        self.assert_terminated(p, self.result, 143)
        self.assertEqual(self.query('running'), {'running': []})
        self.assertEqual(self.query('stop', '--force'), {'stopped': 0})
        self.assert_invalid_prefix(prefix=copy)
        self.assertEqual(len(self.calls()), 2)
        self.behavior()
        self.call('launch', '--app-key', 'driver')

    def test_sigterm_to_runner_stops_backend(self):
        p = self.start(self.prefix, self.state, self.result)
        p.terminate()
        self.assert_terminated(p, self.result, 143)
        self.assertEqual(self.query('running'), {'running': []})
        self.assertFalse(Path(self.calls()[0]['request']).exists())

    def test_lock_covers_guest_shutdown_after_wrapper_exits(self):
        p = self.start(self.prefix, self.state, self.result, wrapper=True)
        self.behavior()
        stop = self.background('stop', prefix=self.prefix)
        try:
            self.wait_for(self.state / 'draining', p)
            self.assertEqual(len(self.query('running')['running']), 1)
            self.call('launch', '--app-key', 'driver', status=126)
            self.assertTrue(Path(self.calls()[0]['request']).is_dir())
            self.assertIsNone(stop.poll())
        finally:
            (self.state / 'release').touch()
        out, err = stop.communicate(timeout=5)
        self.assertEqual(stop.returncode, 0, err)
        self.assertEqual(json.loads(out), {'stopped': 1})
        self.assertTrue((self.state / 'drained').exists())
        self.assert_terminated(p, self.result, 143)
        self.call('launch', '--app-key', 'driver')

    def test_force_can_interrupt_shutdown(self):
        p = self.start(self.prefix, self.state, self.result, wrapper=True, ignore_term=True)
        p.terminate()
        self.wait_for(self.state / 'draining', p)
        self.assertEqual(self.query('stop', '--force'), {'stopped': 1})
        self.assert_terminated(p, self.result, 137)
        self.assertFalse((self.state / 'drained').exists())
        self.assertEqual(self.query('running'), {'running': []})


if __name__ == '__main__':
    unittest.main()
