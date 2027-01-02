#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Verify settings in AMD64 Windows processes. Only uses a disposable HOME and prefix.

python3 -IB tests/runtime/fex-x64-settings.py PACKAGED_RUNNER --work NEW_DIRECTORY
"""
import argparse
import base64
import json
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tempfile
import uuid

HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))


def exercise(smoke, home):
    features = set(smoke.query('hello')['features'])
    expected = {'fex.registry.v1', 'fex.launch-policy.v1', 'fex.folders.v1', 'fex.input.v1', 'fex.audio-period.v1'}
    if expected - features:
        raise ValueError('missing settings contracts: ' + str(sorted(expected - features)))
    if 'fex.compatibility-options.v1' in features:
        dualstack(smoke, home)
    smoke.env['FW_PARENT_ONLY'] = 'must not reach the guest'
    downloads = home / 'Downloads'
    downloads.mkdir(mode=0o700)
    marker = downloads / 'FineWineTest.txt'
    marker.write_bytes(b'marker')
    exe = home / 'settings.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-municode', '-s',
                    HERE / 'fex-x64-settings.c', '-o', exe, '-ladvapi32', '-lntdll', '-luser32', '-lgdi32'], env=smoke.env, check=True)
    meta = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(meta.read_bytes())
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / data['id']
    guest = state / 'home/prefix'
    overrides = [dict(id=str(uuid.uuid4()), name='FineWineFixture.DLL', order='builtin,native')]
    env = [dict(id=str(uuid.uuid4()), name=name, value=value) for name, value in
           [('DEMO_OVERRIDE', 'prefix'), ('DEMO_PREFIX', 'prefix'), ('WINEPREFIX', 'invalid')]]
    settings = dict(windowsVersion='win11', windowsBuild='22451', automaticDPI=False, dpi=132, dllOverrides=overrides,
                    environment=env, gameFixChanges=dict(processorLimit=2), keepFEXDownloadsInPrefix=False)
    data['settings'] = settings
    meta.write_text(json.dumps(data))
    policy = home / 'tmp' / f'finewine-fex-launch-{uuid.uuid4()}.json'
    previous = None
    for tag, custom, shared in [('private', True, False), ('shared', True, True), ('rollback', False, False),
                                ('repeat', False, False)]:
        if not custom:
            data['settings'] = dict(windowsVersion='win10', automaticDPI=False, dpi=96)
            meta.write_text(json.dumps(data))
        record = dict(arguments=['custom' if custom else 'reset', 'shared' if shared else 'private'], isCommand=False,
                      environment=[dict(name='Demo_Override', value='program=OK $HOME')] if custom else [])
        policy.write_text(json.dumps(record))
        policy.chmod(0o600)
        args = ['--file', exe, '--launch-policy', policy]
        if shared:
            args.append('--share-downloads')
        smoke.start(tag, 'run-file', 'A', *args)
        out = smoke.finish(tag)
        smoke.require(tag, b'settings: PASS' in out and b'program=OK' not in smoke.log(tag, 'stderr').read_bytes(),
                      'missing settings result or leaked environment')
        print(out.decode('ascii').strip(), flush=True)
        stamp = (guest / '.finewine-fonts').stat().st_mtime_ns
        if tag in ('shared', 'repeat'):
            smoke.require(tag, stamp == previous, 'unchanged settings triggered a registry import')
        previous = stamp
        smoke.require(tag, marker.read_bytes() == (b'marker' if tag == 'private' else b'marker!'),
                      'incorrect scoped Downloads binding')
        smoke.require(tag, not (guest / 'drive_c/users/user/Downloads').is_symlink(), 'persistent Downloads link')
    if 'fex.steam-app-id.v1' in features:
        installed_metadata(smoke, guest, exe, meta, data, policy, features)
    if 'fex.unreal-settings.v1' in features:
        installed_fixes(smoke, guest, exe, meta, data)
    if 'fex.appearance.v1' in features:
        # Resolve the actual Mac palette under the same isolated HOME. Never
        # change the system appearance, even for the dark/light controls.
        # A Retina desktop's automatic DPI may avoid small-size gasp ranges entirely.
        settings = dict(nativeMacUIVersion=1, macAppearance=True, automaticDPI=False, dpi=96)
        plan = subprocess.check_output([smoke.runner.parent / 'bin/FineWineRunnerPlan'],
                                       input=json.dumps(settings).encode(), env=smoke.env, timeout=10)
        script = base64.b64decode(json.loads(plan)['wineRegistry']['data']).decode('utf-16')
        face, = re.findall(r'"ButtonFace"="([0-9 ]+)"', script)
        theme, = re.findall(r'"ThemeActive"="([01])"', script)
        for tag, enabled in [('palette-on', True), ('palette-off', False), ('palette-repeat', False),
                             ('palette-restore', True)]:
            data['settings'] = dict(settings, macAppearance=enabled)
            meta.write_text(json.dumps(data))
            smoke.start(tag, 'run-file', 'A', '--file', exe,
                        args=('palette', face if enabled else '-', theme if enabled else '1'))
            out = smoke.finish(tag)
            smoke.require(tag, b'palette: PASS' in out, 'system palette did not reach the guest')
            print(out.decode('ascii').strip(), flush=True)
            stamp = (guest / '.finewine-fonts').stat().st_mtime_ns
            if tag == 'palette-repeat':
                smoke.require(tag, stamp == previous, 'palette removal repeated')
            previous = stamp


def installed_metadata(smoke, guest, exe, meta, data, policy, features):
    """Synthetic library, local test EXE only. No Steam client or real game files."""
    library = guest / 'drive_c/Library/steamapps'
    dest = library / 'common/Sample/Sample.exe'
    dest.parent.mkdir(parents=True)
    shutil.copyfile(exe, dest)
    path = r'C:\Library\steamapps\common\Sample\Sample.exe'
    marker = dest.parent / 'steam_appid.txt'
    marker.write_bytes(b'42')
    manifest = library / 'appmanifest_42.acf'
    entry = dict(name='Sample', windowsPath=path, isCommand=False)
    original = meta.read_bytes()
    try:
        for tag, installed, saved, command in [('marker', False, True, False), ('installed', True, True, False),
                                                ('command', True, True, True), ('unsaved', True, False, False),
                                                ('removed', False, True, False)]:
            if installed:
                manifest.write_text('"AppState" { "appid" "42" "StateFlags" "4" "installdir" "Sample" }')
            else:
                manifest.unlink(missing_ok=True)
            meta.write_text(json.dumps(dict(data, programs=[entry] if saved else [], steamAppID='42')))
            mode = 'linked' if installed and saved and not command else 'unlinked'
            policy.write_text(json.dumps(dict(arguments=[mode], isCommand=command,
                                              environment=[dict(name='APP_FIXTURE', value='user=one')])))
            policy.chmod(0o600)
            smoke.start(tag, 'launch', 'A', '--path', path, '--launch-policy', policy)
            smoke.require(tag, b'installed metadata: PASS' in smoke.finish(tag), 'wrong child metadata')
            print(f'[{tag}] application metadata: {mode}', flush=True)
        if {'fex.steam-options.v1', 'fex.sync-mode.v1', 'fex.game-mode.v1'} <= features:
            # Same saved words in both cases. Losing the manifest must restore
            # argv, original render scale and the parent's real NTSync backend.
            words = ['options', 'FINEWINE_SYNC=off', 'FINEWINE_RENDER_SCALE=73%', 'FINEWINE_GAME_MODE=off',
                     'FINEWINE_GRAPHICS=dxmt', 'FINEWINE_GRAPHICS=dxvk', '--', 'FINEWINE_SYNC=on']
            settings = dict(data['settings'], syncMode='msync', debugChannels='-all,+pid,trace+fexsync')
            saved = dict(data, programs=[dict(entry, arguments=words)], steamAppID='42', settings=settings)
            meta.write_text(json.dumps(saved))
            original_request = json.dumps(dict(arguments=words, isCommand=False, environment=[], steamLaunchOptions='42'))
            policy.write_text(original_request)
            for tag, installed in [('options', True), ('options-stale', False)]:
                if installed:
                    manifest.write_text('"AppState" { "appid" "42" "StateFlags" "4" "installdir" "Sample" }')
                else:
                    manifest.unlink()
                smoke.start(tag, 'launch', 'A', '--path', path, '--launch-policy', policy)
                out = smoke.finish(tag)
                result = re.search(rb'options: PASS pid=([0-9a-f]+) linked=(0|1)', out)
                smoke.require(tag, result and int(result[2]) == installed, 'wrong option handling or rewritten argv')
                err = smoke.log(tag, 'stderr').read_bytes()
                backend = b'server' if installed else b'ntsync'
                processes = re.findall(rb'(?m)^([0-9a-f]+):[0-9a-f]+:trace:fexsync:server_init_process_done backend=(ntsync|server)', err)
                smoke.require(tag, any((int(pid, 16), mode) == (int(result[1], 16), backend) for pid, mode in processes),
                              'wrong synchronization backend for installed child')
                scale = 73 if installed else 100
                smoke.require(tag, f' render={scale}\n'.encode() in err, 'wrong render scale in supervisor')
                smoke.require(tag, json.loads(meta.read_bytes()) == saved, 'temporary options persisted')
                print(f'[{tag}] guest argv PASS, backend={backend.decode()}, render={scale}', flush=True)
    finally:
        meta.write_bytes(original)


def installed_fixes(smoke, guest, exe, meta, data):
    """Use an installed test EXE, not a commercial game or a request with a supplied ID."""
    game = guest / 'drive_c/Games/Probe'
    dest = game / 'Bin/Win64/Probe.exe'
    dest.parent.mkdir(parents=True)
    shutil.copyfile(exe, dest)
    marker = game / 'steam_appid.txt'
    baseline = None
    # Table fixture 11440 has a processor limit of four. The effective CPU
    # count can be lower on a small host, so compare to the uncapped run.
    cases = [('no-marker', {}, None), ('known', {}, 4),
             ('disabled', dict(gameFixChanges=dict(off=['processorLimit'])), None),
             ('replace', dict(gameFixChanges=dict(processorLimit=2)), 2),
             ('master-off', dict(gameFixes=False, gameFixChanges=dict(processorLimit=2)), None)]
    for tag, settings, cap in cases:
        if tag == 'known':
            marker.write_text('11440\n')
        data['settings'] = settings
        before = json.dumps(data).encode()
        meta.write_bytes(before)
        smoke.start(tag, 'launch', 'A', '--path', r'C:\Games\Probe\Bin\Win64\Probe.exe', args=['topology'])
        out = smoke.finish(tag)
        match = re.fullmatch(rb'topology: ([1-9]\d*)', out.strip())
        smoke.require(tag, match and meta.read_bytes() == before, 'missing topology or modified prefix metadata')
        actual = int(match[1])
        if baseline is None:
            baseline = actual
        expected = min(baseline, cap) if cap else baseline
        smoke.require(tag, actual == expected, f'expected {expected} CPUs, got {actual}')
        print(f'[{tag}] observed {actual} processors', flush=True)


def dualstack(smoke, home):
    """No remote traffic. Ask the shared Wine socket implementation for TTL and multicast options."""
    exe = home / 'dualstack.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', HERE / 'dualstack-sockopt.c', '-o', exe,
                    '-lws2_32'], env=smoke.env, check=True)
    meta = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(meta.read_bytes())
    name = 'FINEWINE_DUALSTACK_IPV4_OPTIONS'
    for tag, prefix, program in [('socket-default', None, None), ('socket-disabled', False, None),
                                 ('socket-program', False, True), ('socket-program-off', True, False),
                                 ('socket-rollback', None, None)]:
        rows = [] if prefix is None else [dict(id=str(uuid.uuid4()), name=name, value=str(int(prefix)))]
        data['settings'] = dict(environment=rows)
        meta.write_text(json.dumps(data))
        disabled = (program if program is not None else prefix) is False
        record = dict(isCommand=False, arguments=['off'] if disabled else [],
                      environment=[] if program is None else [dict(name=name, value=str(int(program)))])
        policy = home / 'tmp' / f'finewine-fex-launch-{uuid.uuid4()}.json'
        policy.write_text(json.dumps(record))
        policy.chmod(0o600)
        smoke.start(tag, 'run-file', 'A', '--file', exe, '--launch-policy', policy)
        out = smoke.finish(tag)
        expected = b'dualstack-sockopt: ok (switched off)' if disabled else b'dualstack-sockopt: ok'
        smoke.require(tag, expected in out.splitlines(), 'wrong dual-stack socket option handling')
        print(expected.decode(), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', type=Path, required=True)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if work.is_relative_to(root):
        parser.error('choose a new directory outside the runner')
    work.mkdir(mode=0o700, exist_ok=False)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        try:
            exercise(smoke, home)
        finally:
            if not smoke.cleanup():
                raise RuntimeError('test prefix did not stop')
    print('fex-x64-settings: PASS')


if __name__ == '__main__':
    main()
