#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Opt-in, headless Metal check of a locally built dxmt-native. No Wine, prefix or WSD.

python3 -IB tests/dxmt/run-fex-shader-activity.py OUT/dxmt-native [--archive] [--d3d12 [--benchmark-against PRE_0008_IMAGE]]
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import sqlite3
import statistics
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
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>

// Inspect only the probe's own threads after the GPU result is known, while
// the queues are still alive. Ignore Metal and system-managed worker pools.
void checkWorkers(int d3d12) {
    if (!getenv("CHECK_WORKER_QOS")) return;
    thread_act_array_t threads;
    mach_msg_type_number_t count;
    unsigned encode = 0, finish = 0, pipeline = 0, fence = 0;
    assert(task_threads(mach_task_self(), &threads, &count) == KERN_SUCCESS);
    for (unsigned i = 0; i < count; i++) {
        pthread_t thread = pthread_from_mach_thread_np(threads[i]);
        char name[64] = {};
        if (thread && !pthread_getname_np(thread, name, sizeof(name))) {
            unsigned *role = !strncmp(name, "dxmt-encode-", 12) ? &encode :
                             !strncmp(name, "dxmt-finish-", 12) ? &finish :
                             !strncmp(name, "dxmt-cmdbuf-", 12) ? &fence :
                             !strcmp(name, "dxmt-pipeline") ? &pipeline : NULL;
            if (role) {
                qos_class_t qos;
                int relative;
                assert(!pthread_get_qos_class_np(thread, &qos, &relative));
                printf("%s: qos=%u relative=%d\n", name, (unsigned)qos, relative);
                assert(qos == (role == &pipeline ? QOS_CLASS_USER_INITIATED : QOS_CLASS_USER_INTERACTIVE));
                ++*role;
            }
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(*threads));
    assert(d3d12 ? fence > 0 : (encode && finish && pipeline));
}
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
    return exports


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
    output = subprocess.check_output([work / 'probe', image, mode], cwd=work, env=env, timeout=45, text=True)
    counts = COUNTERS.unpack(record.read_bytes())
    print(name, counts[2:], output.strip().replace('\n', ' '), flush=True)
    if counts != (1, COUNTERS.size, *expected):
        raise RuntimeError(f'{name}: expected {expected}, got {counts}')
    if mode.startswith('12'):
        return float(re.search(r'pipeline-us=([0-9.]+)', output).group(1))


def check12(work, image):
    # Every call is a fresh process. A translated function is not a cached PSO.
    def run(mode, name, n, **options):
        check(work, image, mode, name, (n, n, 2, 2, 0), **options)

    run('12', 'dxil', 3, tune='1')
    run('12', 'repeat-dxil', 0, tune='0')
    run('12', 'disabled', 3, DXMT_SHADER_CACHE='0')
    disabled = work / 'disabled-cache'
    run('12', 'disabled-cold', 3, DXMT_SHADER_CACHE='0', DXMT_SHADER_CACHE_PATH=str(disabled))
    if any(disabled.glob('shaders_*.db')):
        raise RuntimeError('disabled D3D12 cache opened a shader database')
    run('12', 'other-directory', 3, DXMT_SHADER_CACHE_PATH=str(work / 'other-cache'))
    run('12', 'other-directory-warm', 0, DXMT_SHADER_CACHE_PATH=str(work / 'other-cache'))
    # Same CS and VS entry names, different bytecode or resolved inputs. The
    # first layout uses POSITION at offset 0, the second at 16 (off screen).
    for variant in ('root', 'cs', 'shader', 'mask', 'format', 'layout', 'layout-offset'):
        mode = '12-' + variant
        run(mode, mode, 3 if variant == 'root' else 1)
        run(mode, mode + '-warm', 0)
    run('12', 'original', 0)

    # Deliberately swap in a valid CS for a different root. Checking only the
    # generic name cs_main would silently use the wrong binding offsets.
    db = sqlite3.connect(work / 'cache/shaders_310.db')
    try:
        rows = db.execute('SELECT key, value FROM cache_3202 ORDER BY rowid').fetchall()
        if len(rows) != 12 or not all(len(k) == 24 and k[:4] == b'D12\1' for k, _ in rows):
            raise RuntimeError('unexpected native D3D12 cache keys')
        first, second, _ = [(k, v) for k, v in rows if b'cs_main' in v]
        if first[1][:-20] == second[1][:-20]:
            raise RuntimeError('swapping root slots did not change the compute shader')
        db.execute('UPDATE cache_3202 SET value = ? WHERE key = ?', (second[1], first[0]))
        db.commit()
    finally:
        db.close()
    run('12', 'rejected-cs', 1)
    run('12', 'repaired-cs', 0)
    db = sqlite3.connect(work / 'cache/shaders_310.db')
    try:
        db.execute('UPDATE cache_3202 SET value = ? WHERE key = ?', (b'truncated', first[0]))
        db.commit()
    finally:
        db.close()
    run('12', 'truncated-cs', 1)
    run('12', 'restored-cs', 0)
    # DXMT's Metal 3.1 D3D11 cache uses the same SQLite table, but 40-byte keys.
    check(work, image, '11', 'same-table-11', (1, 1, 2, 2, 1), DXMT_CONFIG='dxmt.shaderMetalVersion=310')
    check(work, image, '11', 'same-table-11-warm', (0, 0, 2, 2, 1), DXMT_CONFIG='dxmt.shaderMetalVersion=310')
    run('12', 'same-table-12', 0)
    db = sqlite3.connect(work / 'cache/shaders_310.db')
    try:
        sizes = dict(db.execute('SELECT length(key),count(*) FROM cache_3202 GROUP BY length(key)'))
        if sizes != {24: 12, 40: 1}:
            raise RuntimeError(f'D3D11/12 namespace mismatch: {sizes}')
    finally:
        db.close()


def check_archive(work, image, mode):
    # Use a fresh process and translation-cache directory for each pass. Only
    # the archive survives. Neither the shader DB nor the D3D11 in-memory PSO
    # counter can prove a hit on Metal's FailOnBinaryArchiveMiss lookup.
    root = work / ('archive-' + mode)
    root.mkdir()
    chunks = root / 'pipelines'
    previous = {}
    for phase, mib in [('cold', 1024), ('warm', 0), ('off', None)]:
        env = dict(HOME=str(root), TMPDIR=str(root), PATH='/usr/bin:/bin', DXMT_LOG_LEVEL='error',
                   DXMT_SHADER_CACHE_PATH=str(root / phase), FW_DXMT_PIPELINE_ARCHIVE_LOG='1')
        if mib is not None:
            env.update(FW_DXMT_PIPELINE_ARCHIVE_DIR=str(chunks), FW_DXMT_PIPELINE_ARCHIVE_MAX_MB=str(mib))
        result = subprocess.run([work / 'probe', image, mode], cwd=root, env=env, timeout=45,
                                stderr=subprocess.PIPE, text=True)
        if result.returncode:
            raise RuntimeError(f'{mode} {phase} failed ({result.returncode}): {result.stderr}')
        report = re.search(r'dxmt-archive: finished hits=(\d+) misses=(\d+)', result.stderr)
        current = {p.name: p.stat().st_size for p in chunks.glob('*.mtlarchive')}
        if mib is None:
            if 'dxmt-archive:' in result.stderr or current != previous:
                raise RuntimeError(f'{mode}: disabled archive was active')
            continue
        if not report or f'byte budget {mib << 20} (0 unlimited)' not in result.stderr:
            raise RuntimeError(f'{mode} {phase}: missing archive diagnostics: {result.stderr}')
        hits, misses = map(int, report.groups())
        if not current or not all(current.values()) or list(chunks.glob('*.tmp')):
            raise RuntimeError(f'{mode} {phase}: no complete archive: {result.stderr}')
        if (phase == 'cold' and (hits or not misses)) or (phase == 'warm' and not hits):
            raise RuntimeError(f'{mode} {phase}: unexpected archive counters: {result.stderr}')
        if result.stderr.count('dxmt-archive: first Metal lookup hit') != int(hits > 0):
            raise RuntimeError(f'{mode} {phase}: inconsistent live archive hit diagnostic')
        previous = current
        print(f'archive {mode} {phase}: hits={hits} misses={misses} chunks={len(current)}', flush=True)


def benchmark(work, original, image):
    # Alternate ordering. Each pair starts with a new, private Metal + DXMT
    # cache directory, then reopens it from another process. No global purge.
    timings = {}
    builds = [('0007', original), ('0008', image)]
    for i in range(24):
        for label, binary in (builds if i % 2 == 0 else reversed(builds)):
            cache = work / f'cache-{label}-{i}'
            for phase in ('cold', 'warm', 'warm-batch'):
                mode, pairs = ('12-batch', 32) if phase == 'warm-batch' else ('12', 1)
                n = 0 if label == '0008' and phase != 'cold' else 3 * pairs
                elapsed = check(work, binary, mode, f'{label}-{phase}-{i}', (n, n, 2 * pairs, 2 * pairs, 0),
                                '1', DXMT_SHADER_CACHE_PATH=str(cache))
                timings.setdefault((label, phase), []).append(elapsed)
        # Upgrade a directory that has only the previous build's Metal cache.
        elapsed = check(work, image, '12', f'0008-upgrade-{i}', (3, 3, 2, 2, 0), '1',
                        DXMT_SHADER_CACHE_PATH=str(work / f'cache-0007-{i}'))
        timings.setdefault(('0008', 'upgrade'), []).append(elapsed)
    # Cold batches start independently; the first pair populates the DB and
    # the remaining 31 must reuse exactly those three translations.
    for i in range(24):
        for label, binary in (builds if i % 2 == 0 else reversed(builds)):
            n = 3 if label == '0008' else 96
            elapsed = check(work, binary, '12-batch', f'{label}-cold-batch-{i}', (n, n, 64, 64, 0), '1',
                            DXMT_SHADER_CACHE_PATH=str(work / f'{label}-cache-{i}'))
            timings.setdefault((label, 'cold-batch'), []).append(elapsed)
    for (label, phase), values in timings.items():
        print(f'{label} {phase} n={len(values)} median={statistics.median(values):.1f} us '
              f'range={min(values):.1f}..{max(values):.1f} us')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('image', type=Path)
    parser.add_argument('--d3d12', action='store_true')
    parser.add_argument('--worker-qos', action='store_true', help='check the live native frame and shader worker scheduling classes')
    parser.add_argument('--archive', action='store_true', help='check cold write, cross-process Metal hit and opt-out')
    parser.add_argument('--benchmark-against', type=Path, help='compare to a local 0007 D3D12 image')
    args = parser.parse_args()
    if args.benchmark_against and not args.d3d12:
        parser.error('--benchmark-against requires --d3d12')
    image = args.image.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='dxmt-shaders-') as tmp:
        work = Path(tmp).resolve()
        exports = compile_probe(work, image, args.d3d12)
        if args.worker_qos:
            for mode in (('draw', '12') if args.d3d12 else ('draw',)):
                subprocess.run([work / 'probe', image, mode], cwd=work, timeout=45, check=True,
                               env=dict(HOME=str(work), TMPDIR=str(work), PATH='/usr/bin:/bin',
                                        DXMT_SHADER_CACHE='0', DXMT_LOG_LEVEL='error', CHECK_WORKER_QOS='1'))
        if args.archive:
            for mode in (('11', 'draw', '12') if args.d3d12 else ('11', 'draw')):
                check_archive(work, image, mode)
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
            check12(work, image)
            if args.benchmark_against:
                original = args.benchmark_against.resolve(strict=True)
                DXMT['verify'](original, exports)
                benchmark(work, original, image)


if __name__ == '__main__':
    main()
