#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Explicit Metal test. Needs `swift test --package-path finewine-app` first.

python3 -IB tests/runtime/fex-x64-shader-prep.py PACKAGED_RUNNER --work NEW_DIR
Uses only the runner's AMD64 D3D11 probe, a fresh local HOME and an isolated
preparation preference. Never removes any existing game or system caches.
"""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
OBJECTS = HERE.parents[1] / 'finewine-app/.build/debug'
SWIFT = r'''
import Foundation
import Metal
@testable import FineWineCore

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let action = CommandLine.arguments[3]
let prefs = UserDefaults(suiteName: "FineWine.Test." + UUID().uuidString)!
prefs.register(defaults: [ShaderPreparation.prepareKey: action != "off", ShaderPreparation.iCloudKey: false])
ShaderPreparation.defaults = prefs
var manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: root.appendingPathComponent("runtime.json")))
manifest.root = root.path // test this exact installed copy, not the staging path
let runtime = WineRuntime(manifest: manifest, root: root, kind: .managed)
guard let client = runtime.runnerClient, let hello = runtime.runnerHello,
      DarwinFEXShaderPreparation.supports(hello) else { exit(2) }
if action == "env" || action == "off" {
    let env = client.startEnvironment(for: "launch", from: ProcessInfo.processInfo.environment, isolated: false)
    let key = DarwinFEXGraphics.prepareVariable
    guard env[key] == (action == "off" ? nil : "1") && env["FW_DXMT_RECIPES_DIR"] == nil else { exit(3) }
    FileHandle.standardOutput.write(try JSONEncoder().encode(env.filter { $0.key == key }))
    exit(0)
}
let metadata = try JSONDecoder().decode(PrefixMetadata.self, from: Data(contentsOf: dir.appendingPathComponent("finewine.json")))
let prefix = Prefix(metadata: metadata, directory: dir)
guard ShaderPreparer.setCacheFolder("preparation-metal", userCache: dir),
      let device = MTLCreateSystemDefaultDevice() else { exit(4) }
let stamp = ShaderPreparation.stamp(osBuild: ShaderPreparation.osBuild, gpuName: device.name)
func pending() throws -> DarwinFEXShaderPreparation? {
    try DarwinFEXShaderPreparation.pending(for: prefix, runtime: runtime, stamp: stamp)
}
if action == "busy" {
    guard try pending() == nil else { exit(5) }
    print("preparation: skipped locked state")
    exit(0)
}
guard let job = try pending() else { exit(6) }
let request = try JSONDecoder().decode(DarwinFEXShaderPreparation.self, from: JSONEncoder().encode(job))
let result = try request.run { false }
print("preparation: recorded=\(job.count) built=\(result.built) failed=\(result.failed) skipped=\(result.skipped)")
guard result.built == job.count && result.failed == 0 && !result.stopped, try pending() == nil else { exit(7) }
'''


def exercise(root, smoke, home):
    source = home / 'main.swift'
    source.write_text(SWIFT)
    tool = home / 'prepare'
    env = dict(smoke.env, FINEWINE_HOME=str(home), CFFIXED_USER_HOME=str(home), CLANG_MODULE_CACHE_PATH=str(home / 'modules'))
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    subprocess.run(['/usr/bin/xcrun', '--sdk', 'macosx', 'swiftc', '-sdk', sdk, '-swift-version', '5',
                    '-target', 'arm64-apple-macosx26.0', '-I', OBJECTS, source, OBJECTS / 'FineWineCore.o', '-o', tool],
                   cwd=home, env=env, check=True, timeout=120)
    folder = smoke.prefixes['A']
    meta = folder / 'finewine.json'
    data = dict(json.loads(meta.read_bytes()), createdAt=0, programs=[])
    state = home / 'Library/Application Support/FineWine-FEX-Darwin' / data['id']
    recipes, archive = state / 'dxmt-recipes', state / 'dxmt-pipelines'
    if os.path.lexists(state):
        raise RuntimeError('expected a fresh state')

    def helper(action):
        return subprocess.check_output([tool, root, folder, action], env=env, cwd=home, timeout=120)

    def draw(tag, capture, store=True):
        data['settings'] = dict(metalPipelineArchive=store, debugLogging=True, debugChannels='-all')
        meta.write_text(json.dumps(data))
        smoke.env.pop('FINEWINE_FEX_PREPARE_SHADERS', None)
        smoke.env.update(json.loads(helper('env' if capture else 'off')))
        smoke.env['FINEWINE_SHADER_OVERLAY'] = 'off'
        smoke.start(tag, 'launch', 'A', '--app-key', 'd3d11')
        smoke.require(tag, smoke.probes['d3d11'] in smoke.finish(tag), 'missing D3D11 readback')
        smoke.require(tag, state.resolve() == state and (state / 'runner.owner').read_bytes() == os.fsencode(folder),
                      'unexpected state or owner')

    draw('no-archive', True, False)
    smoke.require('no-archive', not recipes.exists() and not archive.exists(), 'archive opt-out ignored')
    draw('record', True)
    files = sorted(recipes.glob('*.dxmtrecipe'))
    smoke.require('record', bool(files) and bool(list(recipes.glob('*.metallib'))), 'missing local DXMT records')
    for path in files:
        smoke.require('record', hashlib.sha256(path.read_bytes()).hexdigest() == path.stem, 'recipe digest mismatch')
    lock = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print(helper('busy').decode().strip(), flush=True)
    finally:
        os.close(lock)
    # Separate the probe's own archive from the result. Only a chunk made by
    # the real Swift preparer is available to the second renderer process.
    for folder_name in ('dxmt-pipelines', 'dxmt-cache'):
        path = state / folder_name
        if path.resolve() != path or not path.is_dir():
            raise RuntimeError('invalid test cache')
        path.rename(home / ('capture-' + folder_name))
        path.mkdir(mode=0o700)
    print(helper('replay').decode().strip(), flush=True)
    if not list(archive.glob('*.mtlarchive')):
        raise RuntimeError('worker did not publish a chunk')
    before = {f.name: f.stat().st_mtime_ns for f in recipes.iterdir()}
    draw('warm', False)
    smoke.require('warm', before == {f.name: f.stat().st_mtime_ns for f in recipes.iterdir()}, 'capture still active')
    # Neptune workers can exit without running atexit. Do not infer a hit from
    # an enabled archive, file count, launch time, or normal process exit.
    hit = b'dxmt-archive: first Metal lookup hit'
    for tag in ('no-archive', 'record', 'warm'):
        log = smoke.log(tag, 'stderr').read_bytes()
        smoke.require(tag, (hit in log) == (tag == 'warm'), 'unexpected Metal archive lookup result')
    print(f'fex-x64-shader-prep: PASS ({len(files)} records; confirmed Metal archive hit with capture off)')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--work', required=True, type=Path)
    args = parser.parse_args()
    root, work = args.root.resolve(strict=True), args.work.resolve()
    if work.is_relative_to(root):
        parser.error('choose a new directory outside the runner')
    work.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        home = Path(tmp)
        smoke = SMOKE['Smoke'](root, work, home)
        del smoke.prefixes['B']
        try:
            exercise(root, smoke, home)
        finally:
            if not smoke.cleanup():
                raise RuntimeError('failed to stop private test prefix')


if __name__ == '__main__':
    main()
