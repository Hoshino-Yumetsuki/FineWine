#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check DXMT → WineD3D → DXMT with one disposable x64 prefix and real windows.

python3 -IB tests/runtime/fex-x64-mesa.py ROOT --work NEW_DIRECTORY
ROOT is the packaged runner. Keep the probe logs, not the guest HOME.
"""

import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
FEATURE = 'fex.mesa-graphics.v1'


def exercise(smoke, home):
    features = smoke.query('hello')['features']
    if FEATURE not in features:
        raise RuntimeError(f'no {FEATURE} receipt')
    exe = home / 'mesa.exe'
    subprocess.run(['x86_64-w64-mingw32-gcc', '-O1', '-Wall', '-Wextra', '-Werror', '-s',
                    Path(__file__).with_suffix('.c').resolve(), '-o', exe, '-ld3d9', '-luser32', '-lgdi32'],
                   env=smoke.env, check=True)
    # An ordinary launch, not the keyed DXMT diagnostic, must honour the selector.
    d3d11 = smoke.runner.parent / 'probes/fex-x64-d3d.exe'
    metadata = smoke.prefixes['A'] / 'finewine.json'
    data = json.loads(metadata.read_bytes())
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / data['id']
    cache = state / 'home/.cache/mesa'
    smoke.env.update(FINEWINE_FEX_MESA_GIB='5', FINEWINE_FEX_SOFTWARE_GL='1', MESA_SHADER_CACHE_DIR='/outside')

    def run(tag, program, software=False, manual=False, unlimited=False, override=None):
        settings = dict(graphicsBackend='wined3d' if software else 'dxmt', automaticDPI=False, dpi=96,
                        useGlobalMesaShaderLimit=not manual, mesaShaderLimit=dict(input='3', unlimited=unlimited))
        if tag == 'split9':
            settings.update(useDefaultD3D9=False, direct3D9Backend='wined3d')
        if override:
            settings['environment'] = [dict(id=str(uuid.uuid4()), name='MESA_SHADER_CACHE_MAX_SIZE', value=override)]
        if software or program == exe:
            settings['debugChannels'] = '-all,trace+loaddll,trace+wgl'
        body = json.dumps(dict(data, settings=settings)).encode()
        metadata.write_bytes(body)
        smoke.start(tag, 'run-file', 'A', '--file', program)
        out = smoke.finish(tag).splitlines()
        err = smoke.log(tag, 'stderr').read_bytes()
        smoke.require(tag, metadata.read_bytes() == body, 'changed the prefix settings')
        smoke.check_graphics(tag)
        if program == d3d11:
            smoke.require(tag, b'fex-x64-d3d: PASS' in out, 'D3D11 shader/readback failed')
        else:
            smoke.require(tag, b'fex-x64-mesa: D3D9 PASS' in out, 'D3D9 client-pixel verification failed')
            limit = override or ('8589934591G' if unlimited else '3G' if manual else '5G')
            smoke.require(tag, f'Mesa limit: {limit}'.encode() in out, f'expected a {limit} Mesa limit')
        if software or program == exe:
            smoke.require(tag, b'llvmpipe' in err and b'wined3d.dll' in err.lower()
                          and b'neptune: guest swapchain: created' not in err,
                          'missing Mesa device, WineD3D client, or unexpected Neptune swap chain')
            # The D3D11 probe paints a GDI fallback before creating its swap chain.
            # Do not mistake that single frame for a functioning presentation path.
            if program == d3d11:
                frames = re.findall(rb'wsd: window \d+ \[[^]]+\]: .*?\bpresented=(\d+)\b', err)
                smoke.require(tag, any(int(n) >= 2 for n in frames), 'only the pre-D3D GDI paint was observed')
            smoke.require(tag, cache.resolve(strict=True) == cache and any(
                p.is_file() and not p.is_symlink() and p.stat().st_size for p in cache.rglob('*')),
                'no data in the private guest Mesa shader cache')
        else:
            smoke.require(tag, b'neptune: guest swapchain: created' in err,
                          'expected a native Neptune swap chain')
        print(f'[{tag}] PASS', flush=True)

    run('default', d3d11)
    smoke.require('default', not cache.exists(), 'default DXMT unexpectedly initialised Mesa')
    run('software9', exe, software=True, manual=True)
    run('unlimited9', exe, software=True, manual=True, unlimited=True)
    run('global9', exe, software=True)
    run('software11', d3d11, software=True)
    if 'fex.guest-options.v1' in features:
        run('override9', exe, software=True, override='512M')
    if 'fex.d3d9-split.v1' in features:
        run('split9', exe, manual=True)
    run('restore', d3d11)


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
    print('fex-x64-mesa: PASS')


if __name__ == '__main__':
    os.umask(0o077)
    main()
