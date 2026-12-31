#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Opt-in, headless Metal check of a locally built dxmt-native. No Wine, prefix or WSD.

python3 -IB tests/dxmt/run-fex-shader-activity.py OUT/dxmt-native [--d3d12]
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import sqlite3
import struct
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
DXMT = runpy.run_path(str(ROOT / 'scripts/fex-x64/build-dxmt-native.py'))
COUNTERS = struct.Struct('<II5Q')

# Keep Apple's BOOL separate from the DirectX headers. Read the actual adapter's
# Metal property, not a default device in a second process or just an env var.
HOST = r'''
#import <Metal/Metal.h>
#include <assert.h>
extern int probe(const char *, const char *);
void checkDevice(uint64_t handle) {
    id<MTLDevice> dev = (id<MTLDevice>)handle;
    const char *setting = getenv("FW_DXMT_MAX_CONCURRENT_COMPILATION");
    assert(dev && [dev supportsFamily:MTLGPUFamilyApple7]);
    assert(dev.shouldMaximizeConcurrentCompilation == (setting && !strcmp(setting, "1")));
    printf("%s: maximize=%d tasks=%lu\n", dev.name.UTF8String, dev.shouldMaximizeConcurrentCompilation,
           (unsigned long)dev.maximumConcurrentCompilationTaskCount);
}
int main(int argc, char **argv) {
    @autoreleasepool { return probe(argv[1], argv[2]); }
}
'''


def compile_probe(work, image, d3d12):
    src, lab = work / 'src', DXMT['LOCAL']
    exports = DXMT['sources'](src, lab / 'source', lab / 'native/include/native/directx',
                              lab.parent / 'pe-lab/llvm-mingw' if d3d12 else None)
    DXMT['verify'](image, exports)
    # Reuse the checked-in DXBC from the ExecuteIndirect readback test.
    fixture = (HERE.parent / 'runtime/d3d12-execute-indirect.c').read_text()
    shaders = re.findall(r'static const DWORD (?:cs_or_add|vs_passthrough|ps_root_color)\[\] =.*?\n};', fixture, re.S)
    (work / 'dxbc.h').write_text('\n'.join(shaders) + '\n')
    subprocess.run(['/usr/bin/clang', '-x', 'objective-c', '-c', '-', '-o', 'host.o'],
                   cwd=work, check=True, input=HOST, text=True)
    includes = ('include', 'include/native/windows', 'include/native/directx', 'src/dxgi', 'src/util', 'src/winemetal')
    subprocess.run(['/usr/bin/clang++', '-std=c++20', '-DDXMT_NATIVE', *(['-DTEST_D3D12'] if d3d12 else []),
                    *(f'-I{src / p}' for p in includes), '-I.', f'-I{HERE.parent / "runtime"}',
                    HERE / 'fex-shader-activity.cpp', 'host.o', '-framework', 'Foundation', '-framework', 'Metal',
                    '-o', 'probe'], cwd=work, check=True)


def check(work, image, mode, name, expected, tune=None, **options):
    record = work / name
    with record.open('xb') as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(COUNTERS.pack(1, COUNTERS.size, 0, 0, 0, 0, 0))
    env = dict(HOME=str(work), TMPDIR=str(work), PATH='/usr/bin:/bin', DXMT_SHADER_CACHE_PATH=str(work / 'cache'),
               FINEWINE_SHADER_ACTIVITY=str(record), DXMT_LOG_LEVEL='error')
    if tune is not None:
        env['FW_DXMT_MAX_CONCURRENT_COMPILATION'] = tune
    env.update(options)
    subprocess.run([work / 'probe', image, mode], cwd=work, env=env, timeout=45, check=True)
    counts = COUNTERS.unpack(record.read_bytes())
    print(name, counts[2:], flush=True)
    if counts != (1, COUNTERS.size, *expected):
        raise RuntimeError(f'{name}: expected {expected}, got {counts}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('image', type=Path)
    parser.add_argument('--d3d12', action='store_true')
    args = parser.parse_args()
    image = args.image.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='dxmt-shaders-') as tmp:
        work = Path(tmp).resolve()
        compile_probe(work, image, args.d3d12)
        check(work, image, '11', 'cold', (1, 1, 2, 2, 1), '1')
        check(work, image, '11', 'warm', (0, 0, 2, 2, 1))
        check(work, image, '11', 'bypass', (1, 1, 2, 2, 1), '10', DXMT_SHADER_CACHE='0')
        check(work, image, '11', 'no-ipc', (0, 0, 0, 0, 0), '1', FINEWINE_SHADER_ACTIVITY='', DXMT_SHADER_CACHE='0')
        # A valid metallib under the wrong key produces a SQLite hit but not
        # the requested function. DXMT must recompile and repair that variant.
        check(work, image, '11', 'variant', (1, 1, 2, 2, 1), DXMT_CONFIG='d3d11.defuseFma=True')
        database, = (work / 'cache').glob('shaders_*.db')
        db = sqlite3.connect(database)
        try:
            first, second = db.execute('SELECT key, value FROM cache_3202 ORDER BY rowid')
            db.execute('UPDATE cache_3202 SET value = ? WHERE key = ?', (second[1], first[0]))
            db.commit()
        finally:
            db.close()
        check(work, image, '11', 'rejected-hit', (1, 1, 2, 2, 1))
        check(work, image, '11', 'repaired', (0, 0, 2, 2, 1))
        check(work, image, 'draw', 'draw-cold', (2, 2, 2, 2, 1), '1')
        check(work, image, 'draw', 'draw-warm', (0, 0, 2, 2, 1))
        if args.d3d12:
            check(work, image, '12', 'dxil', (3, 3, 2, 2, 0), '1')
            check(work, image, '12', 'repeat-dxil', (3, 3, 2, 2, 0), '0')


if __name__ == '__main__':
    main()
