#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Verify the packaged FEX Unreal policy at Windows process startup, without an installed game.

python3 -IB tests/runtime/fex-x64-unreal.py PACKAGED_RUNNER --work NEW_DIRECTORY
Only logs and runner results survive. Smoke creates a private HOME, UUID and C: drive.
"""

import argparse
import json
import os
from pathlib import Path, PureWindowsPath
import runpy
import signal
import stat
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
GAMES = PureWindowsPath(r'C:\FineWine UE Smoke')
PLAIN = GAMES / 'Ordinary.exe'
LAUNCHER = GAMES / 'FEXUnreal.exe'
SHIPPING = GAMES / 'FEXUnreal/Binaries/Win64/FEXUnreal-Win64-Shipping.exe'
PORTABLE = GAMES / 'Portable.exe'
PORTABLE_SHIPPING = GAMES / 'Portable/Binaries/Win64/Portable-Win64-Shipping.exe'
VIDEO = 'FINEWINE_UNREAL_ENGINE_VIDEOS'


def performance_cores(env):
    # Mirror the hardware queries of HostMachine.performanceCores, not the guest CPU limit.
    for key in ('hw.perflevel0.physicalcpu', 'hw.physicalcpu'):
        result = subprocess.run(['/usr/sbin/sysctl', '-n', key], env=env, capture_output=True, timeout=5)
        if result.returncode == 0 and int(result.stdout) > 0:
            return int(result.stdout)
    raise RuntimeError('cannot determine the Mac performance core count')


def directory(base, relative, *, create=False):
    path = base
    for part in Path(relative).parts:
        if part in ('', '.', '..') or '/' in part:
            raise ValueError('unexpected fixture path')
        path = path / part
        if create and not os.path.lexists(path):
            path.mkdir(mode=0o700)
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise RuntimeError('unsafe test directory')
    return path


def regular(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
            or path.resolve(strict=True) != path):
        raise RuntimeError('expected an unshared file in the disposable prefix')
    return info


def exercise(smoke, home):
    hello = smoke.query('hello')
    required = {'fex.darwin.v1', 'fex.launch-policy.v1', 'fex.unreal-settings.v1', 'fex.unreal-videos.v1'}
    smoke.require('hello', hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME']
                  and required.issubset(hello.get('features', [])), 'runner lacks the Unreal settings or video contract')
    meta = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(meta.read_bytes())
    identifier = str(uuid.UUID(data['id']))
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / identifier
    if (smoke.prefixes['A'] != home / 'A' or smoke.env['HOME'] != str(home) or smoke.env['TMPDIR'] != str(home / 'tmp')
            or identifier != data['id'] or os.path.lexists(state)):
        raise RuntimeError('expected a fresh Smoke UUID and private HOME')

    # Compile outside the prefix. Only cmd.exe is used for bootstrap; all checks
    # below must exercise launch --path, including the program-name detector.
    fixture = home / 'observer.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-s',
                    HERE / 'fex-x64-unreal.c', '-o', fixture], env=smoke.env, cwd=home, check=True, timeout=60)
    cores = performance_cores(smoke.env)
    smoke.start('boot', 'launch', 'A', '--path', SMOKE['CMD'], args=('/d', '/c', 'exit', '0'))
    smoke.finish('boot')
    directory(home, state.relative_to(home))
    owner = state / 'runner.owner'
    regular(owner)
    smoke.require('boot', owner.read_bytes() == os.fsencode(smoke.prefixes['A']), 'unexpected test state owner')
    drive = directory(state, 'home/prefix/drive_c')
    local = directory(drive, 'users/user/AppData/Local', create=True)
    (drive / GAMES.name).mkdir(mode=0o700, exist_ok=False)
    for exe in (PLAIN, LAUNCHER, SHIPPING, PORTABLE, PORTABLE_SHIPPING):
        folder = directory(drive, Path(*exe.parent.parts[1:]), create=True)
        with (folder / exe.name).open('xb') as output:
            output.write(fixture.read_bytes())  # No symlinks or hard links to host programs.
    for project in ('FEXUnreal', 'MGSDelta', 'Ordinary', 'Portable'):
        if os.path.lexists(local / project):
            raise RuntimeError('test project already exists')

    def launch(tag, exe, project, windows, no_editor, *, tune=False, skip=False, videos=False,
               fixes=True, disable_known=False, command=False, linked=None):
        # Neither an ambient value nor a raw prefix variable may opt in or out.
        smoke.env[VIDEO] = '0' if videos else '1'
        data['settings'] = dict(tuneShaderCompilation=tune, skipUnrealShaderSetup=skip, unrealEngineVideos=videos,
                                gameFixes=fixes, gameFixChanges=dict(off=['unrealEngine'] if disable_known else []),
                                environment=[dict(id=str(uuid.uuid4()), name=VIDEO, value=smoke.env[VIDEO])])
        regular(meta)
        meta.write_text(json.dumps(data), encoding='utf-8')
        options = ['--path', str(exe), '--cwd', str(exe.parent)]
        if command or linked:
            policy = home / 'tmp' / f'finewine-fex-launch-{uuid.uuid4()}.json'
            with policy.open('x', encoding='utf-8') as stream:
                record = dict(isCommand=command, arguments=[project], environment=[])
                if linked:
                    record['unrealGamePath'] = str(linked)
                json.dump(record, stream)
            options += ['--launch-policy', policy]
        smoke.start(tag, 'launch', 'A', *options, args=() if command or linked else (project,))
        lines = [line for line in smoke.finish(tag).splitlines() if line.startswith(b'unreal: ')]
        expected = [f'unreal: videos={int(videos)}', f'unreal: Windows {windows}',
                    f'unreal: WindowsNoEditor {no_editor}', 'unreal: PASS']
        smoke.require(tag, lines == [line.encode('ascii') for line in expected],
                      f'wrong startup settings: expected {expected!r}, got {lines!r}')

    # Record order in the observer: threads, skip, eviction, unrelated user key.
    launch('ordinary', PLAIN, 'Ordinary', 'absent', 'absent', videos=True, tune=True, skip=True)
    shader = f'{cores} 0 - -'
    launch('shipping', SHIPPING, 'FEXUnreal', shader, shader, tune=True, skip=True, fixes=False)
    config = directory(local, 'FEXUnreal/Saved/Config')
    files = [directory(config, platform) / 'Engine.ini' for platform in ('Windows', 'WindowsNoEditor')]

    def stamp():
        return [(info.st_ino, info.st_mtime_ns) for info in map(regular, files)]

    before = stamp()
    launch('unchanged', SHIPPING, 'FEXUnreal', shader, shader, tune=True, skip=True, fixes=False)
    smoke.require('unchanged', stamp() == before, 'identical policy replaced Engine.ini')
    launch('command', SHIPPING, 'FEXUnreal', shader, shader, command=True, videos=True)
    smoke.require('command', stamp() == before, 'a command unexpectedly applied game settings')

    # The launcher beside the project's Binaries tree must find the same files.
    # Revert only FineWine's values. Leave a player change and an unrelated key intact.
    player = b'[SystemSettings]\r\nr.ShaderPipelineCache.Enabled=1\r\nr.FixtureKeep=37\r\n'
    files[0].write_bytes(player)
    launch('rollback', LAUNCHER, 'FEXUnreal', '- 1 - 37', '- - - -')
    regular(files[0])
    smoke.require('rollback', files[0].read_bytes() == player, 'player settings or CRLF changed')

    # The observer argument tells the fixture what to read, never the runner what to edit.
    # A different executable in the same directory cannot nominate this package.
    portable = directory(drive, f'{GAMES.name}/Portable/Saved/Config', create=True)
    target = directory(portable, 'WindowsNoEditor', create=True) / 'Engine.ini'
    original = b'[SystemSettings]\r\nr.FixtureKeep=51\r\n'
    with target.open('xb') as ini:
        ini.write(original)
    before = regular(target)
    launch('no-child-guess', PLAIN, 'Portable', 'absent', '- - - 51', tune=True, skip=True)
    after = regular(target)
    smoke.require('no-child-guess', (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns),
                  'unrelated launcher replaced a local Engine.ini')
    if 'fex.unreal-launcher.v1' in hello['features']:
        # Keep launching Ordinary.exe. It reads a different packaged game's
        # existing INI only when the private request matches the saved link.
        data['programs'] = [dict(id=str(uuid.uuid4()), name='Store', windowsPath=str(PLAIN),
                                 arguments=['Portable'], unrealGamePath=str(PORTABLE_SHIPPING))]
        launch('link-stale', PLAIN, 'Portable', 'absent', '- - - 51', tune=True, linked=SHIPPING)
        launch('link-command', PLAIN, 'Portable', 'absent', '- - - 51', tune=True, command=True, linked=PORTABLE_SHIPPING)
        launch('link-store', PLAIN, 'Portable', 'absent', f'{cores} - - 51', tune=True, linked=PORTABLE_SHIPPING)
        launch('link-reset', PLAIN, 'Portable', 'absent', '- - - 51', linked=PORTABLE_SHIPPING)
        smoke.require('link-reset', target.read_bytes() == original, 'linked package did not restore the player values')
        data.pop('programs')
    launch('local-default', PORTABLE_SHIPPING, 'Portable', 'absent', f'{cores} - - 51', tune=True)
    launch('local-skip', PORTABLE, 'Portable', 'absent', '- 0 - 51', skip=True, fixes=False)
    launch('local-undo', PORTABLE_SHIPPING, 'Portable', 'absent', '- - - 51')
    regular(target)
    smoke.require('local-undo', target.read_bytes() == original and not os.path.lexists(portable / 'Windows')
                  and not os.path.lexists(local / 'Portable'), 'wrong config root, extra platform or lossy undo')
    # Even a zero identical to our skip value may have come from the game or the player.
    target.unlink()
    preserved = original + b'r.ShaderPipelineCache.Enabled=0\r\nr.pso.PrecompileThreadPoolSize=31\r\n'
    with target.open('xb') as ini:
        ini.write(preserved)
    before = regular(target)
    launch('local-player', PORTABLE, 'Portable', 'absent', '31 0 - 51', tune=True)
    after = regular(target)
    smoke.require('local-player', target.read_bytes() == preserved and before.st_ino == after.st_ino,
                  'default policy replaced player settings')

    # Bundled app ID beats filename detection. Only the pre-existing UE4 folder is used.
    known = directory(local, 'MGSDelta/Saved/Config/WindowsNoEditor', create=True) / 'Engine.ini'
    with known.open('xb') as ini:
        ini.write(b'[SystemSettings]\r\nr.FixtureKeep=45\r\n')
    data['steamAppID'] = '2417610'
    launch('known', LAUNCHER, 'MGSDelta', 'absent', '- - 0 45')
    launch('known-off', LAUNCHER, 'MGSDelta', 'absent', '- - - 45', disable_known=True)

    # A redirected target must fail before the observer starts. Even the canary
    # lives inside this test's disposable HOME, never a real prefix or user file.
    canary = home / 'canary.ini'
    canary.write_bytes(player)
    regular(known)
    known.unlink()
    known.symlink_to(canary)
    data['settings']['gameFixChanges'] = {}
    regular(meta)
    meta.write_text(json.dumps(data), encoding='utf-8')
    smoke.start('redirect', 'launch', 'A', '--path', str(LAUNCHER), args=('MGSDelta',))
    output = smoke.wait('redirect', SMOKE['RUN_TIMEOUT'], 126)
    result = json.loads(smoke.log('redirect', 'result.json').read_bytes())
    smoke.require('redirect', not output and result.get('status') == 'failed' and result.get('failure') == 'refused'
                  and 'Unreal Engine' in result.get('reason', '') and known.is_symlink() and canary.read_bytes() == player,
                  'redirected Engine.ini was not safely refused')
    known.unlink()
    smoke.require('A-running', smoke.query('running', 'A').get('running') == [], 'runner still active after tree wait')


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('root', type=Path, help='trusted packaged Darwin FEX runner directory')
    parser.add_argument('--work', type=Path, required=True, help='new directory outside the runtime for logs')
    args = parser.parse_args()
    root = args.root.resolve(strict=True)
    if not (root / 'runner.py').is_file() or args.work.resolve().is_relative_to(root):
        parser.error('expected a packaged runtime and separate new work directory')
    os.umask(0o077)
    args.work.mkdir(mode=0o700, exist_ok=False)
    work = args.work.resolve(strict=True)
    print(f'Logs: {work}', flush=True)
    with tempfile.TemporaryDirectory(dir=work, prefix='home-') as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.default_int_handler)
        try:
            exercise(smoke, home)
        finally:
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(sig, signal.SIG_IGN)
            if not smoke.cleanup():
                raise RuntimeError('test prefix did not stop')
    print('fex-x64-unreal: PASS')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-unreal: FAIL: {error}')
