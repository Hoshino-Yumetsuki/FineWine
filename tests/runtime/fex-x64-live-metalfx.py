#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check live MetalFX commands from FineWineCore to two real Darwin FEX displays.

    python3 -IB tests/runtime/fex-x64-live-metalfx.py PACKAGED_RUNNER [--core-build DIR]

Requires a current FineWineCore debug build, a graphical session and MetalFX.
This tests WSD acknowledgement, not upscaled pixels. All output is disposable.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import time
import uuid


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
CORE = REPO / 'finewine-app/.build/debug'
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
INITIAL = {'A': False, 'B': True}

WINDOW = r'''
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

int main(void)
{
    WNDCLASSW cls = {0};
    HWND window;
    HANDLE ready;
    DWORD start;
    MSG msg;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpfnWndProc = DefWindowProcW;
    cls.lpszClassName = L"FineWineLiveProbe";
    cls.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    if (!RegisterClassW(&cls)) return 1;
    window = CreateWindowW(cls.lpszClassName, L"FineWine MetalFX probe", WS_OVERLAPPEDWINDOW,
                           64, 64, 320, 180, NULL, NULL, cls.hInstance, NULL);
    if (!window) return 2;
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    if (!IsWindowVisible(window) || IsIconic(window)) return 3;
    ready = CreateFileW(L"C:\\LiveProbe\\ready", GENERIC_WRITE, 0, NULL, CREATE_NEW, 0, NULL);
    if (ready == INVALID_HANDLE_VALUE) return 4;
    CloseHandle(ready);
    start = GetTickCount();
    while (IsWindowVisible(window) && GetTickCount() - start < 180000)
    {
        if (DeleteFileW(L"C:\\LiveProbe\\quit"))
        {
            DestroyWindow(window);
            return 0;
        }
        if (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        else Sleep(25);
    }
    return 5; /* timeout or unexpected close */
}
'''

# Build with the app's implementation, not a second copy of its notification protocol.
CLIENT = r'''
import Foundation
import FineWineCore

let args = CommandLine.arguments
if args[1] == "lookup" {
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    let dir = URL(fileURLWithPath: args[3], isDirectory: true)
    var manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: root.appendingPathComponent("runtime.json")))
    manifest.root = root.path
    let runtime = WineRuntime(manifest: manifest, root: root, kind: .managed)
    var metadata = PrefixMetadata(id: UUID(uuidString: args[4])!, name: "Fixture", runtimeID: runtime.id)
    metadata.runnerTarget = args[5]
    let prefix = Prefix(metadata: metadata, directory: dir)
    guard let id = try LiveUpscaling.fexSession(runtime: runtime, prefix: prefix) else { exit(2) }
    print(id.uuidString.lowercased())
    exit(0)
}
let sessions = args.dropFirst(2).map { UUID(uuidString: $0)! }
if args[1] == "read" {
    print(sessions.map { session in
        LiveUpscaling.current(session: session).map { $0 ? "on" : "off" } ?? "nil"
    }.joined(separator: " "))
} else {
    print(LiveUpscaling.set(args[1] == "on", session: sessions[0]) ? "sent" : "unsent")
}
'''


class LiveSmoke(SMOKE['Smoke']):
    def failure(self, tag, reason):
        # Don't copy raw runner stderr, paths or JSON into the test report.
        return RuntimeError(f'{tag}: runner command or result failed')


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def build(smoke, home, core):
    require((core / 'FineWineCore.swiftmodule').exists() and (core / 'FineWineCore.o').is_file(),
            'missing FineWineCore build; specify --core-build')
    (home / 'window.c').write_text(WINDOW)
    (home / 'main.swift').write_text(CLIENT)
    xcrun = ['/usr/bin/xcrun', '--sdk', 'macosx']
    sdk = subprocess.check_output([*xcrun, '--show-sdk-path'], env=smoke.env, cwd=home,
                                  stderr=subprocess.DEVNULL, text=True, timeout=15).strip()
    cc = ['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', 'window.c', '-o', 'probe.exe', '-luser32']
    swift = [*xcrun, 'swiftc', '-sdk', sdk, '-swift-version', '5', '-target', 'arm64-apple-macosx26.0',
             '-module-cache-path', 'modules', '-I', core, 'main.swift', core / 'FineWineCore.o', '-o', 'client']
    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [(pool.submit(subprocess.run, command, env=smoke.env, cwd=home, capture_output=True, timeout=120), message)
                for command, message in ((cc, 'Win32 probe build failed'), (swift, 'Swift client build failed'))]
        for job, message in jobs:
            require(job.result().returncode == 0, message)


def exercise(smoke, home, core):
    features = smoke.query('hello').get('features', [])
    for feature in ('fex.live-metalfx.v1', 'fex.metalfx.v1'):
        require(feature in features, f'missing {feature}')
    build(smoke, home, core)
    snapshots, folders = {}, {}
    for name, on in INITIAL.items():
        prefix = smoke.prefixes[name]
        meta = prefix / 'finewine.json'
        data = json.loads(meta.read_bytes())
        data['settings'] = dict(metalFXUpscaling=on)
        snapshots[meta] = json.dumps(data).encode()
        meta.write_bytes(snapshots[meta])
        # Bootstrap the runner-owned C: before installing our own launch --path target.
        tag = name + '-boot'
        smoke.start(tag, 'launch', name, '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    for name, prefix in smoke.prefixes.items():
        smoke.finish(name + '-boot')
        state = home / 'Library/Application Support/FineWine-FEX-Darwin' / json.loads(snapshots[prefix / 'finewine.json'])['id']
        drive = state / 'home/prefix/drive_c'
        require(drive.resolve(strict=True) == drive and (state / 'runner.owner').read_bytes() == os.fsencode(prefix),
                f'{name}: unexpected guest drive or owner')
        folders[name] = drive / 'LiveProbe'
        folders[name].mkdir()
        (folders[name] / 'probe.exe').write_bytes((home / 'probe.exe').read_bytes())

    def launch(name, tag):
        smoke.start(tag, 'launch', name, '--path', r'C:\LiveProbe\probe.exe')

    def session(name, tag):
        child, started = smoke.jobs[tag]
        ready = folders[name] / 'ready'
        while not ready.is_file():
            require(child.poll() is None and time.monotonic() - started < 90, f'{tag}: window not ready')
            time.sleep(0.1)
        ready.unlink()
        # Smoke.query uses exclusive log names; give each running query a fresh tag.
        query = tag + '-running'
        smoke.start(query, 'running', name)
        reply = json.loads(smoke.wait(query, SMOKE['QUERY_TIMEOUT'], 0))
        running = reply.get('running') if isinstance(reply, dict) else None
        require(isinstance(running, list) and len(running) == 1 and isinstance(running[0], dict),
                f'{tag}: expected exactly one running launch')
        token = running[0].get('launch')
        require(isinstance(token, str) and str(uuid.UUID(token, version=4)) == token,
                f'{tag}: expected lowercase v4 launch UUID')
        prefix = smoke.prefixes[name]
        identity = json.loads(snapshots[prefix / 'finewine.json'])
        require(client('lookup', smoke.runner.parent, prefix, identity['id'], identity['runnerTarget']) == token,
                f'{tag}: FineWineCore and runner disagree on the display session')
        return token

    def finish(name, tag):
        (folders[name] / 'quit').touch(exist_ok=False)
        smoke.finish(tag)

    def client(action, *tokens):
        result = subprocess.run([home / 'client', action, *tokens], env=smoke.env, cwd=home,
                                capture_output=True, text=True, timeout=5)
        require(result.returncode == 0, 'LiveUpscaling client failed')
        return result.stdout.strip()

    def expect(tokens, expected, label, fixed=()):
        # A successful send is NOT an ack. Require the entire pair to settle,
        # including the untouched display, across multiple WSD polling intervals.
        deadline = time.monotonic() + 10
        stable = None
        while time.monotonic() < deadline:
            observed = client('read', *tokens)
            states = observed.split()
            require(len(states) == len(tokens) and all(s in ('on', 'off', 'nil') for s in states),
                    'invalid LiveUpscaling client response')
            for index in fixed:
                require(states[index] == expected.split()[index], f'{label}: unrelated session changed')
            if observed == expected:
                if stable is None:
                    stable = time.monotonic()
                if time.monotonic() - stable >= 0.6:
                    return
            else:
                stable = None
            time.sleep(0.1)
        raise RuntimeError(f'{label}: expected WSD ack {expected}, got {observed}')

    def unchanged():
        for meta, original in snapshots.items():
            require(meta.read_bytes() == original, f'{meta.parent.name}: prefix metadata changed')

    launch('A', 'A1')
    launch('B', 'B1')
    a, b = session('A', 'A1'), session('B', 'B1')
    require(a != b, 'concurrent launch UUIDs must differ')
    expect((a, b), 'off on', 'startup')
    for target, action, expected in ((a, 'on', 'on on'), (b, 'off', 'on off'),
                                     (a, 'off', 'off off'), (b, 'on', 'off on'),
                                     (a, 'on', 'on on'), (b, 'off', 'on off')):
        require(client(action, target) == 'sent', 'live command not sent')
        expect((a, b), expected, 'toggle', fixed=(1,) if target == a else (0,))
        unchanged()

    finish('A', 'A1')
    expect((a, b), 'nil off', 'retired A', fixed=(1,))
    launch('A', 'A2')
    fresh = session('A', 'A2')
    require(fresh not in (a, b), 'reused launch UUID')
    expect((a, fresh, b), 'nil off off', 'restart from metadata', fixed=(0, 2))
    require(client('on', a) == 'unsent', 'retired session accepted a command')
    expect((a, fresh, b), 'nil off off', 'stale command', fixed=(0, 1, 2))
    require(client('on', fresh) == 'sent', 'replacement command not sent')
    expect((a, fresh, b), 'nil on off', 'replacement command', fixed=(0, 2))
    unchanged()
    finish('A', 'A2')
    finish('B', 'B1')
    expect((fresh, b), 'nil nil', 'shutdown')
    unchanged()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime_root', type=Path)
    parser.add_argument('--core-build', type=Path, default=CORE, help='directory with FineWineCore.o and .swiftmodule')
    args = parser.parse_args()
    root = args.runtime_root.resolve(strict=True)
    require((root / 'runner.py').is_file(), 'missing runner.py')
    with tempfile.TemporaryDirectory(prefix='fex-live-metalfx-') as tmp:
        work = Path(tmp).resolve()
        home = work / 'home'
        home.mkdir()
        smoke = LiveSmoke(root, work, home)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home, args.core_build.resolve())
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            smoke.prefixes = {name: path for name, path in smoke.prefixes.items() if name + '-boot' in smoke.jobs}
            clean = smoke.cleanup()
        require(clean, 'runner cleanup failed')
    print('fex-x64-live-metalfx: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except RuntimeError as error:
        sys.exit(f'fex-x64-live-metalfx: FAIL: {error}')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-live-metalfx: FAIL: {type(error).__name__}')
