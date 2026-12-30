#!/usr/bin/python3 -IB
"""FineWine runner v1 for the native Darwin/FEX x64 backend."""

import argparse
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parent
RUNTIME = 'fex-darwin-x64'
TARGET = 'x64'
STATE_ROOT = Path.home().absolute() / 'Library/Application Support/FineWine-FEX-Darwin'
CONTROL = 'runner.sock'
RUN_COMMANDS = ('launch', 'tool', 'run-file')
SYSTEM = 'C:\\windows\\system32\\'
PROGRAMS = {
    'architecture': ('Verify x64 architecture and services', SYSTEM + 'fex-x64-guest.exe', ('--services',)),
    'driver': ('Verify x64 driver', SYSTEM + 'fex-x64-driver.exe', ()),
    'display': ('Verify Cocoa display', SYSTEM + 'fex-x64-window.exe', ()),
    'd3d11': ('Verify D3D11 on Metal', SYSTEM + 'fex-x64-d3d.exe', ()),
}


TOOLS = {
    'notepad': SYSTEM + 'notepad.exe', 'regedit': r'C:\windows\regedit.exe',
    'control': SYSTEM + 'control.exe', 'taskmgr': SYSTEM + 'taskmgr.exe',
    'explorer': SYSTEM + 'explorer.exe', 'appsfeatures': SYSTEM + 'uninstaller.exe',
    'settings': SYSTEM + 'winecfg.exe',
}


class Failure(Exception):
    def __init__(self, kind, reason):
        super().__init__(reason)
        self.kind = kind


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Failure('usage', message)


def parse(command, words, args):
    parser = Parser(add_help=False, allow_abbrev=False)
    if command not in ('hello', 'targets'):
        if command not in ('check', 'programs', 'running', 'stop', *RUN_COMMANDS):
            parser.error('unknown command: ' + command)
        parser.add_argument('--prefix', required=True, type=Path)
        parser.add_argument('--target', required=command != 'running', default=TARGET)
    if command == 'programs':
        parser.add_argument('--icons')
    if command == 'stop':
        parser.add_argument('--force', action='store_true')
    if command in ('launch', 'run-file'):
        parser.add_argument('--wait', choices=['tree'])
        parser.add_argument('--arg', action='append', default=[])
    if command == 'launch':
        item = parser.add_mutually_exclusive_group(required=True)
        item.add_argument('--path')
        item.add_argument('--app-key')
        parser.add_argument('--cwd', default='')
    if command == 'tool':
        parser.add_argument('--tool', required=True)
    if command == 'run-file':
        parser.add_argument('--file', required=True, type=Path)

    # FineWine sends e.g. --arg --name. Protect those pairs and find --result
    # before parsing so even a usage error can be reported in the result file.
    iterator = iter(words)
    argv = []
    for word in iterator:
        if word == '--arg':
            value = next(iterator, None)
            if value is None:
                parser.error('--arg requires a value')
            word = '--arg=' + value
        elif command in RUN_COMMANDS and word == '--result':
            path = next(iterator, None)
            if not path or args.result is not None:
                parser.error('expected one --result path')
            args.result = Path(path).absolute()
            continue
        argv.append(word)
    parser.parse_args(argv, namespace=args)


def installation():
    for name in ('bin/fexdarwin-run', 'bin/wsd', 'run-fex', 'probes/wine-session.sh', 'verify-images.py',
                 'sysroot/bin/sh', 'opt/wine-devel/bin/wine', 'opt/wine-devel/bin/wineserver'):
        path = ROOT / name
        if not path.is_file() or not os.access(path, os.X_OK if name != 'verify-images.py' else os.R_OK):
            raise Failure('runner', f'missing or inaccessible runtime component: {name}')


def regular_file(path):
    # Check the opened file, not just its name. In particular, never block on a FIFO.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(f'not a regular file: {path}')
    return os.fdopen(fd, 'rb')


def prefix_state(args):
    if args.target != TARGET:
        raise Failure('refused', 'only the x64 target is available')
    try:
        prefix = args.prefix.resolve(strict=True)
        with regular_file(prefix / 'finewine.json') as f:
            metadata = json.load(f)
        value = metadata['id']
        if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower():
            raise ValueError('invalid UUID')
    except (OSError, ValueError, KeyError, TypeError, RuntimeError) as e:
        raise Failure('refused', f'invalid finewine.json or prefix UUID: {e}')
    if metadata.get('runtimeID') != RUNTIME or metadata.get('runnerTarget') != TARGET:
        raise Failure('refused', 'not a dedicated fex-darwin-x64/x64 prefix')
    for marker in ('system.reg', 'drive_c', 'dosdevices'):
        if os.path.lexists(prefix / marker):
            raise Failure('refused', f'local Wine prefix contains {marker}')
    state = STATE_ROOT / value.lower()
    if STATE_ROOT.is_symlink() or state.is_symlink() or state.resolve().is_relative_to(prefix):
        raise Failure('refused', 'unsafe FEX state directory')
    return prefix, state


def check_owner(state, prefix):
    try:
        with regular_file(state / 'runner.owner') as f:
            if f.read() != os.fsencode(prefix):
                raise Failure('refused', 'this UUID already belongs to another prefix')
    except FileNotFoundError:
        return False
    return True


def guest_path(path):
    tail = path[3:]
    if (path[:3].upper() != 'C:\\' or re.search(r'[\x00-\x1f/:*?"<>|]', tail)
            or any(part in ('.', '..') for part in tail.split('\\'))):
        raise Failure('usage', 'expected an absolute C:\\ path')
    return 'C:\\' + tail


def program(command, args):
    if command == 'tool':
        if args.tool not in TOOLS:
            raise Failure('refused', f'tool {args.tool} is unavailable: no interactive console or unknown tool')
        return args.tool, [TOOLS[args.tool]], ''
    if command == 'run-file':
        if not args.file.is_absolute() or args.file.suffix.lower() != '.exe':
            raise Failure('refused', 'run-file requires an absolute path to a local .exe file')
        return args.file.name, [r'C:\FineWineInput\input.exe', *args.arg], ''
    if args.path is not None:
        path = guest_path(args.path)
        if not path.lower().endswith('.exe'):
            raise Failure('refused', 'launch requires a guest .exe path')
        name, argv = PureWindowsPath(path).name, [path]
    else:
        if args.app_key not in PROGRAMS:
            raise Failure('refused', f'unknown app key: {args.app_key}')
        name, path, defaults = PROGRAMS[args.app_key]
        argv = [path, *defaults]
    return name, argv + args.arg, guest_path(args.cwd) if args.cwd else ''


def control(command, args, state, owned):
    idle = {'running': []} if command == 'running' else {'stopped': 0}
    if not owned:
        return idle
    # A relative socket name also works under long macOS home directories (sun_path).
    os.chdir(state)
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(13)
        try:
            client.connect(CONTROL)
            client.sendall(b'?' if command == 'running' else (b'K' if args.force else b'S'))
            with client.makefile('rb') as response:
                line = response.readline()
            return json.loads(line) if line else idle
        except (FileNotFoundError, ConnectionRefusedError, ConnectionResetError, BrokenPipeError):
            return idle


def reply(conn, answer):
    with conn:
        try:
            conn.sendall(json.dumps(answer).encode() + b'\n')
        except (socket.timeout, ConnectionError):
            pass  # The query went away; it must not take down the launch.


def session_active(child):
    # run-fex can die on TERM while Wine is still shutting down, even with all
    # inherited descriptors closed. On Darwin a zombie alone cannot receive
    # signal 0: keep the leader unreaped (and its PGID reserved) until the
    # whole group is gone. Other systems count zombies, so reap there first.
    if sys.platform != 'darwin' and child.poll() is None:
        return True
    try:
        os.killpg(child.pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return child.poll() is None


@contextmanager
def backend(state, request, lock):
    env = {key: os.environ[key] for key in ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'LC_ALL') if key in os.environ}
    # Inherit the directory lock so an orphaned backend cannot overlap a new launch.
    with subprocess.Popen([ROOT / 'run-fex', state, request], cwd=ROOT, env=env,
                          stdin=subprocess.DEVNULL, start_new_session=True, pass_fds=(lock,)) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            # The backend's last diagnostic need not have ended with a newline.
            print(file=sys.stderr)


def supervise(listener, state, request, lock, name, waiters):
    launch = {'launch': str(uuid.uuid4()), 'name': name, 'pid': None}
    requested = sent = None
    deadline = None

    def interrupt(signum, frame):
        nonlocal requested
        requested = requested or signal.SIGTERM

    signal.signal(signal.SIGCHLD, signal.SIG_DFL)  # Never auto-reap the session leader.
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, interrupt)

    listener.settimeout(0.1)
    with backend(state, request, lock) as child:
        while session_active(child):
            # Only this parent signals its own, still unreaped session leader. No PID file.
            if deadline is not None and time.monotonic() >= deadline:
                requested = signal.SIGKILL
            if requested != sent and child.returncode is None:
                try:
                    os.killpg(child.pid, requested)
                except (ProcessLookupError, PermissionError):
                    if not session_active(child):
                        break
                    raise
                sent = requested
                deadline = time.monotonic() + 10
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            conn.settimeout(0.5)
            try:
                op = conn.recv(1)
            except (socket.timeout, ConnectionError):
                op = None
            if op == b'?':
                reply(conn, {'running': [launch]})
            elif op in (b'S', b'K'):
                requested = signal.SIGKILL if op == b'K' else requested or signal.SIGTERM
                # Allow --force to interrupt the grace period, but answer only after exit.
                waiters.append(conn)
            else:
                conn.close()
    if requested:
        return 'terminated', 137 if requested == signal.SIGKILL else 143
    if child.returncode:
        raise Failure('runner', f'run-fex exited with status {child.returncode}')
    with regular_file('exit-code') as f:
        data = f.read(13)
    if not re.fullmatch(rb'[0-9]{1,10}(?:\r?\n)?', data) or int(data) > 0xffffffff:
        raise Failure('runner', 'invalid exit-code from run-fex')
    return 'exited', int(data)


@contextmanager
def claim(prefix, state):
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        owner = os.fstat(lock)
        if owner.st_uid != os.getuid() or owner.st_mode & 0o022:
            raise Failure('refused', 'unsafe state ownership or permissions')
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failure('refused', 'a launch is already running for this UUID')
        os.fchdir(lock)
        # The association survives a reboot and is checked under the same UUID lock.
        if not check_owner(state, prefix):
            with open('runner.owner', 'xb') as f:
                f.write(os.fsencode(prefix))
        yield lock
    finally:
        os.close(lock)


def options(command, args, prefix):
    # Only forward settings with a corresponding FEXCore implementation.
    # Do not parse arbitrary host variables or inject flags by application name.
    with regular_file(prefix / 'finewine.json') as f:
        settings = json.load(f).get('settings', {})
    if not isinstance(settings, dict):
        raise Failure('refused', 'invalid prefix settings')
    result = {key: settings.get(key) is True for key in
              ('fastX87', 'translateSingleBlocks', 'checkRewrittenCode')}
    key = args.app_key if command == 'launch' else None
    result['compactBlockRecords'] = settings.get('compactBlockRecords', True) is True
    result['probe'] = key in PROGRAMS
    result['graphics'] = key not in ('architecture', 'driver') and not (
        command == 'launch' and args.path and args.path.casefold() == (SYSTEM + 'cmd.exe').casefold())
    return result


def run(command, args, prefix, state):
    waiters = []
    try:
        return launch(command, args, prefix, state, waiters)
    finally:
        # Do not acknowledge a stop until the state lock is released.
        for conn in waiters:
            reply(conn, {'stopped': 1})


def launch(command, args, prefix, state, waiters):
    name, argv, cwd = program(command, args)
    try:
        source = regular_file(args.file) if command == 'run-file' else nullcontext()
    except OSError as e:
        raise Failure('refused', f'cannot open local .exe: {e}')
    with source as exe, claim(prefix, state) as lock:
        with tempfile.TemporaryDirectory(dir=state, prefix='request-') as directory:
            request = Path(directory)
            (request / 'argv').write_bytes(b''.join(arg.encode('utf-8') + b'\0' for arg in argv))
            (request / 'cwd').write_bytes(cwd.encode('utf-8'))
            (request / 'options').write_text(json.dumps(options(command, args, prefix)))
            if command == 'launch' and args.app_key in ('architecture', 'driver'):
                (request / args.app_key).touch()
            if exe is not None:
                with (request / 'input.exe').open('xb') as dest:
                    shutil.copyfileobj(exe, dest)
            Path('exit-code').unlink(missing_ok=True)
            Path(CONTROL).unlink(missing_ok=True)
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(CONTROL)
                listener.listen()
                try:
                    return supervise(listener, state, request, lock, name, waiters)
                finally:
                    Path(CONTROL).unlink(missing_ok=True)


def query(command, args):
    if command == 'hello':
        return {'protocol': 1, 'runner': RUNTIME, 'version': '1.0', 'features': ['fex.darwin.v1']}
    if command == 'targets':
        return {'targets': [{'id': TARGET, 'name': 'Darwin / FEX x64', 'state': 'stopped'}]}
    prefix, state = prefix_state(args)
    owned = check_owner(state, prefix)
    if command == 'check':
        return {'ok': True}
    if command == 'programs':
        return {'programs': [{'key': key, 'name': name, 'path': path, 'source': 'start_menu', 'icon': None}
                             for key, (name, path, _) in PROGRAMS.items()]}
    return control(command, args, state, owned)


def timestamp():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def write_result(path, result):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode='w', delete=False) as f:
        try:
            json.dump(result, f)
            f.close()
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def main(argv):
    command = argv[0] if argv else ''
    args = argparse.Namespace(result=None)
    result = dict(protocol=1, status='failed', exitCode=None, exitCodeHex=None, pid=None,
                  failure=None, reason=None, started=timestamp())
    try:
        parse(command, argv[1:], args)
        installation()
        if command not in RUN_COMMANDS:
            print(json.dumps(query(command, args)))
            return 0
        status, code = run(command, args, *prefix_state(args))
        result['status'] = status
        line = status
        if status == 'exited':
            hex_code = f'0x{code:08X}'
            result.update(exitCode=code, exitCodeHex=hex_code)
            line = f'exit {code} ({hex_code})'
        code &= 0xff
    except (Failure, OSError, ValueError) as e:
        reason = ' '.join(str(e).splitlines())
        if command == 'check':
            print(json.dumps({'ok': False, 'reason': reason}))
            return 1
        kind = e.kind if isinstance(e, Failure) else 'runner'
        result.update(failure=kind, reason=reason)
        line = f'failed {kind}: {reason}'
        code = {'runner': 125, 'refused': 126, 'usage': 127}[kind]
    if args.result is not None:
        try:
            write_result(args.result, dict(result, ended=timestamp()))
        except OSError as e:
            line, code = f'failed runner: cannot write result: {e}', 125
    print(f'{RUNTIME}: {line}', file=sys.stderr)
    return code


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
