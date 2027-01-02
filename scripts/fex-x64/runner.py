#!/usr/bin/python3 -IB
"""FineWine runner v1 for the native Darwin/FEX x64 backend."""

import argparse
from contextlib import ExitStack, closing, contextmanager, nullcontext
from datetime import datetime, timezone
import fcntl
from functools import cache
import hashlib
import json
import os
from pathlib import Path, PureWindowsPath
import re
import runpy
import select
import signal
import socket
import stat
import struct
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
if (ROOT / 'windows/d3d12.dll').is_file() and (ROOT / 'probes/fex-x64-d3d12.exe').is_file():
    PROGRAMS['d3d12'] = ('Verify D3D12 on Metal', SYSTEM + 'fex-x64-d3d12.exe', ('rate',))


TOOLS = {
    'notepad': SYSTEM + 'notepad.exe', 'regedit': r'C:\windows\regedit.exe',
    'control': SYSTEM + 'control.exe', 'taskmgr': SYSTEM + 'taskmgr.exe',
    'explorer': SYSTEM + 'explorer.exe', 'appsfeatures': SYSTEM + 'uninstaller.exe',
    'settings': SYSTEM + 'winecfg.exe', 'cmd': SYSTEM + 'wineconsole.exe',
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
        if command not in ('check', 'programs', 'running', 'stop', 'prepare', *RUN_COMMANDS):
            parser.error('unknown command: ' + command)
        parser.add_argument('--prefix', required=True, type=Path)
        parser.add_argument('--target', required=command != 'running', default=TARGET)
    if command == 'programs':
        parser.add_argument('--icons')
    if command == 'stop':
        parser.add_argument('--force', action='store_true')
    if command in RUN_COMMANDS:
        parser.add_argument('--share-downloads', action='store_true')
    if command in ('launch', 'run-file'):
        parser.add_argument('--wait', choices=['tree'])
        parser.add_argument('--arg', action='append', default=[])
        parser.add_argument('--launch-policy', type=Path)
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
    for name in ('bin/fexdarwin-run', 'bin/wsd', 'bin/FineWineRunnerPlan', 'run-fex', 'probes/wine-session.sh', 'verify-images.py',
                 'sysroot/bin/sh', 'opt/wine-devel/bin/wine', 'opt/wine-devel/bin/wineserver'):
        path = ROOT / name
        if name not in ('sysroot/bin/sh', 'opt/wine-devel/bin/wine') and path.resolve() != path:
            raise Failure('runner', f'redirected runtime component: {name}')
        if not path.is_file() or not os.access(path, os.X_OK if name != 'verify-images.py' else os.R_OK):
            raise Failure('runner', f'missing or inaccessible runtime component: {name}')


def plain_path(path):
    # Swift also hands us macOS temporary paths under /var or /tmp.
    path = path.absolute()
    if sys.platform == 'darwin' and path.parts[1:2] in (('var',), ('tmp',)):
        path = Path('/private') / path.relative_to('/')
    try:
        normalized = Path(os.path.abspath(path))
        if path.resolve() == normalized:
            return normalized
    except (OSError, RuntimeError):
        pass
    raise Failure('refused', f'unsafe redirected path: {path}')


@contextmanager
def directory(path, create=False):
    # Pin the destination: no later rename or symlink can redirect a publication.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open('/', flags)
    try:
        for part in path.relative_to('/').parts:
            if part == '..':
                raise Failure('refused', 'unsafe directory component')
            try:
                child = os.open(part, flags, dir_fd=fd)
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def regular_file(path, *, dir_fd=None):
    # Check the opened file, not just its name. In particular, never block on a FIFO.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(f'not a regular file: {path}')
    return os.fdopen(fd, 'rb')


def has_marker(path):
    # A dangling link counts. Only a missing entry is safe to ignore.
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    except OSError as e:
        raise Failure('refused', f'cannot check {path.name}') from e
    return True


def moved_receipt(prefix, state):
    # DarwinFEXPlacement.Identity: a mount name and st_dev can change on
    # reconnection. Pin the filesystem UUID, listing and guest inodes.
    import ctypes
    attrs = struct.pack('=HHIIIII', 5, 0, 0, 0x80040000, 0, 0, 0)  # ATTR_VOL_INFO | ATTR_VOL_UUID
    data = ctypes.create_string_buffer(20)
    if sys.platform != 'darwin':
        raise Failure('refused', 'unsupported moved guest volume')
    read_volume = ctypes.CDLL(None).fgetattrlist
    read_volume.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_ulong]
    with directory(prefix) as entry, directory(state) as guest:
        parent, child = os.fstat(entry), os.fstat(guest)
        check_directory(parent)
        check_directory(child)
        if (parent.st_dev != child.st_dev or child.st_mode & 0o077 or
                read_volume(guest, attrs, data, len(data), 0) != 0 or
                struct.unpack_from('=I', data)[0] != 20):
            raise Failure('refused', 'invalid moved guest volume')
        volume = uuid.UUID(bytes=data.raw[4:])
        if not volume.int:
            raise Failure('refused', 'missing moved guest volume identity')
        return f'FineWine.FEXPlacement.v1 {state.name} {volume} {parent.st_ino} {child.st_ino}'.encode('ascii')


def placed_state(prefix, anchor):
    # Only the fixed relative location is permitted. Never adopt an orphaned
    # copy on a new volume or create a replacement guest if its disk is gone.
    if has_marker(anchor / '.finewine-move'):
        raise Failure('refused', 'prefix move is incomplete; return to FineWine to recover it')
    marker = prefix / '.finewine-placement'
    if not has_marker(marker):
        if has_marker(prefix / 'Library'):
            raise Failure('refused', 'moved guest placement marker missing')
        return anchor, os.fsencode(prefix)
    try:
        state = plain_path(prefix / 'Library/Application Support/FineWine-FEX-Darwin' / anchor.name)
        receipt = moved_receipt(prefix, state)
        for path in (anchor.parent, anchor, state.parent.parent.parent, state.parent.parent, state.parent):
            info = path.lstat()
            check_directory(info)
            if info.st_mode & 0o077:
                raise Failure('refused', 'unsafe moved guest directory')
        for path in (marker, anchor / 'runner.owner', state / 'runner.owner'):
            with regular_file(path) as stream:
                info = os.fstat(stream.fileno())
                if (info.st_nlink != 1 or info.st_uid != os.getuid() or info.st_mode & 0o077 or
                        stream.read(len(receipt) + 1) != receipt):
                    raise Failure('refused', 'moved guest ownership mismatch')
        with directory(state / 'home/prefix/drive_c'):
            pass
        return state, receipt
    except OSError as error:
        raise Failure('refused', 'moved guest is missing or unavailable') from error


def prefix_state(args):
    if args.target != TARGET:
        raise Failure('refused', 'only the x64 target is available')
    try:
        prefix = plain_path(args.prefix)
        with regular_file(prefix / 'finewine.json') as f:
            metadata = json.load(f)
        value = metadata['id']
        if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower():
            raise ValueError('invalid UUID')
    except (OSError, ValueError, KeyError, TypeError, RuntimeError) as e:
        raise Failure('refused', f'invalid finewine.json or prefix UUID: {e}')
    if metadata.get('runtimeID') != RUNTIME or metadata.get('runnerTarget') != TARGET:
        raise Failure('refused', 'not a dedicated fex-darwin-x64/x64 prefix')
    for marker in ('system.reg', 'drive_c', 'dosdevices', '.finewine-snapshot'):
        if not has_marker(prefix / marker):
            continue
        if marker == '.finewine-snapshot':
            raise Failure('refused', 'this prefix is a snapshot; restore it in FineWine before use')
        raise Failure('refused', f'local Wine prefix contains {marker}')
    state = plain_path(STATE_ROOT / value.lower())
    if any(prefix.is_relative_to(p) or p.is_relative_to(prefix) for p in (state.parent, ROOT)):
        raise Failure('refused', 'prefix overlaps runtime or FEX state')
    for path in (state.parent, state):
        if path.exists():
            check_directory(path.lstat())
    state, _ = placed_state(prefix, state)
    check_no_pending_restore(state)
    return prefix, state, metadata


def check_directory(info):
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise Failure('refused', 'unsafe state directory ownership or permissions')


def check_no_pending_restore(state):
    if has_marker(state / '.finewine-restore'):
        raise Failure('refused', 'snapshot restore is incomplete; return to FineWine to recover this prefix')


def check_owner(state, prefix):
    try:
        with regular_file(state / 'runner.owner') as f:
            info = os.fstat(f.fileno())
            if info.st_nlink != 1 or info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise Failure('refused', 'unsafe state owner record')
            here = state.absolute()
            anchor = plain_path(STATE_ROOT / here.name)
            selected, expected = placed_state(prefix, anchor)
            if here != selected or f.read(len(expected) + 1) != expected:
                raise Failure('refused', 'this UUID already belongs to another prefix')
    except FileNotFoundError:
        if has_marker(prefix / '.finewine-placement'):
            raise Failure('refused', 'moved guest owner record missing')
        if state.exists() and any(state.iterdir()):
            raise Failure('refused', 'nonempty state has no owner record')
        return False
    except OSError as e:
        raise Failure('refused', 'invalid state owner record') from e
    return True


def guest_path(path):
    tail = path[3:]
    if (path[:3].upper() != 'C:\\' or re.search(r'[\x00-\x1f/:*?"<>|]', tail)
            or any(part in ('.', '..') for part in tail.split('\\'))):
        raise Failure('usage', 'expected an absolute C:\\ path')
    return 'C:\\' + tail


def installer(command, args):
    return command == 'run-file' and args.file.suffix.lower() == '.msi'


def document_command(command, args):
    return command == 'launch' and args.path is not None and args.path.lower().endswith(('.txt', '.ini'))


def program(command, args):
    if command == 'prepare':
        return 'Wine', [], ''  # Bootstrap only. No path or argument can come from metadata.
    if command == 'tool':
        if args.tool not in TOOLS:
            raise Failure('refused', f'unknown tool: {args.tool}')
        if args.tool == 'cmd':
            # A bare launch of cmd.exe inherits the supervisor's pipes. Wine's
            # GUI console allocates its own input and screen buffer. No user
            # argv, shell expansion, AutoRun commands or host terminal here.
            return args.tool, [TOOLS[args.tool], SYSTEM + 'cmd.exe', '/d'], 'C:\\'
        return args.tool, [TOOLS[args.tool]], ''
    if command == 'run-file':
        if not args.file.is_absolute() or args.file.suffix.lower() not in ('.exe', '.msi'):
            raise Failure('refused', 'run-file requires an absolute path to a local .exe or .msi file')
        if installer(command, args):
            if not (ROOT / 'msi.py').is_file() or args.launch_policy is not None:
                raise Failure('refused', 'installer does not accept a program policy')
            try:
                command_line = runpy.run_path(str(ROOT / 'msi.py'))['msi_arguments'](args.arg)
            except ValueError as exc:
                raise Failure('refused', 'unsupported Windows Installer options') from exc
            return args.file.name, command_line, ''
        return args.file.name, [r'C:\FineWineInput\input.exe', *args.arg], ''
    if args.path is not None:
        path = guest_path(args.path)
        if document_command(command, args):
            if not args.launch_policy or args.arg or args.cwd:
                raise Failure('refused', 'a document requires a command without arguments or a working directory')
            # The document is one literal argument, not shell text. The locked
            # helper checks both it and the installed copy of the fixed handler.
            return 'notepad.exe', [TOOLS['notepad'], path], ''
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
            if not stat.S_ISSOCK(os.lstat(CONTROL).st_mode):
                raise Failure('refused', 'invalid runner socket')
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


def signal_group(child, sig):
    # A reaped leader no longer reserves the process-group ID.
    if child.returncode is None:
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass


@contextmanager
def watch_leader(child):
    # Apple's system Python has no waitid(WNOWAIT). NOTE_EXIT leaves the
    # leader waitable, so its PID cannot be reused during group cleanup.
    if sys.platform != 'darwin':
        yield lambda: False
        return
    with closing(select.kqueue()) as queue:
        event = select.kevent(child.pid, filter=select.KQ_FILTER_PROC,
                              flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
        try:
            queue.control([event], 0, 0)
        except ProcessLookupError:  # exited between Popen and registration
            yield lambda: True
        else:
            yield lambda: bool(queue.control(None, 1, 0))


@contextmanager
def backend(state, request, lock, launch_id):
    env = {key: os.environ[key] for key in ('PATH', 'HOME', 'USER', 'LOGNAME', 'LANG', 'LC_ALL') if key in os.environ}
    # The runner outlives a forced stop. Keep cleanup here, not in the group
    # being killed, and keep the path short enough for Darwin's sun_path.
    with tempfile.TemporaryDirectory(prefix='fwfx-', dir='/private/tmp' if sys.platform == 'darwin' else None) as scratch:
        # /request is guest-readable. Carry the running identity only over
        # the private supervisor hop, never via settings or a request file.
        env.update(TMPDIR=scratch, FINEWINE_FEX_LOCK_FD=str(lock), FINEWINE_FEX_SUPERVISED_LAUNCH=launch_id)
        with subprocess.Popen([ROOT / 'run-fex', state, request], cwd=ROOT, env=env,
                              stdin=subprocess.DEVNULL, start_new_session=True, pass_fds=(lock,)) as child:
            try:
                yield child
            finally:
                if child.returncode is None:
                    signal_group(child, signal.SIGKILL)
                    while session_active(child):
                        time.sleep(0.05)
                # The backend's last diagnostic need not have ended with a newline.
                print(file=sys.stderr)


def receive(listener, launch, waiters):
    try:
        conn, _ = listener.accept()
    except (socket.timeout, BlockingIOError):
        return None
    conn.settimeout(0.5)
    try:
        op = conn.recv(1)
    except (socket.timeout, ConnectionError):
        op = None
    if op == b'?':
        reply(conn, {'running': [launch]})
    elif op in (b'S', b'K'):
        waiters.append(conn)
        return signal.SIGKILL if op == b'K' else signal.SIGTERM
    else:
        conn.close()
    return None


def supervise(listener, state, request, lock, name, waiters, exe, *, msi=False):
    launch = {'launch': str(uuid.uuid4()), 'name': name, 'pid': None}
    requested = sent = None
    deadline = None

    def interrupt(signum, frame):
        nonlocal requested
        requested = requested or signal.SIGTERM

    signal.signal(signal.SIGCHLD, signal.SIG_DFL)  # Never auto-reap the session leader.
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, interrupt)

    # Also serve running/stop during a long run-file copy. Never start a
    # backend for an input whose preparation was cancelled.
    listener.setblocking(False)
    if exe is not None:
        parser = runpy.run_path(str(ROOT / 'msi.py')) if msi else None
        if msi and os.fstat(exe.fileno()).st_size > parser['MAX_MSI_BYTES']:
            raise Failure('refused', 'Windows Installer package is too large')
        with (request / ('input.msi' if msi else 'input.exe')).open('x+b') as dest:
            while not requested:
                if op := receive(listener, launch, waiters):
                    requested = op
                    break
                chunk = exe.read(1024 * 1024)
                if not chunk:
                    break
                if msi and dest.tell() + len(chunk) > parser['MAX_MSI_BYTES']:
                    raise Failure('refused', 'Windows Installer package is too large')
                dest.write(chunk)
            if msi and not requested:
                # Validate exactly the private bytes Wine will read, never a path
                # reopened outside of the request or a writable copy on C:.
                try:
                    parser['verify_msi'](dest)
                except ValueError as exc:
                    raise Failure('refused', 'invalid or unsupported Windows Installer package') from exc
    if requested:
        return 'terminated', 137 if requested == signal.SIGKILL else 143

    listener.settimeout(0.1)
    with backend(state, request, lock, launch['launch']) as child, watch_leader(child) as exited:
        while session_active(child):
            # A dead run-fex can leave wsd or a renderer running indefinitely.
            # Observe exit without reaping; internal cleanup isn't a user stop.
            if not sent and (requested == signal.SIGTERM or (not requested and exited())):
                signal_group(child, signal.SIGTERM)
                sent = signal.SIGTERM
                deadline = time.monotonic() + (10 if requested else 2)
            if sent != signal.SIGKILL and (requested == signal.SIGKILL or
                                           (deadline is not None and time.monotonic() >= deadline)):
                signal_group(child, signal.SIGKILL)
                sent = signal.SIGKILL
            op = receive(listener, launch, waiters)
            if op and (op == signal.SIGKILL or not requested):
                requested = op
    if requested:
        return 'terminated', 137 if sent == signal.SIGKILL else 143
    if child.returncode:
        raise Failure('runner', f'run-fex exited with status {child.returncode}')
    with regular_file('exit-code') as f:
        data = f.read(13)
    if not re.fullmatch(rb'[0-9]{1,10}(?:\r?\n)?', data) or int(data) > 0xffffffff:
        raise Failure('runner', 'invalid exit-code from run-fex')
    return 'exited', int(data)


@contextmanager
def claim(prefix, state):
    moved = has_marker(prefix / '.finewine-placement')
    with directory(state, create=not moved and state.parent == plain_path(STATE_ROOT)) as lock:
        check_directory(os.fstat(lock))
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failure('refused', 'a launch is already running for this UUID')
        os.fchdir(lock)
        check_no_pending_restore(Path('.'))
        # Do not let a move between preflight and flock redirect this launch.
        selected, _ = placed_state(prefix, plain_path(STATE_ROOT / state.name))
        if selected != state or not os.path.samestat(os.fstat(lock), selected.lstat()):
            raise Failure('refused', 'prefix placement changed during launch')
        # The association survives a reboot and is checked under the same UUID lock.
        if not check_owner(Path('.'), prefix):
            with open('runner.owner', 'xb') as f:
                f.write(os.fsencode(prefix))
        yield lock


def read_record(stream, limit):
    info = os.fstat(stream.fileno())
    if info.st_uid != os.getuid() or info.st_mode & 0o077 or info.st_nlink != 1:
        raise ValueError('unsafe settings record')
    data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError('oversized settings record')
    record = json.loads(data)
    if not isinstance(record, dict):
        raise ValueError('invalid settings record')
    return record


def previous_registry(state):
    # Written only after regedit succeeds. Do not trust metadata from a
    # different backend or scan the guest registry for keys to delete.
    try:
        with directory(state / 'home/prefix') as folder, regular_file('.finewine-registry', dir_fd=folder) as stream:
            return read_record(stream, 256 * 1024)
    except FileNotFoundError:
        return None
    except (ValueError, OSError, RecursionError) as exc:
        raise Failure('refused', 'invalid registry ownership record') from exc


def launch_context(command, args, metadata):
    if command in ('tool', 'prepare') or installer(command, args):
        return None
    policy = args.launch_policy
    if command == 'launch' and args.app_key is not None:
        if policy is not None:
            raise Failure('refused', 'probes do not accept a program policy')
        return None
    # Use the original basename before run-file stages the payload as input.exe.
    context = dict(executable=program(command, args)[0], isCommand=False)
    app_id = metadata.get('steamAppID')
    if isinstance(app_id, str) and re.fullmatch('[0-9]{1,12}', app_id):
        context['steamAppID'] = app_id
    if policy is None:
        return context
    try:
        if (args.arg or not policy.is_absolute() or not re.fullmatch(r'finewine-fex-launch-[0-9a-fA-F-]{36}\.json', policy.name)
                or plain_path(policy).parent != Path(tempfile.gettempdir()).resolve()):
            raise ValueError('expected a private program request')
        with regular_file(plain_path(policy)) as stream:
            record = read_record(stream, 256 * 1024)
        argv = record['arguments']
        if (record.keys() - {'steamLaunchOptions', 'unrealGamePath'} != {'isCommand', 'arguments', 'environment'}
                or ('steamLaunchOptions' in record and not isinstance(record['steamLaunchOptions'], str))
                or ('unrealGamePath' in record and (not isinstance(record['unrealGamePath'], str)
                    or not 1 <= len(record['unrealGamePath'].encode()) <= 4096))
                or not isinstance(record['isCommand'], bool)
                or not isinstance(record['environment'], list) or not isinstance(argv, list)
                or any(not isinstance(v, str) or re.search(r'[\x00-\x1f\x7f-\x9f]', v) for v in argv)
                or sum(len(v.encode('utf-16le')) // 2 + 1 for v in argv) > 32767):
            raise ValueError('invalid launch arguments')
        args.arg = argv
        if document_command(command, args) and (not record['isCommand'] or argv):
            raise ValueError('invalid document command')
        context.update(isCommand=record['isCommand'], environment=record['environment'])
    except (KeyError, OSError, ValueError, RecursionError) as exc:
        raise Failure('refused', 'invalid private program request') from exc
    # The default context, run-file staging and a lookup marker do not
    # identify an installed program. Require the private app invocation.
    if (command == 'launch' and not context['isCommand']
            and (saved := saved_program(metadata, args.path)) is not None):
        if 'steamAppID' in context:
            context['steamProgramAppID'] = app_id
            if record.get('steamLaunchOptions') == app_id and argv and saved.get('arguments') == argv:
                context['steamLaunchOptions'] = app_id
        game = record.get('unrealGamePath')
        if (game and saved.get('unrealGamePath') == game and saved.get('windowsPath') == args.path
                and saved.get('arguments', []) == argv):
            context['unrealGamePath'] = game
    return context


def options(command, args, settings, *, context=None, previous=None, existing=False):
    # The app and CLI must use one decoder and one settings policy. Only the
    # explicit projection made by FineWineCore crosses the FEX host boundary.
    if not isinstance(settings, dict):
        raise Failure('refused', 'invalid prefix settings')
    # FineWineCore merges the same two inherited locale variables as LaunchPlanner.
    # Never decode a prefix-supplied nested 'launch' or 'previousRegistry' as
    # runner authority. Both are separate from the user's settings document.
    if {'settings', 'launch', 'previousRegistry', 'existingPrefix', 'splitD3D9'} & settings.keys():
        raise Failure('refused', 'unexpected settings envelope')
    if context is not None or previous is not None or existing:
        settings = dict(settings=settings, launch=context, previousRegistry=previous, existingPrefix=existing)
        if context is not None and settings['settings'].get('useDefaultD3D9') is False:
            # Never project software rendering into the headless cmd/reg path.
            # This is a local capability hint, not an assertion from a prefix.
            headless = command == 'launch' and args.path and args.path.casefold() in (
                (SYSTEM + 'cmd.exe').casefold(), (SYSTEM + 'reg.exe').casefold())
            if not headless and verified_display().get('presentation', {}).get('d3d9Split') is True:
                settings['splitD3D9'] = True
    env = {k: os.environ[k] for k in ('HOME', 'TMPDIR', 'LANG', 'LC_ALL', 'FINEWINE_FEX_DXMT_ARCHIVE_GIB', 'FINEWINE_FEX_MESA_GIB')
           if k in os.environ}
    try:
        plan = subprocess.run([ROOT / 'bin/FineWineRunnerPlan'], env=env, cwd=ROOT, timeout=10,
                              input=json.dumps(settings, allow_nan=False).encode(), capture_output=True)
    except subprocess.TimeoutExpired as exc:
        raise Failure('runner', 'FineWineCore launch plan timed out') from exc
    if plan.returncode:
        if plan.returncode == 126:
            raise Failure('refused', plan.stderr.decode('utf-8', 'replace').strip())
        raise Failure('runner', 'cannot prepare FineWineCore launch plan')
    result = json.loads(plan.stdout)
    key = args.app_key if command == 'launch' else None
    result['programLaunch'] = context is not None
    result['probe'] = key in PROGRAMS
    result['graphics'] = command != 'prepare' and key not in ('architecture', 'driver') and not (
        command == 'launch' and args.path and args.path.casefold() in ((SYSTEM + 'cmd.exe').casefold(), (SYSTEM + 'reg.exe').casefold()))
    return result


def saved_program(metadata, path):
    # Only an unambiguous installed program can name a process. Never use
    # a command, arguments or a document title as its native identity.
    programs = metadata.get('programs')
    if not isinstance(programs, list):
        return None
    matches = [p for p in programs if isinstance(p, dict) and not p.get('runnerKey') and not p.get('isCommand')
               and isinstance(p.get('windowsPath'), str) and p['windowsPath'].casefold() == path.casefold()]
    return matches[0] if len(matches) == 1 else None


def saved_display_name(metadata, path):
    program = saved_program(metadata, path)
    name = program.get('name') if program else None
    if (isinstance(name, str) and 0 < len(name) <= 128 and name.strip() and name.isprintable()
            and not any(c in name for c in ('/', '\\', ':'))):
        return name.strip()
    return None


@contextmanager
def preparation_gate(prefix, *, preparing):
    # Serialize setup with the plan's first read, not just with execution. Two
    # ordinary starts still contend on the existing nonblocking UUID lock.
    with directory(plain_path(prefix)) as fd:
        deadline = time.monotonic() + 110
        while True:
            try:
                mode = fcntl.LOCK_EX if preparing else fcntl.LOCK_SH
                fcntl.flock(fd, mode | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if preparing or time.monotonic() >= deadline:
                    raise Failure('refused', 'prefix preparation or launch already in progress')
                time.sleep(0.1)
        if not os.path.samestat(os.fstat(fd), prefix.lstat()):
            raise Failure('refused', 'prefix changed before launch')
        yield fd


@contextmanager
def managed_runtime_lock():
    # The same directory inode is locked exclusively before a managed replacement.
    if not os.path.lexists(ROOT / '.finewine-fex-managed'):
        yield
        return
    with directory(ROOT) as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise Failure('refused', 'runtime maintenance in progress') from exc
        if not os.path.samestat(os.fstat(fd), ROOT.lstat()):
            raise Failure('refused', 'runtime changed during launch')
        yield


def installed_app(lock, path, app_id):
    # Only a matching FullyInstalled appmanifest and a checked AMD64
    # image in its library can carry this ID. Never use a marker file.
    payload = json.dumps(dict(windowsPath=path, steamAppID=app_id)).encode()
    verified = locked_plan(lock, '--check-steam-program', payload, 'check the installed program')
    if not verified:
        return None
    if not re.fullmatch(rb'[1-9][0-9]{0,9}', verified) or verified.decode() != app_id or int(verified) > 0xffffffff:
        raise Failure('runner', 'invalid application metadata response')
    return app_id


def apply_steam_arguments(config, context, args):
    indices = config.pop('steamOptionIndices', None)
    if indices is None:
        return
    # The helper can consume existing words only, never insert or rewrite any.
    end = args.arg.index('--') if '--' in args.arg else len(args.arg)
    if (not context or not context.get('steamLaunchOptions') or not config.get('steamAppID')
            or not isinstance(indices, list) or any(type(i) is not int or i < 0 or i >= end for i in indices)
            or sorted(set(indices)) != indices):
        raise Failure('runner', 'invalid application option response')
    consumed = set(indices)
    args.arg = [word for i, word in enumerate(args.arg) if i not in consumed]


def run(command, args, prefix, state, metadata):
    waiters = []
    with ExitStack() as scope:
        # Do not acknowledge a stop until the state lock is released.
        @scope.callback
        def stopped():
            for conn in waiters:
                reply(conn, {'stopped': 1})

        if command == 'run-file':
            # Never stage a private guest EXE or MSI, even if the request
            # came from an old saved command rather than the file picker.
            if '/library/application support/finewine-fex-darwin/' in str(plain_path(args.file)).casefold():
                raise Failure('refused', 'private runner files cannot be staged as installers')
        context = launch_context(command, args, metadata)
        previous = previous_registry(state) if check_owner(state, prefix) else None
        if document_command(command, args) and 'fex.command-open.v1' not in display_features():
            raise Failure('refused', 'missing guest document support')
        if installer(command, args) and 'fex.msi.v1' not in display_features():
            raise Failure('refused', 'missing Windows Installer support')
        # No receipt does not mean a new prefix. Never adopt an untracked
        # palette after an upgrade, a lost receipt or a concurrent bootstrap.
        existing = os.path.lexists(state / 'home/prefix')
        # Only a matching saved invocation can request per-launch options. Check
        # the installation and build the plan under one UUID claim, without a
        # second app-side drive walk or an unlocked gap before the guest starts.
        held = features = None
        game = context.pop('unrealGamePath', None) if context else None
        requested_id = context.pop('steamLaunchOptions', None) if context else None
        if existing and (requested_id or game):
            features = display_features()
            if requested_id and 'fex.steam-options.v1' in features and 'fex.steam-app-id.v1' in features:
                held = scope.enter_context(claim(prefix, state))
                if installed_app(held, guest_path(args.path), requested_id):
                    context['steamLaunchOptions'] = dict(arguments=args.arg, features=features)
                else:
                    context.pop('steamProgramAppID')
        settings = metadata.get('settings', {})
        config = options(command, args, settings, context=context, previous=previous, existing=existing)
        # The policy may have changed since Run/Edit validated a saved document.
        # Never mount a host directory for the private Notepad invocation.
        if document_command(command, args) and (args.share_downloads or config.get('keepDownloads') is not True):
            raise Failure('refused', 'a guest document requires private Downloads')
        if not context or context['isCommand'] or not config['graphics']:
            config.pop('gameInputSource', None)
        # Saved settings survive a runner change. Only send an opt-in to
        # a matching consumer; do not read presentation images for defaults.
        # For default-on controls, a false value is a request, not absence.
        requested = {feature: field for feature, (field, _) in SEALED_SETTINGS.items()
                     if (field != 'startWineAhead' or command == 'prepare')
                     and (config.get(field) is False if field in ('macDockAndNotifications', 'restoreGamma', 'activationFixes')
                         else config.get(field))}
        if config.get('probe') or not config.get('graphics'):
            for feature in ('fex.guest-options.v1', 'fex.display-resync.v1', 'fex.activation-fixes.v1'):
                config.pop(SEALED_SETTINGS[feature][0], None)
                requested.pop(feature, None)
        if 'steamAppID' in config:
            if (not context or context.get('steamProgramAppID') != config['steamAppID'] or context['isCommand']
                    or not existing or not config['graphics'] or config.get('probe')):
                del config['steamAppID']
            else:
                requested['fex.steam-app-id.v1'] = 'steamAppID'
        dxmt = config.get('dxmt', {})
        if {'wineD3D', 'wineD3D9', 'mesaShaderMiB'}.intersection(dxmt):
            if config.get('probe') or not config['graphics']:
                dxmt.pop('wineD3D', None)
                dxmt.pop('wineD3D9', None)
                dxmt.pop('mesaShaderMiB', None)
            else:
                requested['fex.mesa-graphics.v1'] = 'wineD3D'
                if 'wineD3D9' in dxmt:
                    requested['fex.d3d9-split.v1'] = 'wineD3D9'
        if requested:
            if features is None:
                features = presentation_features(verified_display().get('presentation'), settings_only=requested)
            for feature, field in requested.items():
                if feature not in features:
                    if field in ('wineD3D', 'wineD3D9'):
                        raise Failure('refused', 'the selected WineD3D backend is unavailable')
                    if field == 'streamlineLog' and context is not None:
                        # The three child variables are already in the shared Swift
                        # projection. Re-plan only on a receipt mismatch, restoring
                        # any user-supplied values rather than guessing their names.
                        settings = dict(settings, streamlineLog=False)
                        clean = options(command, args, settings, context=context, previous=previous, existing=existing)
                        config['windowsEnvironment'] = clean['windowsEnvironment']
                    del config[field]
        # No path is accepted. Require BOTH the new private-by-default prefix
        # preference and a grant from this invocation (not a profile).
        if command == 'prepare':
            if metadata.get('steamAppID') or config.get('startWineAhead') is not True:
                raise Failure('refused', 'preparation disabled or not supported')
            config['probe'] = True  # Reuse the short, bounded diagnostic session deadline.
        elif args.share_downloads:
            if config.get('keepDownloads') is not False:
                raise Failure('refused', 'Downloads is private in this prefix')
            config['shareDownloads'] = True
        if context is not None and not context['isCommand'] and config['graphics']:
            config['gameCandidate'] = True
            if game and existing and 'fex.unreal-launcher.v1' in features:
                context['unrealGamePath'] = game
        if config['graphics'] and command == 'launch' and args.path and not document_command(command, args):
            label = saved_display_name(metadata, args.path)
            if label:
                config['programName'] = label
        apply_steam_arguments(config, context, args)
        return launch(command, args, prefix, state, waiters, config, previous, context, existing, settings, held)


@contextmanager
def shader_session(state, config):
    # This supervisor survives a forced stop. Do not put writable native
    # telemetry in the guest's /request, /tmp, or /run/obelisk mounts.
    # Never take a path or a recording request from prefix settings. Check the
    # opt-in separately from the live overlay, which may be completely off.
    config.pop('recordDXMT', None)
    dxmt = config.get('dxmt')
    if (config['graphics'] and isinstance(dxmt, dict) and 'pipelineArchiveMiB' in dxmt
            and os.getenv('FINEWINE_FEX_PREPARE_SHADERS') == '1'
            and 'fex.dxmt-recipes.v1' in presentation_features(verified_display().get('presentation'))):
        config['recordDXMT'] = True
    if not config['graphics'] or 'tuneShaderCompilation' not in config:
        yield
        return
    level = os.getenv('FINEWINE_SHADER_OVERLAY', 'compact')
    channel = os.getenv('FINEWINE_SHADER_NOTIFY')
    config['shaderOverlay'] = level if level in ('off', 'compact', 'detailed') else 'compact'
    if channel in ('finewine.shaderoverlay', 'finewine.shaderoverlay.DualDev'):
        config['shaderNotify'] = channel
    if config['shaderOverlay'] == 'off' and 'shaderNotify' not in config:
        yield
        return
    with tempfile.NamedTemporaryFile(dir=state, prefix='.shader-') as activity:
        counters = struct.Struct('<II5Q')  # FineWineShaderIPC.h, fixed-width fields only
        activity.write(counters.pack(1, counters.size, 0, 0, 0, 0, 0))
        activity.flush()
        config['shaderFile'] = Path(activity.name).name
        yield


def stage_windows_environment(request, variables):
    # Never put arbitrary prefix variables on a Unix command line. Only the
    # Win32 launch stub consumes this private, read-only record.
    if not isinstance(variables, dict) or len(variables) > 64:
        raise Failure('refused', 'invalid Windows variables')
    if not variables:
        return
    records = bytearray()
    for key, value in variables.items():
        if (not re.fullmatch('[a-zA-Z_][a-zA-Z0-9_]{0,63}', key) or not isinstance(value, str)
                or key.upper() in ('FINEWINE_FEX_LAUNCH_ID', 'FINEWINE_FEX_SUPERVISED_LAUNCH', 'FINEWINE_CHROMIUM_FLAGS',
                                   'WINE_DISABLE_SFN', 'WINE_RAM_REPORTING_BIAS', 'STEAMAPPID', 'STEAMGAMEID',
                                   'STEAMOVERLAYGAMEID')
                or re.search(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]', value) or len(value.encode()) > 4096):
            raise Failure('refused', 'invalid Windows variable')
        records.extend(f'{key}={value}\0'.encode())
    if len(records) > 32766:
        raise Failure('refused', 'oversized Windows environment')
    (request / 'windows.env').write_bytes(records)


def locked_plan(lock, mode, payload, description):
    # The supervisor holds the UUID lock. Only the inherited descriptor may
    # select a prefix, never a path from the launch policy or environment.
    try:
        result = subprocess.run([ROOT / 'bin/FineWineRunnerPlan', mode, str(lock)], cwd=ROOT, input=payload,
                                env={}, pass_fds=(lock,), capture_output=True, timeout=10)
    except subprocess.TimeoutExpired as exc:
        raise Failure('runner', description + ' timed out') from exc
    if result.returncode:
        raise Failure('refused', 'could not safely ' + description)
    return result.stdout


def apply_unreal(lock, path, context, policy):
    if path.casefold().startswith('c:\\windows\\'):
        return
    request = dict(windowsPath=path, unreal=policy, steamAppID=context.get('steamAppID'))
    if 'unrealGamePath' in context:
        request['unrealGamePath'] = context['unrealGamePath']
    output = locked_plan(lock, '--apply-unreal', json.dumps(request, ensure_ascii=False).encode(), 'apply Unreal Engine settings')
    if output:
        if not re.fullmatch(rb'[1-9][0-9]{0,11}', output):
            raise Failure('runner', 'invalid installed game identifier')
        return output.decode('ascii')


def launch(command, args, prefix, state, waiters, config, previous, context, existing, settings, held=None):
    name, argv, cwd = program(command, args)
    defaults = config.pop('prependArguments', [])
    if not isinstance(defaults, list) or any(not isinstance(a, str) or '\0' in a for a in defaults):
        raise Failure('runner', 'invalid launch defaults')
    if document_command(command, args) and (not context or not context['isCommand'] or defaults or not existing):
        raise Failure('refused', 'expected a document in an initialized guest')
    argv[1:1] = [a for a in defaults if a not in argv[1:]]
    # Give Cocoa a display name, not the executable path, command line or
    # the text of a document window. Do not rename the signed app bundle.
    if config['graphics'] and not config['probe'] and command != 'run-file':
        # Stable input for a one-way, prefix-scoped bundle ID, not a label.
        config['programIdentity'] = argv[0]
    if config['graphics'] and not config['probe'] and 'programName' not in config:
        label = PureWindowsPath(name).stem
        if label and len(label) <= 128 and label.isprintable():
            config['programName'] = label
    try:
        source = regular_file(plain_path(args.file)) if command == 'run-file' else nullcontext()
    except OSError as e:
        raise Failure('refused', 'cannot open the selected local file') from e
    session = nullcontext(held) if held is not None else claim(prefix, state)
    with source as exe, session as lock, shader_session(state, config):
        # The guest UUID now excludes setup. Do not prevent metadata saves for
        # the lifetime of a foreground program (PrefixStore.save needs LOCK_EX).
        if command != 'prepare' and (gate := getattr(args, 'preparation_fd', None)) is not None:
            fcntl.flock(gate, fcntl.LOCK_UN)
        # Validation precedes the first claim. Recheck the version we planned
        # against under the UUID lock so an intervening run cannot lose removals.
        if os.path.lexists(state / 'home/prefix') != existing or previous_registry(state) != previous:
            raise Failure('refused', 'registry settings changed during launch; retry')
        app_id = config.pop('steamAppID', None)
        if app_id is not None and held is None:
            app_id = installed_app(lock, argv[0], app_id)
        if document_command(command, args):
            if locked_plan(lock, '--check-document', argv[1].encode(), 'open guest document'):
                raise Failure('runner', 'unexpected document check response')
        if command == 'launch' and args.path and config.get('gameCandidate') and 'unreal' in config:
            detected = apply_unreal(lock, argv[0], context, config['unreal'])
            if detected and 'steamAppID' not in context and settings.get('gameFixes') is not False:
                # Only the installed EXE's locked lookup can supply a missing ID. Reuse
                # the original policy and override order, never export or persist the ID.
                resolved = options(command, args, settings, context=dict(context, steamAppID=detected),
                                   previous=previous, existing=existing)
                for key in ('guestEnvironment', 'dllOverrides'):
                    if not isinstance(resolved.get(key), dict):
                        raise Failure('runner', 'invalid installed game policy')
                    config[key] = resolved[key]
        with tempfile.TemporaryDirectory(dir=state, prefix='request-') as directory:
            request = Path(directory)
            windows = config.pop('windowsEnvironment', {})
            # The app and this runner use the same Swift environment policy.
            # Bootstrap, probes and installers never get a Windows launch context.
            config.pop('streamlineLog', None)
            if context is not None:
                stage_windows_environment(request, windows)
            if app_id is not None:
                # Read by the guest shell only after bootstrap and registry
                # imports. This is not a general environment variable path.
                (request / 'steam-app-id').write_bytes(app_id.encode('ascii') + b'\n')
            if command == 'prepare':
                (request / 'prepare').touch(exist_ok=False)
            (request / 'argv').write_bytes(b''.join(arg.encode('utf-8') + b'\0' for arg in argv))
            (request / 'cwd').write_bytes(cwd.encode('utf-8'))
            (request / 'options').write_text(json.dumps(config))
            if command == 'launch' and args.app_key in ('architecture', 'driver'):
                (request / args.app_key).touch()
            for leaf, valid in (('exit-code', stat.S_ISREG), (CONTROL, stat.S_ISSOCK)):
                try:
                    info = os.lstat(leaf)
                except FileNotFoundError:
                    continue
                if not valid(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
                    raise Failure('refused', f'unsafe state entry: {leaf}')
                os.unlink(leaf)
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(CONTROL)
                bound = os.lstat(CONTROL)
                listener.listen()
                try:
                    return supervise(listener, state, request, lock, name, waiters, exe, msi=installer(command, args))
                finally:
                    if os.path.lexists(CONTROL) and os.path.samestat(bound, os.lstat(CONTROL)):
                        os.unlink(CONTROL)


# The same list drives the build receipt and run-time verification. Paths are
# fixed here, never read from a manifest supplied by a prefix or application.
WINE_LIB = 'opt/wine-devel/lib/wine/'
NATIVE_UI = {
    'fex.native-controls.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-unix/win32u.so', 'x86_64-windows/wineobelisk.drv',
                               'x86_64-windows/user32.dll', 'x86_64-windows/uxtheme.dll',
                               'x86_64-windows/comctl32.dll', 'x86_64-windows/comctl32_v6.dll'),
    'fex.native-tray.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-unix/win32u.so', 'x86_64-windows/explorer.exe'),
    'fex.native-dock-progress.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv',
                                    'x86_64-windows/explorerframe.dll'),
    'fex.native-color.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv', 'x86_64-windows/comdlg32.dll'),
    'fex.native-font-picker.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv', 'x86_64-windows/comdlg32.dll'),
    'fex.native-files.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv',
                            'x86_64-windows/comdlg32.dll', 'x86_64-windows/shell32.dll'),
    'fex.native-alerts.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv', 'x86_64-windows/user32.dll'),
    'fex.native-font.v1': ('x86_64-unix/win32u.so', 'x86_64-windows/user32.dll'),
    'fex.native-menus.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-unix/win32u.so',
                            'x86_64-windows/user32.dll', 'x86_64-windows/comctl32_v6.dll'),
    'fex.native-progress.v1': ('x86_64-unix/wineobelisk.so', 'x86_64-windows/wineobelisk.drv',
                               'x86_64-windows/wineboot.exe', 'x86_64-windows/browseui.dll'),
}


# New extensions reuse existing UI modules. Do not infer their presence from
# a verified file panel or another contract with the same set of filenames.
NATIVE_MARKERS = {
    'fex.native-controls.v1': ('Controls', ('x86_64-windows/user32.dll', 'x86_64-windows/uxtheme.dll',
                                            'x86_64-windows/comctl32.dll', 'x86_64-windows/comctl32_v6.dll')),
    'fex.native-tray.v1': ('Tray', ()),  # standard pNotifyIcon ABI; no custom PE entry point
    'fex.native-dock-progress.v1': ('Dock', ('x86_64-windows/explorerframe.dll',)),
    'fex.native-color.v1': ('Color', ('x86_64-windows/comdlg32.dll',)),
    'fex.native-font-picker.v1': ('Font', ('x86_64-windows/comdlg32.dll',)),
}


# Only the paths here may be read as settings consumers. The signed WSD
# and plan are checked separately by verified_display/presentation_features.
RENDERER = 'graphics/dxmt-native.framework/Versions/A/dxmt-native'
LAUNCH_RELAY = ('runner.py', 'run-fex')
SETTINGS_COMMON = (*LAUNCH_RELAY, 'probes/wine-session.sh')
# Feature -> (typed launch field, component-set digest in the receipt).
SEALED_SETTINGS = {
    'fex.wine-ahead.v1': ('startWineAhead', 'wineAhead'),
    'fex.activation-fixes.v1': ('activationFixes', 'gameFocus'),
    'fex.display-resync.v1': ('displayResync', 'displayResync'),
    'fex.game-input-source.v1': ('gameInputSource', 'gameInputSource'),
    'fex.guest-options.v1': ('guestOptions', 'guestOptions'),
    'fex.zero-pages.v1': ('zeroPages', 'zeroPages'),
    'fex.streamline-log.v1': ('streamlineLog', 'streamlineLog'),
    'fex.native-display-mode.v1': ('nativeDisplayMode', 'nativeDisplayMode'),
    'fex.restore-gamma.v1': ('restoreGamma', 'restoreGamma'),
    'fex.native-shell.v1': ('macDockAndNotifications', 'nativeShell'),
    'fex.live-controls.v1': ('liveMacControls', 'liveControls'),
    'fex.dualsense.v1': ('dualSense', 'dualSense'),
    'fex.mesa-graphics.v1': ('wineD3D', 'mesaGraphics'),
    'fex.chromium-defaults.v1': ('disableChromiumDefaults', 'chromiumDefaults'),
    'fex.file-memory-options.v1': ('fileMemoryOptions', 'fileMemoryOptions'),
}
# These use the same receipt format as the original launch policy. Screen and
# controller options also require the host that actually consumes the request.
MESA_CLIENTS = ('graphics.py', 'probes/50_mesa.json', WINE_LIB + 'x86_64-unix/win32u.so',
                WINE_LIB + 'x86_64-windows/d3d9.dll', WINE_LIB + 'x86_64-windows/d3d11.dll',
                WINE_LIB + 'x86_64-windows/dxgi.dll', WINE_LIB + 'x86_64-windows/wined3d.dll',
                'sysroot/usr/lib/x86_64-linux-gnu/libEGL.so.1.1.0',
                'sysroot/usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0.0.0',
                'sysroot/usr/lib/x86_64-linux-gnu/libgallium-25.0.7-2+deb13u1.so')
SETTINGS_CONSUMERS = {
    'fex.wine-ahead.v1': ('opt/wine-devel/bin/wineserver', WINE_LIB + 'x86_64-windows/wineboot.exe'),
    'fex.guest-options.v1': (WINE_LIB + 'x86_64-windows/user32.dll', WINE_LIB + 'x86_64-windows/comctl32_v6.dll',
                             'graphics.py', 'bin/wsd'),
    'fex.zero-pages.v1': ('bin/fexdarwin-run',),
    'fex.streamline-log.v1': ('probes/fex-x64-launch.exe',),
    'fex.winetricks-settings.v1': (WINE_LIB + 'x86_64-windows/reg.exe', 'probes/fex-x64-launch.exe',
                                   WINE_LIB + 'x86_64-windows/ntdll.dll', WINE_LIB + 'x86_64-unix/win32u.so'),
    'fex.activation-fixes.v1': ('bin/wsd',),
    'fex.display-resync.v1': ('bin/wsd',),
    'fex.game-input-source.v1': ('bin/wsd',),
    'fex.native-display-mode.v1': ('bin/wsd',),
    'fex.restore-gamma.v1': ('bin/wsd', WINE_LIB + 'x86_64-unix/wineobelisk.so'),
    'fex.native-shell.v1': ('bin/wsd', WINE_LIB + 'x86_64-unix/wineobelisk.so', WINE_LIB + 'x86_64-windows/explorerframe.dll'),
    'fex.live-controls.v1': ('bin/wsd', WINE_LIB + 'x86_64-unix/wineobelisk.so', WINE_LIB + 'x86_64-windows/user32.dll',
                              WINE_LIB + 'x86_64-windows/comctl32.dll', WINE_LIB + 'x86_64-windows/comctl32_v6.dll'),
    'fex.dualsense.v1': ('bin/wsd', WINE_LIB + 'x86_64-unix/winebus.so', WINE_LIB + 'x86_64-windows/winebus.sys',
                         WINE_LIB + 'x86_64-windows/hidclass.sys', WINE_LIB + 'x86_64-windows/xinput1_3.dll'),
    'fex.mesa-graphics.v1': MESA_CLIENTS,
    'fex.d3d9-split.v1': MESA_CLIENTS,
    'fex.compatibility-options.v1': (WINE_LIB + 'x86_64-unix/ntdll.so',),
    'fex.file-memory-options.v1': (WINE_LIB + 'x86_64-unix/ntdll.so', WINE_LIB + 'x86_64-windows/kernelbase.dll'),
    'fex.chromium-defaults.v1': (WINE_LIB + 'x86_64-windows/kernelbase.dll',),
    'fex.registry.v1': (WINE_LIB + 'x86_64-windows/regedit.exe', WINE_LIB + 'x86_64-windows/explorer.exe',
                        WINE_LIB + 'x86_64-windows/ntdll.dll'),
    'fex.appearance.v1': (WINE_LIB + 'x86_64-windows/regedit.exe',),
    'fex.sync-mode.v1': ('bin/fexdarwin-run', WINE_LIB + 'x86_64-unix/ntdll.so', 'opt/wine-devel/bin/wineserver'),
    'fex.game-mode.v1': ('display-identity.py',),
    'fex.unreal-settings.v1': (),  # FineWineRunnerPlan owns the complete ini policy.
    'fex.unreal-videos.v1': (WINE_LIB + 'x86_64-windows/winegstreamer.dll', WINE_LIB + 'x86_64-unix/winegstreamer.so'),
    'fex.launch-policy.v1': ('probes/fex-x64-launch.exe', WINE_LIB + 'x86_64-windows/ntdll.dll',
                             WINE_LIB + 'x86_64-unix/ntdll.so'),
    'fex.folders.v1': ('bin/fexdarwin-run',),
    'fex.input.v1': (),  # The WSD and plan already identify this contract.
    'fex.audio-period.v1': (WINE_LIB + 'x86_64-unix/wineobeliskaudio.so',),
    'fex.pipeline-archive.v1': ('graphics.py', RENDERER),
}


INSTALLER_CONSUMERS = ('msi.py', WINE_LIB + 'x86_64-windows/msiexec.exe', WINE_LIB + 'x86_64-windows/msi.dll')


# Extensions of the private launch policy, not new settings or general
# Windows associations. A package without an extension remains usable.
DOCUMENT_HANDLER = WINE_LIB + 'x86_64-windows/notepad.exe'
LAUNCH_MODES = {'fex.command-open.v1': ('commandOpen', (DOCUMENT_HANDLER,)),
                'fex.steam-app-id.v1': ('steamAppID', ()),
                'fex.steam-options.v1': ('steamAppID', ())}


def live_metalfx_digest(config):
    # Bind the four fixed-width digests as a set. An older component swapped
    # together with its own valid receipt must not inherit the live marker.
    record = config['presentation']
    parts = [config['fullscreen'], record['plan'], *(record['settings'][p] for p in LAUNCH_RELAY)]
    return hashlib.sha256(''.join(parts).encode('ascii')).hexdigest()


def settings_digest(record, feature):
    # A newly sealed legacy consumer or relay cannot reuse a marker from a different set.
    if feature in LAUNCH_MODES:
        paths = (*SETTINGS_COMMON, *SETTINGS_CONSUMERS['fex.launch-policy.v1'], *LAUNCH_MODES[feature][1])
    else:
        paths = (*SETTINGS_COMMON, *SETTINGS_CONSUMERS[feature])
    parts = [feature, record['plan'], *(record['settings'][p] for p in paths)]
    return hashlib.sha256(''.join(parts).encode('ascii')).hexdigest()


def settings_features(receipt, matches, only=None):
    if not isinstance(receipt, dict) or not all(component_matches(p, receipt.get(p)) for p in SETTINGS_COMMON):
        return []

    features = [name for name, consumers in SETTINGS_CONSUMERS.items()
                if (only is None or name in only) and all(matches(p) for p in consumers)]
    if only is None and all(matches(p) for p in INSTALLER_CONSUMERS):
        features.append('fex.msi.v1')
    return features


def component_matches(name, expected, *, executable=True):
    if not isinstance(expected, str) or not re.fullmatch('[0-9a-f]{64}', expected):
        return False
    path = ROOT / name
    try:
        with directory(path.parent) as base, regular_file(path.name, dir_fd=base) as image:
            info = os.fstat(image.fileno())
            if not info.st_size or (executable and not info.st_mode & 0o111):
                return False
            digest = hashlib.sha256()
            for block in iter(lambda: image.read(65536), b''):
                digest.update(block)
            return digest.hexdigest() == expected
    except (OSError, ValueError):
        return False


def verified_display():
    # A copied display bundle can lose its hard link. Verify both files.
    try:
        with regular_file(ROOT / 'backend.json') as stream:
            data = stream.read(8193)
        config = json.loads(data) if len(data) <= 8192 else None
        if isinstance(config, dict) and all(component_matches(name, config.get('fullscreen'))
                for name in ('bin/wsd', 'FineWine FEX Display.app/Contents/MacOS/wsd')):
            return config
    except (OSError, ValueError, RecursionError):
        pass
    return {}


def supports_fullscreen():
    return bool(verified_display())


def presentation_features(record, *, settings_only=None):
    # Unlike WSD scaling, the capsule also needs an instrumented native
    # renderer. A stock DXMT framework has the exact same on-disk name.
    if not isinstance(record, dict) or not component_matches('bin/FineWineRunnerPlan', record.get('plan')):
        return []
    receipt = record.get('settings')

    # Cache only this preflight, not the next hello/launch. Names come from
    # the fixed consumer tables, never from the receipt or the prefix.
    shader = record.get('shaderIPC')

    @cache
    def matches(path):
        executable = path == RENDERER and shader == 'settings'
        return isinstance(receipt, dict) and component_matches(path, receipt.get(path), executable=executable)

    wanted = settings_only
    if wanted is not None and not LAUNCH_MODES.keys().isdisjoint(wanted):
        wanted = {*wanted, 'fex.launch-policy.v1'}
        if 'fex.steam-app-id.v1' in wanted:
            wanted.add('fex.steam-options.v1')
    features = settings_features(receipt, matches, wanted)
    if 'fex.launch-policy.v1' in features:
        for name, (marker, extra) in LAUNCH_MODES.items():
            if (marker in record and (wanted is None or name in wanted) and all(matches(p) for p in extra)
                    and record[marker] == settings_digest(record, name)):
                features.append(name)
        # New and legacy relays seal the same consumer set with different
        # version tags. Only the newer contract includes both capabilities.
        if 'fex.steam-options.v1' in features:
            features.append('fex.steam-app-id.v1')
    if (record.get('unrealLauncher') is True and 'fex.unreal-settings.v1' in features
            and 'fex.launch-policy.v1' in features):
        features.append('fex.unreal-launcher.v1')
    if record.get('compatibilityOptions') is not True and 'fex.compatibility-options.v1' in features:
        features.remove('fex.compatibility-options.v1')
    for feature, (_, marker) in SEALED_SETTINGS.items():
        if feature in features and record.get(marker) != settings_digest(record, feature):
            features.remove(feature)
    # This extension uses the same verified Mesa clients and relay. Do
    # not grant the split mode to a legacy all-software bundle or plan.
    if ('fex.d3d9-split.v1' in features and (record.get('d3d9Split') is not True or
            record.get('mesaGraphics') != settings_digest(record, 'fex.mesa-graphics.v1'))):
        features.remove('fex.d3d9-split.v1')
    if settings_only is not None:
        return features  # Launch need not hash the renderer and unrelated Wine modules.
    if record.get('metalFX') is True:
        features.append('fex.metalfx.v1')
    shader_matches = matches(RENDERER) if shader == 'settings' else component_matches(RENDERER, shader)
    if shader_matches:
        features.append('fex.shader-overlay.v1')
        if record.get('dxmtRecipes') is True and 'fex.pipeline-archive.v1' in features:
            features.append('fex.dxmt-recipes.v1')
    ui = record.get('nativeUI')
    if isinstance(ui, dict):
        @cache
        def native_matches(path):
            digest = ui.get(path)
            if digest == 'settings':
                return matches(WINE_LIB + path)
            # Legacy receipts and UI-only images have an inline digest.
            return component_matches(WINE_LIB + path, digest, executable=False)

        extensions = record.get('nativeExtensions')
        for feature, images in NATIVE_UI.items():
            if feature in NATIVE_MARKERS and (not isinstance(extensions, list) or feature not in extensions):
                continue
            # Control drawing follows the prefix palette. The appearance receipt
            # also seals the relay that turns off this WSD capability.
            if feature == 'fex.native-controls.v1' and 'fex.appearance.v1' not in features:
                continue
            # Wine loads guest images as data, including 0644 PE files.
            if all(native_matches(path) for path in images):
                features.append(feature)
    return features


def display_features():
    features = ['fex.darwin.v1', 'fex.display.v1', 'fex.metal-hud.v1', 'fex.rounded-windows.v1', 'fex.locale.v1']
    config = verified_display()
    if config:
        features.append('fex.fullscreen.v1')
        record = config.get('presentation')
        features.extend(presentation_features(record))
        if 'fex.folders.v1' in features:
            features.append('fex.move-prefix.v1')
        # Live control uses the signed display and the supervisor pair, not
        # the guest script, shader IPC or any Wine-side settings consumer.
        if 'fex.metalfx.v1' in features and 'liveMetalFX' in record:
            receipt = record.get('settings')
            if (isinstance(receipt, dict) and all(component_matches(p, receipt.get(p)) for p in LAUNCH_RELAY)
                    and record['liveMetalFX'] == live_metalfx_digest(config)):
                features.append('fex.live-metalfx.v1')
    if 'd3d12' in PROGRAMS:
        # A DLL name alone says nothing about the native DXMT build. Reuse
        # launch preflight without starting Wine or accessing any prefix.
        try:
            with directory(ROOT) as base:
                if runpy.run_path(str(ROOT / 'verify-images.py'))['check_graphics'](base):
                    features.append('fex.d3d12.v1')
        except (OSError, KeyError, ValueError):
            pass  # launch still fails closed with the precise image error
    return features


def query(command, args):
    if command == 'hello':
        return {'protocol': 1, 'runner': RUNTIME, 'version': '1.1', 'features': display_features()}
    if command == 'targets':
        return {'targets': [{'id': TARGET, 'name': 'Darwin / FEX x64', 'state': 'stopped'}]}
    prefix, state, _ = prefix_state(args)
    owned = check_owner(state, prefix)
    if command == 'check':
        return {'ok': True}
    if command == 'programs':
        return {'programs': [{'key': key, 'name': name, 'path': path, 'source': 'start_menu', 'icon': None}
                             for key, (name, path, _) in PROGRAMS.items()]}
    return control(command, args, state, owned)


def timestamp():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def prepare_result(stack, args):
    # Swift writes beside the log, not necessarily under HOME. The CLI may
    # reuse a previous runner result, but never clobber an unrelated file.
    path = plain_path(args.result)
    protected = [ROOT, STATE_ROOT.resolve()]
    if getattr(args, 'prefix', None):
        protected.append(args.prefix.resolve())
    if (any(path.is_relative_to(p) for p in protected) or
            '/library/application support/finewine-fex-darwin/' in str(path).casefold() or
            path.name.casefold() in ('finewine.json', 'runtime.json', CONTROL, 'runner.owner', 'exit-code') or
            (getattr(args, 'file', None) and path == args.file.resolve())):
        raise Failure('refused', 'unsafe result destination')
    parent = stack.enter_context(directory(path.parent))
    try:
        with regular_file(path.name, dir_fd=parent) as f:
            old = os.fstat(f.fileno())
            if old.st_nlink != 1 or old.st_uid != os.getuid() or old.st_size > 65536:
                raise ValueError('unsafe existing result')
            previous = json.load(f)
            if (not isinstance(previous, dict) or previous.get('protocol') != 1 or
                    previous.get('status') not in ('exited', 'terminated', 'failed') or
                    not {'started', 'ended', 'exitCode', 'failure'} <= previous.keys()):
                raise ValueError('not a runner result')
    except FileNotFoundError:
        old = None
    except (OSError, ValueError) as e:
        raise Failure('refused', 'refusing to overwrite an unrelated result file') from e
    return parent, path.name, old


def write_result(parent, name, old, result):
    temp = '.result-' + uuid.uuid4().hex
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(result, f)
        if old is None:
            # Publish atomically, without replacing a file created during the run.
            os.link(temp, name, src_dir_fd=parent, dst_dir_fd=parent)
        else:
            current = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if not os.path.samestat(old, current) or current.st_ctime_ns != old.st_ctime_ns:
                raise OSError('result destination changed during launch')
            os.replace(temp, name, src_dir_fd=parent, dst_dir_fd=parent)
    finally:
        try:
            os.unlink(temp, dir_fd=parent)
        except FileNotFoundError:
            pass


def main(argv):
    with ExitStack() as stack:
        return dispatch(argv, stack)


def dispatch(argv, stack):
    command = argv[0] if argv else ''
    args = argparse.Namespace(result=None)
    destination = None
    result = dict(protocol=1, status='failed', exitCode=None, exitCodeHex=None, pid=None,
                  failure=None, reason=None, started=timestamp())
    try:
        try:
            parse(command, argv[1:], args)
        finally:
            # A usage error also gets a result, but only at a safe destination.
            if args.result is not None:
                destination = prepare_result(stack, args)
        installation()
        if command not in RUN_COMMANDS and command != 'prepare':
            print(json.dumps(query(command, args)))
            return 0
        with managed_runtime_lock(), preparation_gate(args.prefix, preparing=command == 'prepare') as gate:
            args.preparation_fd = gate
            status, code = run(command, args, *prefix_state(args))
        if command == 'prepare':
            print(json.dumps({'prepared': status == 'exited' and code == 0}))
            return 0
        result['status'] = status
        line = status
        if status == 'exited':
            hex_code = f'0x{code:08X}'
            result.update(exitCode=code, exitCodeHex=hex_code)
            line = f'exit {code} ({hex_code})'
        code &= 0xff
    except (Failure, OSError, ValueError, RuntimeError) as e:
        reason = ' '.join(str(e).splitlines())
        if command == 'check':
            print(json.dumps({'ok': False, 'reason': reason}))
            return 1
        kind = e.kind if isinstance(e, Failure) else 'runner'
        result.update(failure=kind, reason=reason)
        line = f'failed {kind}: {reason}'
        code = {'runner': 125, 'refused': 126, 'usage': 127}[kind]
    if destination is not None:
        try:
            write_result(*destination, dict(result, ended=timestamp()))
        except OSError as e:
            line, code = f'failed runner: cannot write result: {e}', 125
    print(f'{RUNTIME}: {line}', file=sys.stderr)
    return code


if __name__ == '__main__':
    os.umask(0o077)
    sys.exit(main(sys.argv[1:]))
