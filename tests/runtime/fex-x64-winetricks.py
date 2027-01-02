#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline HKCU and consumer probe. python3 -IB fex-x64-winetricks.py ROOT --work NEW_DIRECTORY"""
import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
REG = r'C:\windows\system32\reg.exe'
DESKTOP = r'HKCU\Control Panel\Desktop'
THEME = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
DIRECT3D = r'HKCU\Software\Wine\Direct3D'


def exercise(smoke, home):
    required = {'fex.winetricks-settings.v1', 'fex.mesa-graphics.v1', 'fex.appearance.v1', 'fex.native-controls.v1'}
    missing = required.difference(smoke.query('hello')['features'])
    if missing:
        raise RuntimeError(f'missing receipts: {sorted(missing)}')
    prefs, shader = home / 'prefs.exe', home / 'shader.exe'
    for source, exe, libs in [('fex-x64-winetricks.c', prefs, ['-luser32', '-lgdi32']),
                              ('d3d11-input-layout.c', shader, ['-ld3d11', '-ld3dcompiler_47'])]:
        subprocess.run(['x86_64-w64-mingw32-gcc', '-O1', '-Wall', '-Wextra', '-Werror', '-s',
                        HERE / source, '-o', exe, *libs], env=smoke.env, check=True)
    meta = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(meta.read_bytes())
    hive = home / 'Library/Application Support/FineWine-FEX-Darwin' / data['id'] / 'home/prefix/user.reg'
    data['settings'] = dict(graphicsBackend='wined3d', automaticDPI=False, dpi=96,
                            debugChannels='-all,err+winediag')
    saved = json.dumps(data).encode()
    meta.write_bytes(saved)

    def edit(tag, key, name, value):
        if value is None:
            args = ('delete', key, '/v', name, '/f')
        else:
            kind = 'REG_DWORD' if isinstance(value, int) else 'REG_SZ'
            args = ('add', key, '/v', name, '/t', kind, '/d', str(value), '/f')
        smoke.start(tag, 'launch', 'A', '--path', REG, args=args)
        smoke.finish(tag)
        header = '[' + key[5:].replace('\\', '\\\\') + ']'
        section = hive.read_bytes().decode().split(header, 1)
        lines = section[1].split('\n[', 1)[0].splitlines() if len(section) == 2 else []
        rows = [line for line in lines if line.startswith(f'"{name}"=')]
        field = f'dword:{value:08x}' if isinstance(value, int) else f'"{value}"'
        expected = [] if value is None else [f'"{name}"={field}']
        smoke.require(tag, rows == expected, f'user.reg: {rows!r} != {expected!r}')

    ink = {}
    for mode, light, gamma in [('dark', 0, 1800), ('light', 1, 1000), ('reset', None, 0)]:
        edit(mode + '-apps', THEME, 'AppsUseLightTheme', light)
        edit(mode + '-system', THEME, 'SystemUsesLightTheme', light)
        edit(mode + '-gamma', DESKTOP, 'FontSmoothingGamma', gamma)
        if mode == 'dark':
            edit('glsl-on', DIRECT3D, 'shader_backend', 'glsl')
        elif mode == 'reset':
            edit('glsl-off', DIRECT3D, 'shader_backend', None)
        smoke.start(mode, 'run-file', 'A', '--file', prefs)
        answer = smoke.finish(mode).strip()
        dark = int(light == 0)
        expected = f'Winetricks: apps-dark={dark} system-dark={dark} font-gamma={gamma}'.encode()
        smoke.require(mode, expected in answer.splitlines(), f'expected {expected!r}, got {answer!r}')
        print(answer.decode(), flush=True)
        ink[gamma] = int(answer.split(b'ClearType ink: ')[1].splitlines()[0])
        if mode == 'dark':
            # One offscreen 2x1 draw, no swap chain or window. Require successful pixel readback
            # AND the selected shader path, not merely a registry write or successful device creation.
            smoke.start('glsl', 'run-file', 'A', '--file', shader, args=('ordered',))
            out = smoke.finish('glsl')
            err = smoke.log('glsl', 'stderr').read_bytes()
            message = b'Using the GLSL shader backend.'
            smoke.require('glsl', b'd3d11-input-layout: ok' in out and message in err, 'missing draw or WineD3D selection')
    smoke.require('reset', 0 < ink[1800] < ink[0] < ink[1000], f'wrong ClearType contrast: {ink}')
    smoke.require('reset', meta.read_bytes() == saved and not (meta.parent / 'drive_c').exists(), 'changed metadata')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', type=Path, required=True)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if work.is_relative_to(root) or not (root / 'runner.py').is_file():
        parser.error('expected a packaged runner and a new directory outside it')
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
    print('fex-x64-winetricks: PASS')


if __name__ == '__main__':
    os.umask(0o077)
    main()
