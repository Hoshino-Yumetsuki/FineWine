// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class FEXRuntimeMaintenanceTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private let id = RuntimeStore.fexRunnerID

    func testReservedIDNeverExecutesAnUntrustedInstallerOrReplacesAnUnrelatedFolder() throws {
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        let input = box.root.appendingPathComponent("Selected")
        let touched = box.root.appendingPathComponent("executed")
        let script = input.appendingPathComponent("runner.py")
        box.write("#!/bin/sh\ntouch '\(touched.path)'\n", to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let contents = store.managedFEXFolder.appendingPathComponent("do-not-replace")
        box.write("saved", to: contents)
        box.write("not a valid relay", to: input.appendingPathComponent("run-fex"))
        for name in [id, id.uppercased(), "relabeled"] {
            var manifest = RuntimeManifest(id: name, name: "FEX", version: "1", wineVersion: "", formatVersion: 3, root: input.path)
            manifest.kind = "runner"; manifest.runner = "runner.py"; manifest.runnerProtocol = 1
            box.write(try JSONEncoder().encode(manifest), to: input.appendingPathComponent("runtime.json"))
            XCTAssertTrue(RuntimeStore.isFEXPackage(input))
            XCTAssertThrowsError(try store.installManaged(from: input))
            XCTAssertThrowsError(try store.install(from: input, to: RuntimePlace.customFolder(box.root)))
            XCTAssertThrowsError(try store.regenerateFEX())
            XCTAssertFalse(fm.fileExists(atPath: touched.path))
        }
        let impostor = box.makeRuntime(manifest: RuntimeManifest(id: id, name: "Wine", version: "1", wineVersion: "12"))
        XCTAssertThrowsError(try store.installManaged(from: impostor))
        let unrelated = box.makeRuntime(manifest: RuntimeManifest(id: "Wine", name: "Wine", version: "1", wineVersion: "12"))
        XCTAssertThrowsError(try store.install(from: unrelated, to: store.managedFEXFolder))
        XCTAssertEqual(try Data(contentsOf: contents), Data("saved".utf8))
    }

    func testMatchingTreesRequireEveryFilePermissionAndInternalLink() throws {
        let first = box.root.appendingPathComponent("draw"), second = box.root.appendingPathComponent("pair")
        let file = "bin/Tool", link = "shortcut"
        for folder in [first, second] {
            box.write("1234567890", to: folder.appendingPathComponent(file))
            try fm.createSymbolicLink(atPath: folder.appendingPathComponent(link).path, withDestinationPath: file)
        }
        func compare() throws { try FEXRuntimeMaintenance.compareTree(first, second, progress: CopyProgress()) }
        try compare()
        let target = second.appendingPathComponent(file), alias = second.appendingPathComponent(link)
        try Data("1234567899".utf8).write(to: target)
        XCTAssertThrowsError(try compare())
        try Data("1234567890".utf8).write(to: target)
        try compare()
        try fm.setAttributes([.posixPermissions: 0o711], ofItemAtPath: target.path)
        XCTAssertThrowsError(try compare())
        try fm.setAttributes([.posixPermissions: fm.attributesOfItem(atPath: first.appendingPathComponent(file).path)[.posixPermissions]!],
                             ofItemAtPath: target.path)
        try compare()
        box.write("extra", to: second.appendingPathComponent("helper.py"))
        XCTAssertThrowsError(try compare())
        try fm.removeItem(at: second.appendingPathComponent("helper.py"))
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        XCTAssertThrowsError(try compare())
        try fm.removeItem(at: target)
        try fm.createSymbolicLink(at: target, withDestinationURL: first.appendingPathComponent(file))
        XCTAssertThrowsError(try compare())
        let progress = CopyProgress(); progress.cancel()
        XCTAssertThrowsError(try FEXRuntimeMaintenance.compareTree(first, first, progress: progress))
    }

    func testMissingManifestComparisonAllowsOnlyTheRootManifestToBeAbsent() throws {
        let stage = box.root.appendingPathComponent("stage"), existing = box.root.appendingPathComponent("existing")
        for folder in [stage, existing] {
            box.write("owned", to: folder.appendingPathComponent(FEXRuntimeMaintenance.marker))
            box.write("nested", to: folder.appendingPathComponent("bin/runtime.json"))
        }
        func compare() throws {
            try FEXRuntimeMaintenance.compareTree(stage, existing, progress: CopyProgress(), manifest: .absent)
        }
        XCTAssertThrowsError(try compare())
        box.write("verified", to: stage.appendingPathComponent(RuntimeStore.manifestName))
        try compare()
        let manifest = existing.appendingPathComponent(RuntimeStore.manifestName)
        try fm.createSymbolicLink(atPath: manifest.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try compare())
        try fm.removeItem(at: manifest)
        let nested = existing.appendingPathComponent("bin/runtime.json")
        box.write("edited", to: nested)
        XCTAssertThrowsError(try compare())
        try fm.removeItem(at: nested)
        XCTAssertThrowsError(try compare())
    }

    /// Only an explicitly supplied, prebuilt and signed dual app is used here. The
    /// test never executes a file from the selected folder and never starts Wine.
    func testInstallAndRecreateManagedCompanionFromRealSignedApp() throws {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_FEX_X64"] else {
            throw XCTSkip("Set FINEWINE_TEST_FEX_X64 to the signed app’s FEX runtime.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let runner = url.lastPathComponent == "runtime.json" ? url.deletingLastPathComponent() : url
        let wine = runner.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runtime")
        let store = RuntimeStore(paths: box.paths, bundledRoot: wine, volumes: FakeVolumes())
        guard let companion = store.bundledFEXRuntime, companion.folder.path == runner.path else {
            throw XCTSkip("The supplied runner isn't in a dual app; there is no signed companion to install.")
        }
        let data = try Data(contentsOf: runner.appendingPathComponent("runtime.json"))
        let fake = box.root.appendingPathComponent("Untrusted")
        box.write(data, to: fake.appendingPathComponent("runtime.json"))
        let marker = box.root.appendingPathComponent("executed")
        box.write("#!/bin/sh\ntouch '\(marker.path)'", to: fake.appendingPathComponent("runner.py"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.appendingPathComponent("runner.py").path)
        XCTAssertThrowsError(try store.installManaged(from: fake))
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        let selected = box.root.appendingPathComponent("本地运行时")
        try FolderCopy.copy(runner, to: selected)
        var manifest = try JSONDecoder().decode(RuntimeManifest.self, from: data)
        manifest.root = "/a/stale/or/unrelated/location"
        try JSONEncoder().encode(manifest).write(to: selected.appendingPathComponent("runtime.json"), options: .atomic)
        XCTAssertThrowsError(try store.regenerateFEX())
        let installed = try store.installManaged(from: selected)
        try fm.removeItem(at: selected)
        XCTAssertEqual(installed.root.path, store.managedFEXFolder.path)
        XCTAssertEqual(store.runtime(id: id), installed)
        XCTAssertEqual(store.list().filter({ $0.id == id }).count, 1)
        XCTAssertEqual(store.bundled?.folder.path, wine.path)
        XCTAssertEqual(installed.runnerHello, companion.runnerHello)
        XCTAssertEqual(try installed.runnerClient?.targets().map(\.id), ["x64"])
        let executable = installed.root.appendingPathComponent("runner.py")
        let lock = try DarwinFEXLocalDirectory(installed.root)
        XCTAssertEqual(flock(lock.fd, LOCK_SH | LOCK_NB), 0)
        XCTAssertThrowsError(try store.removeManaged(id: id))
        XCTAssertThrowsError(try store.regenerateFEX())
        XCTAssertEqual(flock(lock.fd, LOCK_UN), 0)
        try fm.removeItem(at: executable)
        XCTAssertNil(store.runtime(id: id)?.runnerExecutable)
        let cancelled = CopyProgress(); cancelled.cancel()
        XCTAssertThrowsError(try store.regenerateFEX(progress: cancelled))
        XCTAssertFalse(fm.fileExists(atPath: executable.path))
        let repaired = try store.regenerateFEX()
        XCTAssertEqual(repaired.root, installed.root)
        XCTAssertEqual(repaired.runnerHello, companion.runnerHello)
        XCTAssertEqual(try Data(contentsOf: executable), try Data(contentsOf: runner.appendingPathComponent("runner.py")))
        XCTAssertEqual(try Data(contentsOf: runner.appendingPathComponent("runtime.json")), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.runtimes.path), [id])
        // Discovery falls back to the bundled row without runtime.json. Its ordinary
        // Install action must recover that one file, never replace an unknown tree.
        let root = try DarwinFEXLocalDirectory(repaired.root)
        let missing = repaired.root.appendingPathComponent(RuntimeStore.manifestName)
        try fm.removeItem(at: missing)
        XCTAssertEqual(store.runtime(id: id), companion)
        XCTAssertEqual(flock(root.fd, LOCK_SH | LOCK_NB), 0)
        XCTAssertThrowsError(try store.installFEX(from: runner))
        XCTAssertEqual(flock(root.fd, LOCK_UN), 0)
        let extra = repaired.root.appendingPathComponent("keep-me")
        box.write("unrelated", to: extra)
        XCTAssertThrowsError(try store.regenerateFEX())
        XCTAssertEqual(try Data(contentsOf: extra), Data("unrelated".utf8))
        XCTAssertFalse(try root.exists(RuntimeStore.manifestName))
        try fm.removeItem(at: extra)
        let restored = try store.installFEX(from: runner)
        XCTAssertTrue(try root.exists(RuntimeStore.manifestName))
        XCTAssertEqual(restored, repaired)
        XCTAssertEqual(store.runtime(id: id), repaired)
        XCTAssertEqual(restored.runnerHello, companion.runnerHello)
        XCTAssertEqual(try restored.runnerClient?.targets().map(\.id), ["x64"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.runtimes.path), [id])
        if ProcessInfo.processInfo.environment["FINEWINE_RUN_FEX_X64_TESTS"] == "1" {
            try probeManagedRuntime(restored, store: store)
        }
        try fm.removeItem(at: repaired.root.appendingPathComponent(FEXRuntimeMaintenance.marker))
        XCTAssertThrowsError(try store.regenerateFEX())
        try fm.removeItem(at: missing)
        XCTAssertThrowsError(try store.installFEX(from: runner))
        XCTAssertFalse(try root.exists(RuntimeStore.manifestName))
        XCTAssertTrue(fm.fileExists(atPath: executable.path))
    }

    /// Use the installed path, not the still-available bundled companion or the
    /// manifest's old absolute root. Keep guest HOME and temporary files private.
    private func probeManagedRuntime(_ runtime: WineRuntime, store: RuntimeStore) throws {
        let wrapper = box.root.appendingPathComponent("query")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.root.path)
        try fm.createDirectory(at: box.root.appendingPathComponent("tmp"), withIntermediateDirectories: false)
        let tool = try XCTUnwrap(runtime.runnerExecutable)
        XCTAssertEqual(tool.path, store.managedFEXFolder.appendingPathComponent("runner.py").path)
        try fm.createSymbolicLink(at: box.root.appendingPathComponent("installed"), withDestinationURL: tool)
        box.write(#"""
        #!/bin/sh
        set -eu
        home="${0%/*}"
        exec /usr/bin/env -i HOME="$home" TMPDIR="$home/tmp" PATH=/usr/bin:/bin LANG=en_US.UTF-8 "$home/installed" "$@"
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let client = RunnerClient(executable: wrapper, runtimeID: id)
        let service = PrefixService(paths: box.paths, runner: RecordingRunner(), runtimes: store, volumes: FakeVolumes())
        let prefix = try service.createPrefix(name: "Recreated", runtime: runtime, runnerTarget: "x64")
        let result = box.paths.logs.appendingPathComponent("managed.json")
        let args = RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                                                 program: .appKey("architecture"), arguments: [], result: result)
        defer { _ = try? client.stop(prefix: prefix.directory, target: "x64", force: true) }
        let output = try client.query(args, in: prefix.directory, timeout: 180)
        XCTAssertFalse(output.timedOut)
        XCTAssertEqual(output.status, 0, String(output.stderr.suffix(1024)))
        XCTAssertEqual(RunnerResult.read(from: result)?.status, "exited")
        XCTAssertTrue(String(decoding: output.stdout, as: UTF8.self).contains("fex-x64-guest: PASS result=0"))
        XCTAssertTrue(try client.running(prefix: prefix.directory).isEmpty)
    }
}
