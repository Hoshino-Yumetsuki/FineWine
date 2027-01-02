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

    func testLegacyManifestDoesNotAuthorizeDeletingOtherFiles() throws {
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        let fake = FakeRunner(in: box)
        let folder = fake.install(in: box, id: id)
        let other = folder.appendingPathComponent("unrelated")
        box.write("mine", to: other)
        XCTAssertThrowsError(try store.removeManaged(id: id))
        XCTAssertEqual(try Data(contentsOf: other), Data("mine".utf8))
        try fm.removeItem(at: other)
        try store.removeManaged(id: id)
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertTrue(fm.fileExists(atPath: fake.executable.path))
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

    // Exercise the real signature, copy, publication and rollback paths without
    // a packaged app, a mounted drive, a guest or a test-only trust bypass.
    private let volumes = FakeVolumes()
    private let uuid = "TEST-FEX"
    private var disk: VolumeInfo {
        VolumeInfo(root: box.root.appendingPathComponent("Disk", isDirectory: true), uuid: uuid,
                   name: "Disk", fileSystem: "apfs", isInternal: false)
    }
    private var external: URL { RuntimeStore.runtimesFolder(on: disk).appendingPathComponent(id, isDirectory: true) }
    private var receipt: URL { box.paths.runtimes.appendingPathComponent(".finewine-fex-location") }

    private func installed() throws -> (RuntimeStore, WineRuntime) {
        let app = box.root.appendingPathComponent("Fixture.app")
        let contents = app.appendingPathComponent("Contents")
        let wine = contents.appendingPathComponent("Resources/Runtime", isDirectory: true)
        box.makeRuntime(at: wine, manifest: RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12"))
        let runner = contents.appendingPathComponent("Resources/Runners/\(id)", isDirectory: true)
        let plist = ["CFBundleIdentifier": "test.finewine.fixture", "CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL"]
        box.write(try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
                  to: contents.appendingPathComponent("Info.plist"))
        box.write(#"{"formatVersion":3,"id":"\#(id)","kind":"runner","runnerProtocol":1,"runner":"runner.py"}"#,
                  to: runner.appendingPathComponent(RuntimeStore.manifestName))
        let script = runner.appendingPathComponent("runner.py")
        box.write("""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":1,"runner":"\(id)","features":["fex.darwin.v1","fex.display.v1"]}' ;;
          targets) echo '{"targets":[{"id":"x64","name":"x64"}]}' ;;
          *) exit 1 ;;
        esac
        """, to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        box.write("pass\n", to: runner.appendingPathComponent("verify-images.py"))
        let stub = URL(fileURLWithPath: "/usr/bin/true")
        for file in [contents.appendingPathComponent("MacOS/Fixture")] + [
            "FineWine FEX Display.app", "bin/fexdarwin-run", "bin/FineWineRunnerPlan", "graphics/bin/virgl_test_server",
            "graphics/libexec/virgl_render_server", "graphics/dxmt-native.framework/Versions/A/dxmt-native", "graphics/lib/test.dylib"
        ].map({ runner.appendingPathComponent($0) }) {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: stub, to: file)
        }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        volumes.list = [disk]
        try PrefixDriveStore(paths: box.paths, volumes: volumes).use(disk)
        let store = RuntimeStore(paths: box.paths, bundledRoot: wine, volumes: volumes)
        return (store, try store.installFEX(from: runner))
    }

    private struct ChangingVolumes: VolumeProviding, @unchecked Sendable {
        let base: FakeVolumes
        let check: () throws -> Void
        func mounted() -> [VolumeInfo] { XCTAssertNoThrow(try check()); return base.mounted() }
        func volume(containing url: URL) -> VolumeInfo? { base.volume(containing: url) }
    }

    func testLateCancellationRestoresBothMetadataFilesInEitherDirection() throws {
        let (store, local) = try installed()
        func cancel(_ source: WineRuntime, to place: RuntimePlace) {
            let progress = CopyProgress()
            let changing = ChangingVolumes(base: volumes) { [self] in
                if fm.fileExists(atPath: local.folder.path), fm.fileExists(atPath: external.path),
                   store.externalPaths().contains(external.path) == (place != .thisMac) { progress.cancel() }
            }
            XCTAssertThrowsError(try store.move(runtime: source, to: place, volumes: changing, progress: progress)) {
                XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage)
            }
            XCTAssertTrue(progress.isCancelled)
            XCTAssertEqual(store.runtime(id: id), source)
        }
        cancel(local, to: .drive(uuid))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.externalRuntimes.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.runtimes.path), [id])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.deletingLastPathComponent().path), [])

        let moved = try store.move(runtime: local, to: .drive(uuid))
        let saved = try Data(contentsOf: receipt)
        let previous = try Data(contentsOf: box.paths.externalRuntimes) + Data("\n".utf8)
        try previous.write(to: box.paths.externalRuntimes)
        cancel(moved, to: .thisMac)
        XCTAssertEqual(try Data(contentsOf: box.paths.externalRuntimes), previous)
        XCTAssertEqual(try Data(contentsOf: receipt), saved)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.runtimes.path), [receipt.lastPathComponent])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.deletingLastPathComponent().path), [id])
    }

    func testFailedRegistrySwapRestoresPriorReceiptInsteadOfForgettingIt() throws {
        let (store, local) = try installed()
        let moved = try store.move(runtime: local, to: .drive(uuid))
        let previous = try Data(contentsOf: receipt) + Data("\n".utf8)
        XCTAssertEqual(try store.move(runtime: moved, to: .thisMac), local)
        // A receipt alone can survive a crash before publication. Fail the
        // registry rename, without blocking rollback in its Runtimes child.
        try previous.write(to: receipt)
        let registry = Data("[  ]\n".utf8)
        try registry.write(to: box.paths.externalRuntimes)
        var blocked = false
        defer { chmod(box.paths.root.path, 0o700) }
        let changing = ChangingVolumes(base: volumes) { [self] in
            guard !blocked, fm.fileExists(atPath: external.path) else { return }
            blocked = chmod(box.paths.root.path, 0o500) == 0
        }
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), volumes: changing))
        XCTAssertTrue(blocked)
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertFalse(fm.fileExists(atPath: external.path))
        XCTAssertEqual(try Data(contentsOf: receipt), previous)
        XCTAssertEqual(try Data(contentsOf: box.paths.externalRuntimes), registry)
    }

    func testRollbackNeverUnlinksAReplacementReceiptForTheSamePath() throws {
        let (store, local) = try installed()
        var replacement: Data?
        let changing = ChangingVolumes(base: volumes) { [self] in
            guard replacement == nil, fm.fileExists(atPath: external.path) else { return }
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any])
            fields["uuid"] = "other"
            let edited = try JSONSerialization.data(withJSONObject: fields)
            try edited.write(to: receipt, options: .atomic)
            replacement = edited
        }
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), volumes: changing))
        XCTAssertNotNil(replacement)
        XCTAssertEqual(try Data(contentsOf: receipt), replacement)
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertFalse(fm.fileExists(atPath: external.path))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.externalRuntimes.path))
    }

    func testUnexpectedFileInPublishedCopyIsNotCommittedOrSweptByRollback() throws {
        let (store, local) = try installed()
        let extra = external.appendingPathComponent("unrelated")
        let changing = ChangingVolumes(base: volumes) { [self] in
            if store.externalPaths().contains(external.path) { box.write("mine", to: extra) }
        }
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), volumes: changing))
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertEqual(try Data(contentsOf: extra), Data("mine".utf8))
        XCTAssertTrue(fm.fileExists(atPath: receipt.path))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.externalRuntimes.path))
        try fm.removeItem(at: extra)
        XCTAssertEqual(try store.move(runtime: local, to: external).folder, external)
    }

    func testRegistryReplacementBeforeRetirementKeepsSourceAndCanRetry() throws {
        let (store, local) = try installed()
        let other = box.root.appendingPathComponent("Other").path
        let edited = try JSONEncoder().encode([other])
        var published: DarwinFEXPlacement.Identity?
        let changing = ChangingVolumes(base: volumes) { [self] in
            guard published == nil, store.externalPaths() == [external.path] else { return }
            published = try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(external))
            box.write(edited, to: box.paths.externalRuntimes)
        }
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), volumes: changing))
        XCTAssertNotNil(published)
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertEqual(try Data(contentsOf: box.paths.externalRuntimes), edited)
        XCTAssertThrowsError(try store.removeManaged(id: id))
        let moved = try store.move(runtime: local, to: .drive(uuid))
        XCTAssertEqual(try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(moved.folder)), published)
        XCTAssertEqual(store.externalPaths(), [other, external.path])
    }

    func testReturnAfterDisconnectReusesOnlyOurPublishedLocalDirectory() throws {
        let (store, local) = try installed()
        let moved = try store.move(runtime: local, to: .drive(uuid))
        let unplugged = box.root.appendingPathComponent("Offline")
        let changing = ChangingVolumes(base: volumes) { [self] in
            guard !volumes.list.isEmpty, fm.fileExists(atPath: local.folder.path), store.externalPaths().isEmpty else { return }
            volumes.list = []
            try fm.moveItem(at: disk.root, to: unplugged)
        }
        XCTAssertThrowsError(try store.move(runtime: moved, to: .thisMac, volumes: changing))
        XCTAssertTrue(volumes.list.isEmpty)
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertTrue(store.fexMoveDestinations(for: local).isEmpty)
        let pending = try Data(contentsOf: receipt)
        let original = try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(local.folder))
        try fm.moveItem(at: unplugged, to: disk.root)
        volumes.list = [disk]
        let aside = box.root.appendingPathComponent("Original")
        try fm.moveItem(at: local.folder, to: aside)
        try FolderCopy.copy(aside, to: local.folder)
        XCTAssertTrue(store.fexMoveDestinations(for: local).isEmpty)
        XCTAssertThrowsError(try store.move(runtime: local, to: .thisMac))
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
        XCTAssertTrue(fm.fileExists(atPath: external.path))
        try fm.removeItem(at: local.folder)
        try fm.moveItem(at: aside, to: local.folder)
        XCTAssertEqual(store.fexMoveDestinations(for: local), [.thisMac])
        XCTAssertEqual(try store.move(runtime: local, to: .thisMac), local)
        XCTAssertEqual(try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(local.folder)), original)
        XCTAssertEqual(store.externalPaths(), [])
        XCTAssertFalse(fm.fileExists(atPath: external.path))
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))

        // A crash after retirement but before unlinking the receipt needs no copy.
        try pending.write(to: receipt)
        XCTAssertEqual(try store.move(runtime: local, to: local.folder), local)
        XCTAssertEqual(try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(local.folder)), original)
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))
        XCTAssertEqual(store.fexMoveDestinations(for: local), [.drive(uuid)])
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
