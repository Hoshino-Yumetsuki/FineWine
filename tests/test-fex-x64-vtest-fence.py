#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test Darwin vtest fence retirement with a live and a closed pipe reader.

Usage: python3 tests/test-fex-x64-vtest-fence.py TEST_SERVER RENDER_SERVER
"""

import argparse
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

TIMEOUT = 5
CREATE_RENDERER = 8
PING_PROTOCOL_VERSION = 10
PROTOCOL_VERSION = 11
CONTEXT_INIT = 17
SUBMIT_CMD2 = 24
NEPTUNE = 7
RING_IDX = 1
IN_FENCE_FD = 2
OUT_FENCE_FD = 4


@contextmanager
def connect(server, path):
    deadline = time.monotonic() + TIMEOUT
    while server.poll() is None:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(TIMEOUT)
            try:
                client.connect(path)
            except (FileNotFoundError, ConnectionRefusedError):
                if time.monotonic() >= deadline:
                    raise TimeoutError('test server did not start listening')
                time.sleep(0.01)
                continue
            yield client
            return
    raise RuntimeError('test server exited before connection')


def command(opcode, *payload):
    return struct.pack(f'={2 + len(payload)}I', len(payload), opcode, *payload)


def round_trip(client, request):
    # PROTOCOL_VERSION and PING must each return the requested header and payload.
    client.sendall(request)
    reply = bytearray()
    while len(reply) < len(request):
        data = client.recv(len(request) - len(reply))
        if not data:
            raise RuntimeError(f'EOF after {len(reply)} of {len(request)} reply bytes')
        reply.extend(data)
    if reply != request:
        raise RuntimeError(f'expected {request.hex()}, received {reply.hex()}')


def receive_fence(client):
    data, fds, flags, _ = socket.recv_fds(client, 1, 1)
    if data != b'\0' or len(fds) != 1 or flags & socket.MSG_CTRUNC:
        for fd in fds:
            os.close(fd)
        raise RuntimeError(f'expected one SCM_RIGHTS fence, got {data!r}, {len(fds)} fds, flags={flags}')
    return os.fdopen(fds[0], 'rb', buffering=0)


def read_fence(fence):
    if not select.select([fence], [], [], TIMEOUT)[0]:
        raise TimeoutError('fence did not retire')
    value = fence.read(1)
    if value != b'\x01':
        raise RuntimeError(f'expected fence byte 1, received {value!r}')


def exercise(server, path, close_a):
    phase = 'connect'
    try:
        with connect(server, path) as client:
            phase = 'create renderer and select protocol v3'
            name = b'vtest-fence\0'
            # Only CREATE_RENDERER counts bytes rather than dwords.
            client.sendall(struct.pack('=II', len(name), CREATE_RENDERER) + name)
            round_trip(client, command(PROTOCOL_VERSION, 3))

            phase = 'initialize Neptune and receive fence A'
            client.sendall(command(CONTEXT_INIT, NEPTUNE))
            # Two empty CPU ring 0 batches. The server cannot return to its
            # fence poll loop until it receives B's input fd in this dispatch.
            client.sendall(command(SUBMIT_CMD2, 2,
                                   RING_IDX | OUT_FENCE_FD, 0, 0, 0, 0, 0, 0, 0,
                                   RING_IDX | OUT_FENCE_FD | IN_FENCE_FD, 0, 0, 0, 0, 0, 0, 0))
            with receive_fence(client) as a:
                if select.select([a], [], [], 0)[0]:
                    raise RuntimeError('fence A already readable before releasing B')
                if close_a:
                    a.close()
                phase = 'release batch B'
                with open(os.devnull, 'rb') as gate:
                    if socket.send_fds(client, [b'\0'], [gate.fileno()]) != 1:
                        raise RuntimeError('failed to send input fence fd')
                phase = 'receive and read fence B'
                with receive_fence(client) as b:
                    read_fence(b)
                if not close_a:
                    phase = 'read fence A'
                    read_fence(a)
            phase = 'ping after retirement'
            round_trip(client, command(PING_PROTOCOL_VERSION))
    except (OSError, RuntimeError) as error:
        raise RuntimeError(f'{phase}: {error}') from error


def run_case(test_server, render_server, close_a):
    with tempfile.TemporaryDirectory(prefix='vtest-', dir='/tmp') as tmp, tempfile.TemporaryFile(dir=tmp) as log:
        path = f'{tmp}/socket'
        env = {
            'HOME': tmp, 'TMPDIR': tmp, 'PATH': '/usr/bin:/bin',
            'RENDER_SERVER_EXEC_PATH': str(render_server), 'NPT_BACKEND': 'dxmt',
            'NPT_D3D11_LIBRARY_PATH': os.devnull, 'NPT_DXGI_LIBRARY_PATH': os.devnull,
            'NPT_D3D12_LIBRARY_PATH': os.devnull,
        }
        # restore_signals resets SIGPIPE to SIG_DFL even when Python inherited SIG_IGN.
        server = subprocess.Popen([test_server, '--no-virgl', '--no-loop-or-fork', '--socket-path', path],
                                  cwd=tmp, env=env, restore_signals=True, stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=subprocess.STDOUT)
        try:
            failure = None
            try:
                exercise(server, path, close_a)
            except RuntimeError as error:
                failure = str(error)
            # EOF on B may precede delivery of the child's exit status. Reap
            # before diagnosing it so a SIGPIPE is not reported as a setup error.
            try:
                status = server.wait(timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                outcome = 'test server did not exit'
            else:
                if not failure and status == 0:
                    return
                outcome = f'test server exit status {status}'
                if status == -signal.SIGPIPE:
                    outcome += ' (SIGPIPE)'
            detail = os.pread(log.fileno(), 4096, 0).decode(errors='replace').strip()
            raise RuntimeError('\n'.join(filter(None, (failure, outcome, detail))))
        finally:
            if server.poll() is None:
                server.kill()
                server.wait(timeout=TIMEOUT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('test_server', type=Path)
    parser.add_argument('render_server', type=Path)
    args = parser.parse_args()
    for path in (args.test_server, args.render_server):
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f'not an executable file: {path}')

    # An inherited signal mask is separate from the child signal disposition.
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGPIPE})
    for close_a, label in ((False, 'live reader control'), (True, 'closed reader')):
        try:
            run_case(args.test_server.resolve(), args.render_server.resolve(), close_a)
        except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
            sys.exit(f'vtest-fence: FAIL ({label}): {error}')
        print(f'vtest-fence: PASS ({label})', flush=True)


if __name__ == '__main__':
    main()
