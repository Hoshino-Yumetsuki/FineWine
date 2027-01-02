# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline native DXMT build contracts. Never compile or load a graphics library."""

import argparse
import importlib.util
import os
from pathlib import Path
import platform
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts/fex-x64/build-dxmt-native.py'
SPEC = importlib.util.spec_from_file_location('dxmt', SCRIPT)
dxmt = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(dxmt)
APPLE = (platform.system(), platform.machine()) == ('Darwin', 'arm64')


class NativeDXMT(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='dxmt test ')
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name).resolve()
        self.out = self.work / 'new output'

    def test_shared_patches_in_cache_version_order(self):
        self.assertEqual(dxmt.DXMT[0], 'e72883437251eda589dffc15208b43637513227c')
        self.assertEqual(dxmt.DIRECTX[0], '9df86f2341616ef1888ae59919feaa6d4fad693d')
        self.assertEqual([dxmt.PREP['sha256'](REPO / 'patches/dxmt' / name) for name in dxmt.PATCHES], [
            'c9ab1ab78b908c03406aa91ea80c1da7dc50c9c92e4f90334e1a3554adfd0f84',
            '396c91f62400b012400253f2298e0094175c27a7a26c50d05fc58cfd4302812f',
        ])

    def test_cli_never_replaces_existing_or_linked_output(self):
        for kind in ('jobs', 'directory', 'dangling'):
            out = self.work / kind
            if kind == 'directory':
                out.mkdir()
            if kind == 'dangling':
                out.symlink_to(self.out)
            cmd = [sys.executable, '-IB', SCRIPT, '--output', out, '--source', self.work / 'absent']
            result = subprocess.run(cmd + (['--jobs', '3'] if kind == 'jobs' else []),
                                    cwd=self.work, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('invalid choice' if kind == 'jobs' else 'output already exists', result.stderr)
        self.assertTrue(out.is_symlink())
        self.assertFalse(self.out.exists())

    @unittest.skipUnless(APPLE, 'native Apple Silicon required')
    def test_failed_build_never_publishes_or_writes_inside_source(self):
        src = self.work / 'repo'
        src.mkdir()
        argv = [str(SCRIPT), '--source', str(src), '--directx', str(src), '--output', str(self.out)]
        with patch.object(sys, 'argv', argv), patch.object(dxmt, 'compile_native') as compiler:
            with self.assertRaisesRegex(ValueError, 'pinned checkout'):
                dxmt.main()
            argv[-1] = str(src / 'nested' / 'out')
            with patch('sys.stderr'), self.assertRaises(SystemExit):
                dxmt.main()
            compiler.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [src])
        self.assertEqual(list(src.iterdir()), [])

    def test_only_native_target_no_inherited_flags(self):
        args = argparse.Namespace(python=self.work / 'python3', jobs=2, d3d12=False)
        with patch.dict(os.environ, CC='wrong', LDFLAGS='-lwrong', PYTHONPATH='wrong'), \
                patch.dict(dxmt.PREP, native=lambda _: None), patch.object(shutil, 'which', return_value='/bin/ninja'), \
                patch.object(subprocess, 'run') as run:
            dxmt.compile_native(args, self.work, self.work / 'llvm', ['/libzstd.a', '/libunwind.a'])
        setup, ninja = run.call_args_list
        flags = setup.args[0]
        self.assertIn('--wrap-mode=nodownload', flags)
        self.assertNotIn('--cross-file', flags)
        for option in ('nvapi', 'nvngx', 'd3d12', 'tests'):
            self.assertIn(f'-Denable_{option}=false', flags)
        self.assertEqual(ninja.args[0][1:], ['-j', '2', '-C', 'obj', 'src/dxmt-native/libdxmt-native.dylib'])
        for call in (setup, ninja):
            env = call.kwargs['env']
            self.assertEqual(env['MACOSX_DEPLOYMENT_TARGET'], '26.0')
            self.assertEqual(env['CC'], '/usr/bin/clang')
            self.assertFalse({'LDFLAGS', 'PYTHONPATH'} & env.keys())

    def test_d3d12_requires_a_pinned_header_and_explicit_opt_in(self):
        (self.work / 'include/native/directx').mkdir(parents=True)
        header = self.work / 'x86_64-w64-mingw32/include/d3d12.h'
        header.parent.mkdir(parents=True)
        header.write_text('unexpected header')
        with self.assertRaisesRegex(ValueError, 'pinned llvm-mingw'):
            dxmt.stage_d3d12(self.work, self.work)
        args = argparse.Namespace(python=self.work / 'python3', jobs=1, d3d12=True)
        with patch.dict(dxmt.PREP, native=lambda _: None), patch.object(shutil, 'which', return_value='/bin/ninja'), \
                patch.object(subprocess, 'run') as run:
            dxmt.compile_native(args, self.work, self.work / 'llvm', [])
        self.assertIn('-Denable_d3d12=true', run.call_args_list[0].args[0])
        activity = REPO / 'patches/fex-darwin/dxmt/0007-shader-activity.patch'
        cache = activity.with_name('0008-d3d12-shader-cache.patch')
        workers = activity.with_name('0012-native-worker-qos.patch')
        completion = activity.with_name('0013-d3d12-worker-qos.patch')
        for d3d12 in (False, True):
            series = list(dxmt.patches(d3d12))
            expected = dxmt.PATCHES + (dxmt.D3D12_PATCHES if d3d12 else ())
            self.assertEqual([p.name for p in series[:len(expected)]], list(expected))
            self.assertEqual(series[len(expected):-1], [activity, cache, workers, completion] if d3d12 else [activity, workers])
            self.assertEqual(series[-1], REPO / 'patches/dxmt/0022-winemetal-per-prefix-mtl-binary-archive.patch')

    def stage(self, *, d3d12):
        local = dxmt.LOCAL
        mingw = local.parent / 'pe-lab/llvm-mingw' if d3d12 else None
        repo, headers = local / 'source', local / 'native/include/native/directx'
        if not APPLE or not all(p.exists() for p in (mingw, repo, headers) if p):
            self.skipTest('optional DXMT checkouts missing')
        src = self.work / 'src'
        exports = dxmt.sources(src, repo, headers, mingw)
        ipc = src / 'include/FineWineShaderIPC.h'
        self.assertFalse(ipc.is_symlink())
        self.assertEqual(ipc.read_bytes(), (REPO / 'runtime-extras/mac-host/FineWineShaderIPC.h').read_bytes())
        return src, exports

    def test_native_archive(self):
        # Syntax-check the actual bridge, not a separate mock implementation.
        # The budget harness runs only the Foundation reader and retention code.
        for d3d12 in (False, True):
            with self.subTest(d3d12=d3d12):
                src, _ = self.stage(d3d12=d3d12)
                adapter = runpy.run_path(str(dxmt.ARCHIVE_ADAPTER))
                bridge = src / adapter['BRIDGE']
                text = bridge.read_text()
                self.assertEqual(text.count('fw_dxmt_archive_ensure_init(device);'), 3)
                self.assertNotIn('FW_GAME_COMPILE', text)
                self.assertNotIn('WMT_HOSTPTR', text)
                subprocess.run(['/usr/bin/clang', '-fsyntax-only', '-ObjC', '-fblocks', '-DDXMT_NATIVE=1',
                                '-mmacosx-version-min=26.0', '-Isrc/nativemetal', '-Isrc/airconv', '-Iinclude',
                                bridge], cwd=src, check=True)
                with self.assertRaises(ValueError):
                    adapter['apply'](src, dxmt.ARCHIVE_PATCH)
                self.assertEqual(bridge.read_text(), text)
                if not d3d12:
                    subprocess.run(['/bin/bash', REPO / 'tests/dxmt/run-archive-budget.sh', src], check=True)
                shutil.rmtree(src)

    def test_shader_activity_shared_once_and_balanced_across_threads_and_processes(self):
        src, exports = self.stage(d3d12=False)
        self.assertEqual(len(exports), 16)
        self.assertNotIn('_D3D12CreateDevice', exports)
        # Compile just the actual patched counter scopes. A failed mapping is
        # final, and a valid one must not follow a later environment change.
        program = r'''
#include "fw_shader_activity.hpp"
#include <cassert>
#include <thread>
using dxmt::fw::Activity;
static void work(unsigned i) {
    Activity pipeline(Activity::Pipeline);
    if (i % 2) return;
    Activity translation(Activity::Translation);
}
int main(int argc, char **argv) {
    auto *first = dxmt::fw::counters();
    assert(bool(first) == (argc == 1));
    if (first) unsetenv("FINEWINE_SHADER_ACTIVITY");
    else setenv("FINEWINE_SHADER_ACTIVITY", argv[1], 1);
    std::thread threads[4];
    for (auto &t : threads) t = std::thread([] { for (unsigned i = 0; i < 2000; ++i) work(i); });
    for (auto &t : threads) t.join();
    assert(dxmt::fw::counters() == first);
}
'''
        exe = self.work / 'activity'
        subprocess.run(['/usr/bin/clang++', '-std=c++20', '-Iinclude', '-x', 'c++', '-', '-o', exe],
                       cwd=src, check=True, input=program, text=True)
        record = struct.Struct('<II5Q')
        data = self.work / 'session'
        initial = 1 << 33
        data.write_bytes(record.pack(1, record.size, initial, initial, 0, 0, 0))
        data.chmod(0o600)
        subprocess.run([exe, data], cwd=self.work, env={}, check=True)
        env = {'FINEWINE_SHADER_ACTIVITY': str(data)}
        with subprocess.Popen([exe], cwd=self.work, env=env) as other:
            subprocess.run([exe], cwd=self.work, env=env, check=True)
            self.assertEqual(other.wait(), 0)
        self.assertEqual(record.unpack(data.read_bytes()), (1, 48, initial + 8000, initial + 8000, 16000, 16000, 0))

    def test_d3d12_stages_native_queue_and_distinct_header(self):
        src, exports = self.stage(d3d12=True)
        self.assertTrue({'_D3D11CreateDevice', '_D3D12CreateDevice', '_D3D12SerializeRootSignature'} <= set(exports))
        self.assertEqual(len(exports), 22)
        include = src / 'include/native/directx'
        self.assertEqual(dxmt.PREP['sha256'](include / 'dxmt_mingw_d3d12.h'), dxmt.D3D12_SHA)
        self.assertIn('WIDL_EXPLICIT_AGGREGATE_RETURNS', (include / 'd3d12.h').read_text())
        self.assertIn('MapShmLinearTexture2D', (src / 'src/d3d12/d3d12_texture.cpp').read_text())

    def test_d3d12_translation_key_serializes_values_not_addresses(self):
        # Run the staged key builder and DXMT's digest implementation, without
        # Metal or a DB. Only the environment and cache factory are stand-ins.
        src, _ = self.stage(d3d12=True)
        graphics = (src / 'src/d3d12/d3d12_pipeline_graphics.cpp').read_text()
        start = graphics.index('struct D3D12ShaderKey {')
        end = graphics.index('\n}', graphics.index('\nD3D12ShaderCache(', start)) + 2
        program = r'''
#include <cassert>
#include "d3d12.h"
#include "dxmt_shader_cache.hpp"
#include "sha1/sha1_util.hpp"
#include "util_env.hpp"
namespace dxmt {
std::string env::getEnvVar(const char *name) {
    const char *value = std::getenv(name);
    return value ? value : "";
}
ShaderCache::ShaderCache(WMTMetalVersion) {}
ShaderCache &ShaderCache::getInstance(WMTMetalVersion v) {
    assert(v == WMTMetal310);
    static ShaderCache cache(v);
    return cache;
}
''' + graphics[start:end] + r'''
}
extern "C" void NSObject_release(obj_handle_t) { std::abort(); }
int main(int argc, char **) {
    using namespace dxmt;
    char shader[] = "test-blob", copy[] = "test-blob", root[] = "root", signature[] = "root";
    D3D12_SHADER_BYTECODE code{shader, sizeof(shader)};
    SM50_SHADER_COMMON_DATA common{nullptr, SM50_SHADER_COMMON, SM50_SHADER_METAL_310, {}};
    SM50_IA_INPUT_ELEMENT elem{0, 0, 4, 2, 1, 3}, moved = elem;
    SM50_SHADER_IA_INPUT_LAYOUT_DATA ia{&common, SM50_SHADER_IA_INPUT_LAYOUT, SM50_INDEX_BUFFER_FORMAT_NONE, 1, 1, &elem};
    SM50_SHADER_ROOT_SIGNATURE_DATA rs{&ia, SM50_SHADER_ROOT_SIGNATURE, root, sizeof(root)};
    auto get = [&](const char *name = "vs_main", bool bypass = false) {
        D3D12ShaderKey key{};
        auto *cache = D3D12ShaderCache(code, reinterpret_cast<SM50_SHADER_COMPILATION_ARGUMENT_DATA *>(&rs), name, key);
        assert((cache == nullptr) == bypass);
        return key.digest;
    };
    if (argc > 1) { get("vs_main", true); return 0; }
    auto vs = get();
    code.pShaderBytecode = copy; rs.bytecode = signature; ia.elements = &moved;
    assert(vs == get() && vs != get("cs_main"));
    copy[8]++; assert(vs != get()); copy[8]--;
    signature[3]++; assert(vs != get()); signature[3]--;
    common.flags = SM50_SHADER_FLAG_DEFUSE_FMA; assert(vs != get()); common.flags = {};
    moved.step_rate++; assert(vs != get()); moved.step_rate--;
    moved.step_function = 0; assert(vs != get()); moved.step_function = 1;
    moved.slot++; assert(vs != get()); moved.slot--;
    moved.reg++; assert(vs != get()); moved.reg--;
    moved.format++; assert(vs != get()); moved.format--;
    ia.slot_mask++; assert(vs != get()); ia.slot_mask--;
    assert(vs == get());
    SM50_SHADER_PSO_PIXEL_SHADER_DATA ps{&common, SM50_SHADER_PSO_PIXEL_SHADER};
    rs.next = &ps;
    auto pixel = get("ps_main");
    ps.dual_source_blending = true; assert(pixel != get("ps_main")); ps.dual_source_blending = false;
    ps.disable_depth_output = true; assert(pixel != get("ps_main")); ps.disable_depth_output = false;
    ps.pixel_formats[7]++; assert(pixel != get("ps_main"));
    common.metal_version = SM50_SHADER_METAL_320; get("ps_main", true);
    common.metal_version = SM50_SHADER_METAL_310;
    SM50_SHADER_COMPILATION_ARGUMENT_DATA extra{nullptr, SM50_SHADER_ROOT_SIGNATURE2};
    common.next = &extra; get("ps_main", true);
    rs.next = nullptr; get("ps_main", true);
}
'''
        exe = self.work / 'keys'
        includes = ('include', 'libs', 'include/native/windows', 'include/native/directx',
                    'src/dxmt', 'src/airconv', 'src/util', 'src/winemetal')
        subprocess.run(['/usr/bin/clang', '-c', 'src/util/sha1/sha1.c', '-o', 'sha1.o'], cwd=src, check=True)
        subprocess.run(['/usr/bin/clang++', '-O2', '-std=c++20', '-DDXMT_NATIVE', *(f'-I{d}' for d in includes),
                        'sha1.o', 'src/util/sha1/sha1_util.cpp', '-x', 'c++', '-', '-o', exe],
                       cwd=src, input=program, text=True, check=True)
        env = {'DXMT_SHADER_CACHE_PATH': str(self.work)}
        subprocess.run([exe], env=env, cwd=self.work, check=True)
        for disabled in ({}, {'DXMT_SHADER_CACHE_PATH': 'relative'}, dict(env, DXMT_SHADER_CACHE='0')):
            subprocess.run([exe, 'bypass'], env=disabled, cwd=self.work, check=True)

    def test_d3d12_sampler_reduction_and_comparison_are_independent(self):
        # Run both real descriptor translators without a GPU or a DXMT library.
        # Reuse the output to catch stale reduction/compare modes between calls.
        src, _ = self.stage(d3d12=True)
        includes = ('include', 'libs', 'include/native/windows', 'include/native/directx',
                    'src/d3d12', 'src/dxgi', 'src/dxmt', 'src/airconv', 'src/util', 'src/winemetal')
        program = r'''
#include "d3d12_sampler.cpp"
#include <cassert>
#include <cstdlib>
void dxmt::Logger::warn(const std::string &) { std::abort(); }
static_assert(sizeof(WMTSamplerInfo) == 32 && offsetof(WMTSamplerInfo, gpu_resource_id) == 24);

template<class Desc> void check() {
    Desc desc{};
    desc.AddressU = desc.AddressV = desc.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
    desc.ComparisonFunc = D3D12_COMPARISON_FUNC_LESS;
    WMTSamplerInfo info{};
    auto verify = [&](D3D12_FILTER filter, WMTSamplerReductionMode mode, WMTCompareFunction compare) {
        desc.Filter = filter;
        dxmt::PopulateWMTSamplerInfo({}, info, desc);
        assert(info.reduction_mode == mode && info.compare_function == compare);
    };
    verify(D3D12_FILTER_MAXIMUM_MIN_MAG_MIP_LINEAR, WMTSamplerReductionModeMaximum, WMTCompareFunctionNever);
    verify(D3D12_FILTER_MINIMUM_MIN_MAG_MIP_LINEAR, WMTSamplerReductionModeMinimum, WMTCompareFunctionNever);
    verify(D3D12_FILTER_COMPARISON_MIN_MAG_MIP_LINEAR, WMTSamplerReductionModeWeightedAverage, WMTCompareFunctionLess);
    verify(D3D12_FILTER_MIN_MAG_MIP_LINEAR, WMTSamplerReductionModeWeightedAverage, WMTCompareFunctionNever);
}
int main() { check<D3D12_SAMPLER_DESC>(); check<D3D12_STATIC_SAMPLER_DESC>(); }
'''
        exe = self.work / 'samplers'
        subprocess.run(['/usr/bin/clang++', '-std=c++20', '-DDXMT_NATIVE', '-DDXMT_PAGE_SIZE=4096',
                        *(f'-I{path}' for path in includes), '-x', 'c++', '-', '-o', exe],
                       cwd=src, check=True, input=program, text=True)
        subprocess.run([exe], cwd=self.work, check=True)

    def test_reject_wrong_image_identity_external_dependency_or_export(self):
        macho = runpy.run_path(str(REPO / 'tests/test-fex-x64-images.py'))['macho']
        self.out.write_bytes(macho(cpu=0x01000007, kind=6))
        with self.assertRaisesRegex(ValueError, 'ARM64'):
            dxmt.verify(self.out, [])
        self.out.write_bytes(macho(kind=6))
        system = '/usr/lib/libSystem.B.dylib'
        for identity, dep, error in [('@rpath/libdxmt-native.dylib', system, 'install name'),
                                     (dxmt.IDENTITY, '/opt/homebrew/lib/libLLVM.dylib', 'dependencies'),
                                     (dxmt.IDENTITY, system, 'exports')]:
            info = f'file:\n\t{identity} (compatibility version 0)\n\t{dep} (compatibility version 1)\n'
            with patch.object(subprocess, 'check_output', side_effect=[info, '_D3D11CreateDevice\n']), \
                    self.assertRaisesRegex(ValueError, error):
                dxmt.verify(self.out, ['_D3D11CreateDevice', '_dxmt_event_create'])

    @unittest.skipUnless(APPLE, 'native Apple Silicon required')
    def test_local_lab_restage_and_sign_without_recompiling(self):
        lab = dxmt.LOCAL
        raw = lab / 'artifacts/0010-0011/libdxmt-native.dylib'
        if not raw.exists():
            self.skipTest('optional local DXMT experiment not present')
        original = dxmt.PREP['sha256'](raw)

        def reuse_object(args, work, llvm, link):
            src = work / 'dxmt/src'
            self.assertIn('workloads_written', (src / 'airconv/dxbc_converter_ts.cpp').read_text())
            self.assertIn('ReadTextureBufferThreeComponents', (src / 'airconv/nt/dxbc_converter_base.cpp').read_text())
            self.assertIn('AIRCONV_VERSION * 100 + 2;', (src / 'dxmt/dxmt_shader_cache.hpp').read_text())
            self.assertNotIn('DSVLeftOut', (src / 'd3d11/d3d11_context_impl.cpp').read_text())
            self.assertTrue((work / 'dxmt/include/native/directx/d3d11.h').is_file())
            self.assertTrue((llvm / 'lib/libLLVMCore.a').is_file())
            target = work / 'obj' / dxmt.TARGET
            target.parent.mkdir(parents=True)
            shutil.copy(raw, target)

        with patch.object(sys, 'argv', [str(SCRIPT), '--output', str(self.out)]), \
                patch.object(dxmt, 'compile_native', side_effect=reuse_object) as compiler:
            dxmt.main()
        compiler.assert_called_once()
        self.assertEqual(list(self.work.iterdir()), [self.out])
        self.assertEqual(list(self.out.iterdir()), [self.out / 'dxmt-native'])
        binary = self.out / 'dxmt-native'
        self.assertFalse(binary.is_symlink())
        self.assertEqual(subprocess.check_output(['/usr/bin/otool', '-D', binary], text=True).splitlines()[1:],
                         ['@rpath/dxmt-native.framework/dxmt-native'])
        self.assertEqual(dxmt.PREP['sha256'](raw), original)


if __name__ == '__main__':
    unittest.main()
