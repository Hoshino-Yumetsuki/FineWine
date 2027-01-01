#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests by default. Opt in to the native, headless Metal round trip:

  FINEWINE_TEST_DXMT_RECIPES=/absolute/path/to/dxmt-native \
    python3 -IB tests/test-fex-x64-shader-recipes.py MetalRoundTrip -v

The opt-in probe uses a fresh temporary input/output/cache tree and the existing
FineWineCore debug object. No Wine, FEX engine, WSD, GUI or cloud APIs.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
SCRIPTS = REPO / 'scripts/fex-x64'
CAPTURE = runpy.run_path(str(SCRIPTS / 'shader-recipes.py'))
BRIDGE = CAPTURE['BRIDGE']


def swiftc():
    # The system Python may inherit a Command Line Tools SDK older than the
    # SwiftPM module. Ask the selected Xcode for both swiftc and its macOS SDK.
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    return ['/usr/bin/xcrun', '--sdk', 'macosx', 'swiftc', '-sdk', sdk, '-swift-version', '5',
            '-target', 'arm64-apple-macosx26.0']

# Exercise the exact serializer with Foundation-only descriptor fixtures. These
# are not real metallibs and must never be sent to a device or called warm.
FIXTURE = r'''
@interface Sample : NSObject
@property (copy) NSString *name;
@end
@implementation Sample
- (id)computeFunction { return self; }
- (BOOL)threadGroupSizeIsMultipleOfThreadExecutionWidth { return YES; }
- (BOOL)supportIndirectCommandBuffers { return NO; }
- (id)vertexFunction { return self; }
- (id)fragmentFunction { return nil; }
- (id)colorAttachments { return self; }
- (id)objectAtIndexedSubscript:(NSUInteger)i { return self; }
- (NSUInteger)pixelFormat { return 80; }
- (NSUInteger)writeMask { return 15; }
- (BOOL)blendingEnabled { return NO; }
- (BOOL)isBlendingEnabled { return NO; }
- (NSUInteger)rgbBlendOperation { return 0; }
- (NSUInteger)alphaBlendOperation { return 0; }
- (NSUInteger)sourceRGBBlendFactor { return 1; }
- (NSUInteger)destinationRGBBlendFactor { return 0; }
- (NSUInteger)sourceAlphaBlendFactor { return 1; }
- (NSUInteger)destinationAlphaBlendFactor { return 0; }
- (NSUInteger)depthAttachmentPixelFormat { return 0; }
- (NSUInteger)stencilAttachmentPixelFormat { return 0; }
- (NSUInteger)rasterSampleCount { return 1; }
- (BOOL)isAlphaToCoverageEnabled { return NO; }
- (BOOL)isRasterizationEnabled { return YES; }
- (NSUInteger)inputPrimitiveTopology { return 3; }
- (NSUInteger)tessellationPartitionMode { return 0; }
- (NSUInteger)tessellationFactorStepFunction { return 0; }
- (NSUInteger)tessellationOutputWindingOrder { return 0; }
- (NSUInteger)maxTessellationFactor { return 0; }
@end
int main(void) {
  @autoreleasepool {
    if (!fw_dxmt_recording()) return 0;
    NSObject *lib = [NSObject new];
    Sample *cs = [Sample new], *vs = [Sample new];
    const char *bytes = "MTLB-fixture";
    dispatch_data_t data = dispatch_data_create(bytes, strlen(bytes), NULL, NULL);
    fw_dxmt_bind_library(lib, data);
    dispatch_release(data);
    cs.name = @"cs_main";
    vs.name = @"vs_main";
    fw_dxmt_bind_function(lib, cs);
    fw_dxmt_bind_function(lib, vs);
    [lib release];
    fw_dxmt_capture_compute((id)cs, (1u<<29) | (1u<<30));
    fw_dxmt_capture_render((id)vs, 1, 2);
    [cs release]; [vs release];
  }
  return 0;
}
'''


@unittest.skipUnless(sys.platform == 'darwin', 'local Foundation headers required')
class LocalRecorder(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='fw-recipes-')
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve()
        self.env = dict(HOME=str(self.work), CFFIXED_USER_HOME=str(self.work), TMPDIR=str(self.work),
                        CLANG_MODULE_CACHE_PATH=str(self.work / 'modules'), PATH='/usr/bin:/bin')

    def test_bridge_with_archive_and_no_other_build_changes(self):
        dxmt = runpy.run_path(str(SCRIPTS / 'build-dxmt-native.py'))
        local = dxmt['LOCAL']
        source, headers = local / 'source', local / 'native/include/native/directx'
        if not all((p / '.git').exists() for p in (source, headers)):
            self.skipTest('optional pinned DXMT checkout missing')
        for mode in (False, True):
            mingw = local.parent / 'pe-lab/llvm-mingw' if mode else None
            if mingw and not mingw.exists():
                continue
            src = self.work / ('d3d12' if mode else 'd3d11')
            dxmt['sources'](src, source, headers, mingw)
            bridge = src / BRIDGE
            if 'fw_dxmt_recording(' not in bridge.read_text():
                CAPTURE['apply'](src)
            staged = bridge.read_bytes()
            with self.assertRaises(ValueError):
                CAPTURE['apply'](src)
            self.assertEqual(bridge.read_bytes(), staged)
            subprocess.run(['/usr/bin/clang', '-fsyntax-only', '-fblocks', '-ObjC', '-DDXMT_NATIVE=1',
                            '-mmacosx-version-min=26.0', '-Isrc/nativemetal', '-Isrc/airconv', '-Iinclude',
                            '-Wall', '-Werror', '-Wno-unused-function', bridge], check=True, cwd=src, env=self.env)

    def test_local_dedup_opt_in_identity_and_redirects(self):
        writer = self.work / 'writer'
        code = '#import <Foundation/Foundation.h>\n#import <Metal/Metal.h>\n' + CAPTURE['RECORDER'] + FIXTURE
        subprocess.run(['/usr/bin/clang', '-fblocks', '-fno-objc-arc', '-x', 'objective-c', '-', '-framework',
                        'Foundation', '-o', writer], input=code, text=True, check=True, cwd=self.work, env=self.env)
        records = self.work / 'local'
        records.mkdir(mode=0o700)

        def run(**variables):
            subprocess.run([writer], cwd=self.work, env=dict(self.env, **variables), check=True, timeout=8)

        run()
        run(FW_DXMT_RECIPES_DIR=str(records))
        self.env['FW_DXMT_PIPELINE_ARCHIVE_DIR'] = str(self.work / 'pipelines')
        run()
        link = self.work / 'redirect'
        link.symlink_to(records)
        run(FW_DXMT_RECIPES_DIR=str(link))
        records.chmod(0o755)
        run(FW_DXMT_RECIPES_DIR=str(records))
        self.assertFalse(list(records.iterdir()))
        records.chmod(0o700)
        for _ in range(2):
            run(FW_DXMT_RECIPES_DIR=str(records))
            self.assertEqual(len(list(records.iterdir())), 3)
        library, = records.glob('*.metallib')
        self.assertEqual(library.read_bytes(), b'MTLB-fixture')
        uuid = subprocess.check_output(['/usr/bin/dwarfdump', '--uuid', writer], env=self.env, text=True).split()[1]
        seen = {}
        for file in records.iterdir():
            self.assertEqual(file.stem, hashlib.sha256(file.read_bytes()).hexdigest())
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)
            if file != library:
                row = json.loads(file.read_bytes())
                self.assertEqual(row['driver'], uuid.lower().replace('-', ''))
                self.assertEqual(row['function']['library'], library.stem)
                self.assertNotIn(str(self.work), str(row))
                self.assertNotIn('cache', row)
                seen[row['kind']] = row
        self.assertEqual(seen['compute']['buffers'], 3 << 29)
        self.assertIs(seen['compute']['multiple'], True)
        self.assertEqual(len(seen['render']['render']['colors']), 8)
        self.assertEqual(seen['render']['render']['colors'][0]['format'], 80)
        self.assertEqual(seen['render']['function']['name'], 'vs_main')
        self.check_swift_reader_if_available(records, uuid)
        for file in records.glob('*.dxmtrecipe'):
            file.unlink()
        real = library.rename(self.work / 'external')
        library.symlink_to(real)
        run(FW_DXMT_RECIPES_DIR=str(records))
        self.assertTrue(library.is_symlink())
        self.assertEqual(real.read_bytes(), b'MTLB-fixture')
        self.assertFalse(list(records.glob('*.dxmtrecipe')))

    def check_swift_reader_if_available(self, records, uuid):
        # Reuse the developer's prebuilt Core; never trigger a package build.
        app = REPO / 'finewine-app'
        objects = app / '.build/debug'
        if not all((objects / name).exists() for name in ('FineWineCore.o', 'FineWineCore.swiftmodule')):
            return
        reader = self.work / 'main.swift'
        source = (app / 'Sources/FineWineCore/Graphics/DXMTShaderRecipes.swift').read_text()
        reader.write_text('@testable import FineWineCore\n' + source + r"""
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let records = try DXMTShaderRecipes(directory: root, driver: CommandLine.arguments[2])
var inspected: Set<String> = []
let result = try records.visit(stop: { false }) { recipe, read in
    let bytes = try read(recipe.function.library)
    precondition(bytes == Data("MTLB-fixture".utf8))
    switch recipe.kind {
    case .compute:
        precondition(recipe.multiple == true && recipe.buffers == 3 << 29)
    case .render:
        precondition(recipe.render?.colors.count == 8 && recipe.render?.colors.first?.format == 80)
        precondition(recipe.render?.rasterize == true && recipe.render?.fragmentBuffers == 2)
    }
    inspected.insert(recipe.function.name)
    return false // Never report a synthetic fixture as a compiled pipeline.
}
precondition(inspected == ["cs_main", "vs_main"] && result.failed == 0 && result.built == 0)
print("PASS: Objective-C records decoded by Swift, no device opened")
""")
        tool = self.work / 'read'
        subprocess.run([*swiftc(), '-I', objects, reader, objects / 'FineWineCore.o', '-o', tool],
                       env=self.env, cwd=self.work, check=True)
        subprocess.run([tool, records, uuid.lower().replace('-', '')], cwd=self.work, env=self.env,
                       timeout=10, check=True)


REPLAY = r"""
import Foundation
import Metal
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let records = root.appendingPathComponent("selected", isDirectory: true)
let output = root.appendingPathComponent("prepared", isDirectory: true)
let driver = CommandLine.arguments[2]
let count = Int(CommandLine.arguments[3])!
guard ShaderPreparer.setCacheFolder("swift-metal", userCache: root),
      let device = MTLCreateSystemDefaultDevice() else { exit(2) }
let recipes = try DXMTShaderRecipes(directory: records, driver: driver)
let result = try recipes.prepare(device: device, lookup: [], stop: { false }) { file in
    try FileManager.default.moveItem(at: file, to: output.appendingPathComponent(file.lastPathComponent))
}
guard result.built == count && result.failed == 0 && !result.stopped else { exit(3) }
print("Swift replay: verified \(count) fresh archive entries")
"""


@unittest.skipUnless(sys.platform == 'darwin' and os.getenv('FINEWINE_TEST_DXMT_RECIPES'),
                     'requires explicit local dxmt-native image and opt-in to Metal')
class MetalRoundTrip(unittest.TestCase):
    def test_capture_replay_then_native_lookup(self):
        image = Path(os.environ['FINEWINE_TEST_DXMT_RECIPES'])
        self.assertTrue(image.is_absolute() and image.resolve(strict=True) == image and image.is_file())
        helper = runpy.run_path(str(REPO / 'tests/dxmt/run-fex-shader-activity.py'))
        app = REPO / 'finewine-app'
        objects = app / '.build/debug'
        with tempfile.TemporaryDirectory(prefix='fw-dxmt-roundtrip-') as tmp:
            work = Path(tmp).resolve()
            env = dict(HOME=str(work), TMPDIR=str(work), CFFIXED_USER_HOME=str(work),
                       CLANG_MODULE_CACHE_PATH=str(work / 'modules'), PATH='/usr/bin:/bin')
            symbols = subprocess.check_output(['/usr/bin/nm', '-gUj', image], env=env, text=True).splitlines()
            d3d12 = '_D3D12CreateDevice' in symbols
            helper['compile_probe'](work, image, d3d12)
            uuid = subprocess.check_output(['/usr/bin/dwarfdump', '--uuid', image], env=env, text=True).split()[1]
            driver = uuid.lower().replace('-', '')
            swift = work / 'main.swift'
            source = (app / 'Sources/FineWineCore/Graphics/DXMTShaderRecipes.swift').read_text()
            swift.write_text('@testable import FineWineCore\n' + source + REPLAY)
            subprocess.run([*swiftc(), '-I', objects, swift, objects / 'FineWineCore.o', '-o', work / 'replay'],
                           cwd=work, env=env, check=True)
            for mode in (('11', 'draw', '12') if d3d12 else ('11', 'draw')):
                with self.subTest(mode=mode):
                    self.round_trip(work, image, driver, mode, env)

    def round_trip(self, work, image, driver, mode, env):
        # No capture-side archive, database, or driver cache goes to the replay
        # process or returns to DXMT. Only selected game PSOs can prove a hit.
        base = work / mode
        base.mkdir()
        for name in ('recipes', 'selected', 'original', 'prepared', 'cold', 'warm'):
            (base / name).mkdir(mode=0o700)
        env = dict(env, FW_DXMT_PIPELINE_ARCHIVE_LOG='1', DXMT_LOG_LEVEL='error')
        capture = dict(env, FW_DXMT_RECIPES_DIR=str(base / 'recipes'), DXMT_SHADER_CACHE_PATH=str(base / 'cold'),
                       FW_DXMT_PIPELINE_ARCHIVE_DIR=str(base / 'original'))
        subprocess.run([work / 'probe', image, mode], env=capture, cwd=base, timeout=60, check=True)
        kinds = set()
        for path in (base / 'recipes').glob('*.dxmtrecipe'):
            row = json.loads(path.read_bytes())
            self.assertEqual(row['driver'], driver)
            name = row['function']['name']
            if mode == '12':
                if name not in ('cs_main', 'vs_main'):
                    continue
            elif not re.fullmatch(r'(cs|vs)_[a-f0-9]{8}_[a-f0-9]+', name, re.I):
                continue
            kinds.add(row['kind'])
            for field in ('function', 'fragment'):
                if field not in row:
                    continue
                key = row[field]['library']
                self.assertRegex(key, r'\A[a-f0-9]{64}\Z')
                shutil.copy(base / 'recipes' / (key + '.metallib'), base / 'selected')
            shutil.copy(path, base / 'selected')
        expected = {'11': {'compute'}, 'draw': {'render'}, '12': {'compute', 'render'}}[mode]
        self.assertEqual(kinds, expected)
        count = len(list((base / 'selected').glob('*.dxmtrecipe')))
        subprocess.run([work / 'replay', base, driver, str(count)], env=env, cwd=base, timeout=60, check=True)
        self.assertEqual(len(list((base / 'prepared').glob('*.mtlarchive'))), 1)
        warm = dict(env, DXMT_SHADER_CACHE_PATH=str(base / 'warm'), FW_DXMT_PIPELINE_ARCHIVE_DIR=str(base / 'prepared'))
        result = subprocess.run([work / 'probe', image, mode], env=warm, cwd=base, timeout=60,
                                check=True, stderr=subprocess.PIPE, text=True)
        report = re.search(r'dxmt-archive: finished hits=(\d+) misses=(\d+)', result.stderr)
        self.assertIsNotNone(report, result.stderr)
        self.assertGreaterEqual(int(report[1]), len(expected), result.stderr)
        print(f'{mode}: verified native lookup after Swift replay, {report[0]}', flush=True)


if __name__ == '__main__':
    unittest.main()
