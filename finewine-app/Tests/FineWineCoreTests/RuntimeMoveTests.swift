// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class RuntimeMoveTests: XCTestCase {
    private var root: URL!
    private var paths: FineWinePaths!
    private let fm = FileManager.default
    private let volumes = FakeVolumes()
    private let id = RuntimeStore.fexRunnerID
    private let uuid = "TEST-DRIVE"
    private var disk: VolumeInfo {
        VolumeInfo(root: root.appendingPathComponent("模拟磁盘", isDirectory: true), uuid: uuid,
                   name: "Test", fileSystem: "apfs", isInternal: false)
    }
    private var destination: URL { RuntimeStore.runtimesFolder(on: disk).appendingPathComponent(id, isDirectory: true) }
    private var drives: PrefixDriveStore { PrefixDriveStore(paths: paths, volumes: volumes) }
    private var ran: URL { root.appendingPathComponent("must-not-execute") }

    override func setUpWithError() throws {
        // Use the same /private spelling as FileManager directory listings.
        root = realTemporaryDirectory()
            .appendingPathComponent("runtime-move-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { [root] in if let root { try FileManager.default.removeItem(at: root) } }
        paths = FineWinePaths(root: root.appendingPathComponent("Support", isDirectory: true),
                              shortcuts: root.appendingPathComponent("Shortcuts", isDirectory: true))
        try paths.ensureDirectories()
        volumes.list = [disk]
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func impostor(in folder: URL, kind: WineRuntime.Kind) throws -> WineRuntime {
        var manifest = RuntimeManifest(id: id, name: "FEX", version: "1", wineVersion: "", formatVersion: 3, root: folder.path)
        manifest.kind = "runner"; manifest.runnerProtocol = 1; manifest.runner = "runner.py"
        try write(folder.path, to: folder.appendingPathComponent(FEXRuntimeMaintenance.marker))
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent(RuntimeStore.manifestName))
        let runner = folder.appendingPathComponent("runner.py")
        try write("#!/bin/sh\ntouch '\(ran.path)'\n", to: runner)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runner.path)
        return WineRuntime(manifest: manifest, root: folder, kind: kind)
    }

    func testExternalRegistrationAndCopiedMarkerAreNotDeletePermission() throws {
        try drives.use(disk)
        let store = RuntimeStore(paths: paths, bundledRoot: nil, volumes: volumes)
        let external = try impostor(in: destination, kind: .external)
        let registration = try JSONEncoder().encode([destination.path])
        try registration.write(to: paths.externalRuntimes)
        XCTAssertEqual(store.runtime(id: id), external)
        XCTAssertTrue(store.fexMoveDestinations(for: external).isEmpty)
        XCTAssertThrowsError(try store.move(runtime: external, to: .thisMac))
        XCTAssertThrowsError(try store.move(runtime: external, to: store.managedFEXFolder))
        XCTAssertThrowsError(try store.move(runtime: external, to: .customFolder(paths.runtimes)))
        XCTAssertEqual(try Data(contentsOf: paths.externalRuntimes), registration)
        XCTAssertFalse(fm.fileExists(atPath: store.managedFEXFolder.path))
        XCTAssertFalse(fm.fileExists(atPath: ran.path))
        try store.removeExternal(destination)
        XCTAssertTrue(fm.fileExists(atPath: destination.appendingPathComponent("runner.py").path))
    }

    func testNoMoveToUnregisteredAmbiguousOrRedirectedStorage() throws {
        let store = RuntimeStore(paths: paths, bundledRoot: nil, volumes: volumes)
        let local = try impostor(in: store.managedFEXFolder, kind: .managed)
        func refuse() {
            XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
            XCTAssertTrue(store.fexMoveDestinations(for: local).isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: destination.path))
            XCTAssertFalse(fm.fileExists(atPath: ran.path))
        }
        refuse()
        XCTAssertFalse(fm.fileExists(atPath: disk.root.path))
        try drives.use(disk)
        volumes.list = []; refuse()
        volumes.list = [disk, disk]; refuse()
        volumes.list = [disk]; volumes.list[0].isLocal = false; refuse()
        volumes.list[0].isLocal = true; volumes.list[0].fileSystem = "exfat"; refuse()
        volumes.list = [disk]
        let marker = disk.root.appendingPathComponent("FineWine/\(PrefixDriveStore.markerName)")
        try write(#"{"volume":"other"}"#, to: marker); refuse()
        try fm.removeItem(at: marker)
        try drives.use(disk)
        let unknown = root.appendingPathComponent("untouched")
        try write("safe", to: unknown.appendingPathComponent("mine"))
        try fm.createSymbolicLink(at: destination.deletingLastPathComponent(), withDestinationURL: unknown)
        refuse()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: unknown.path), ["mine"])
        XCTAssertThrowsError(try store.move(runtime: local, to: unknown))
        XCTAssertThrowsError(try store.move(runtime: local, to: .customFolder(unknown)))
        XCTAssertEqual(store.runtime(id: id), local)
    }

    func testOrdinaryWineStillMovesToCustomFolder() throws {
        let store = RuntimeStore(paths: paths, bundledRoot: nil, volumes: volumes)
        let source = try wineFolder()
        let runtime = try store.installManaged(from: source)
        let custom = root.appendingPathComponent("Custom")
        let result = try store.move(runtime: runtime, to: .customFolder(custom))
        XCTAssertEqual(result.kind, .external)
        XCTAssertEqual(store.externalPaths(), [custom.appendingPathComponent("wine").path])
        XCTAssertFalse(fm.fileExists(atPath: runtime.folder.path))
        XCTAssertEqual(store.runtime(id: runtime.id), result)
    }

    private func wineFolder() throws -> URL {
        let source = root.appendingPathComponent("Test Wine", isDirectory: true)
        for name in ["wine", "wineserver"] {
            let url = source.appendingPathComponent("bin/" + name)
            try write("stand-in", to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try fm.createDirectory(at: source.appendingPathComponent("lib/wine"), withIntermediateDirectories: true)
        let manifest = RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12")
        try JSONEncoder().encode(manifest).write(to: source.appendingPathComponent(RuntimeStore.manifestName))
        return source
    }

    private func signedStore() throws -> RuntimeStore {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_FEX_X64"] else {
            throw XCTSkip("Set FINEWINE_TEST_FEX_X64 to the trusted, signed dual app’s FEX runtime.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let runner = url.lastPathComponent == RuntimeStore.manifestName ? url.deletingLastPathComponent() : url
        let wine = runner.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runtime")
        let store = RuntimeStore(paths: paths, bundledRoot: wine, volumes: volumes)
        guard store.bundledFEXRuntime?.folder.path == runner.path else {
            throw XCTSkip("The supplied runtime is not the companion in a dual app.")
        }
        return store
    }

    private func assertBusy(_ runtime: WineRuntime, store: RuntimeStore, place: RuntimePlace) throws {
        let lock = try DarwinFEXLocalDirectory(runtime.folder)
        XCTAssertEqual(flock(lock.fd, LOCK_SH | LOCK_NB), 0)
        defer { flock(lock.fd, LOCK_UN) }
        XCTAssertThrowsError(try store.move(runtime: runtime, to: place)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("runtime.fex_in_use")))
        }
        XCTAssertEqual(store.runtime(id: id), runtime)
    }

    /// Inject a cancellation or unplug at publication or registration. No
    /// polling, timing assumptions, or changes to real volumes.
    private struct ChangingVolumes: VolumeProviding, @unchecked Sendable {
        let base: FakeVolumes
        let connected: () -> Bool
        func mounted() -> [VolumeInfo] { connected() ? base.mounted() : [] }
        func volume(containing url: URL) -> VolumeInfo? { base.volume(containing: url) }
    }

    func testLateCancellationAndUnplugRollBackBeforeRetiringSource() throws {
        let store = try signedStore()
        let companion = try XCTUnwrap(store.bundledFEXRuntime)
        try drives.use(disk)
        let local = try store.installFEX(from: companion.folder)
        let corrupt = Data("not a registry".utf8)
        try corrupt.write(to: paths.externalRuntimes)
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
        XCTAssertEqual(try Data(contentsOf: paths.externalRuntimes), corrupt)
        try fm.removeItem(at: paths.externalRuntimes)
        for unplug in [false, true] {
            let previous = Data("[  ]\n".utf8)
            if unplug { try previous.write(to: paths.externalRuntimes) }
            let progress = CopyProgress()
            var reachedPublication = false
            let simulated = ChangingVolumes(base: volumes) { [self] in
                guard fm.fileExists(atPath: destination.path), store.externalPaths().contains(destination.path) else { return true }
                reachedPublication = true
                if !unplug { progress.cancel() }
                return !unplug
            }
            XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), volumes: simulated, progress: progress)) {
                if !unplug { XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage) }
            }
            XCTAssertTrue(reachedPublication)
            XCTAssertEqual(store.runtime(id: id), local)
            XCTAssertEqual(store.externalPaths(), [])
            if unplug { XCTAssertEqual(try Data(contentsOf: paths.externalRuntimes), previous) }
            else { XCTAssertFalse(fm.fileExists(atPath: paths.externalRuntimes.path)) }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.runtimes.path), [id])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), [])
            XCTAssertEqual(store.fexMoveDestinations(for: local), [.drive(uuid)])
        }
    }

    func testSignedRoundTripKeepsIdentityRegistrationAndPrefixes() throws {
        let store = try signedStore()
        let companion = try XCTUnwrap(store.bundledFEXRuntime)
        let original = try Data(contentsOf: companion.folder.appendingPathComponent(RuntimeStore.manifestName))
        try drives.use(disk)
        let unrelated = try store.addExternal(wineFolder()).folder
        let prefix = paths.prefixes.appendingPathComponent("Example/prefix.json")
        try write("unchanged", to: prefix)
        XCTAssertThrowsError(try store.move(runtime: companion, to: .drive(uuid)))
        let local = try store.installFEX(from: companion.folder)
        XCTAssertEqual(store.fexMoveDestinations(for: local), [.drive(uuid)])
        try assertBusy(local, store: store, place: .drive(uuid))
        let cancel = CopyProgress(); cancel.cancel()
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid), progress: cancel))
        let unknown = destination.appendingPathComponent("never-overwrite")
        try write("mine", to: unknown)
        XCTAssertTrue(store.fexMoveDestinations(for: local).isEmpty)
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
        XCTAssertEqual(try Data(contentsOf: unknown), Data("mine".utf8))
        try fm.removeItem(at: destination)
        let extra = local.folder.appendingPathComponent("not-runtime-data")
        try write("mine", to: extra)
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
        XCTAssertEqual(try Data(contentsOf: extra), Data("mine".utf8))
        try fm.removeItem(at: extra)
        XCTAssertEqual(store.externalPaths(), [unrelated.path])

        let precommit = root.appendingPathComponent("precommit")
        try FolderCopy.copy(local.folder, to: precommit)

        let progress = CopyProgress()
        let moved = try store.move(runtime: local, to: .drive(uuid), volumes: volumes, progress: progress)
        XCTAssertGreaterThan(progress.copiedBytes, 0)
        XCTAssertEqual(moved.kind, .external)
        XCTAssertEqual(moved.folder, destination)
        XCTAssertEqual(moved.manifest.root, destination.path)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(FEXRuntimeMaintenance.marker)), Data(destination.path.utf8))
        XCTAssertFalse(fm.fileExists(atPath: local.folder.path))
        XCTAssertEqual(store.list().filter { $0.id == id }, [moved])
        XCTAssertEqual(store.externalPaths(), [unrelated.path, destination.path])
        XCTAssertEqual(moved.runnerHello, companion.runnerHello)
        XCTAssertEqual(try moved.runnerClient?.targets().map(\.id), ["x64"])
        XCTAssertEqual(store.fexMoveDestinations(for: moved), [.thisMac])
        XCTAssertThrowsError(try store.move(runtime: local, to: .drive(uuid)))
        XCTAssertThrowsError(try store.move(runtime: moved, to: .drive(uuid)))
        try assertBusy(moved, store: store, place: .thisMac)

        let runner = destination.appendingPathComponent("runner.py")
        let signed = try Data(contentsOf: runner)
        try write("#!/bin/sh\ntouch '\(ran.path)'\n", to: runner)
        XCTAssertEqual(store.runtime(id: id), companion)
        XCTAssertThrowsError(try store.move(runtime: moved, to: .thisMac))
        XCTAssertFalse(fm.fileExists(atPath: ran.path))
        try signed.write(to: runner)
        XCTAssertEqual(store.runtime(id: id), moved)

        // Recreate the committed-registration / not-yet-retired crash window.
        // Retrying may reuse only the exact published inode, not a lookalike.
        let identity = try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(destination))
        try fm.moveItem(at: precommit, to: local.folder)
        XCTAssertEqual(store.runtime(id: id), local)
        XCTAssertEqual(try store.move(runtime: local, to: destination), moved)
        XCTAssertEqual(try DarwinFEXPlacement.Identity(DarwinFEXLocalDirectory(destination)), identity)
        XCTAssertEqual(store.externalPaths(), [unrelated.path, destination.path])

        // A missing drive, or a different folder at the same path, must not
        // acquire authority from a stale path in external-runtimes.json.
        volumes.list = []
        XCTAssertEqual(store.runtime(id: id), companion)
        XCTAssertThrowsError(try store.move(runtime: moved, to: .thisMac))
        XCTAssertThrowsError(try store.installFEX(from: companion.folder))
        XCTAssertEqual(store.externalPaths(), [unrelated.path, destination.path])
        volumes.list = [disk]
        let aside = root.appendingPathComponent("aside")
        try fm.moveItem(at: destination, to: aside)
        _ = try impostor(in: destination, kind: .external)
        XCTAssertEqual(store.runtime(id: id), companion)
        XCTAssertThrowsError(try store.move(runtime: moved, to: .thisMac))
        XCTAssertFalse(fm.fileExists(atPath: ran.path))
        try fm.removeItem(at: destination)
        try fm.moveItem(at: aside, to: destination)

        let reopened = try signedStore()
        let registration = try Data(contentsOf: paths.externalRuntimes)
        var unplugged = false
        let dropping = ChangingVolumes(base: volumes) { [self] in
            if fm.fileExists(atPath: local.folder.path) && !reopened.externalPaths().contains(destination.path) {
                unplugged = true
            }
            return !unplugged
        }
        XCTAssertThrowsError(try reopened.move(runtime: moved, to: .thisMac, volumes: dropping))
        XCTAssertTrue(unplugged)
        XCTAssertFalse(fm.fileExists(atPath: local.folder.path))
        XCTAssertEqual(try Data(contentsOf: paths.externalRuntimes), registration)
        XCTAssertEqual(reopened.runtime(id: id), moved)
        let restored = try reopened.move(runtime: moved, to: store.managedFEXFolder)
        XCTAssertEqual(restored, local)
        XCTAssertEqual(reopened.list().filter { $0.id == id }, [local])
        XCTAssertEqual(reopened.externalPaths(), [unrelated.path])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.runtimes.path), [id])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), [])
        XCTAssertEqual(try Data(contentsOf: local.folder.appendingPathComponent(FEXRuntimeMaintenance.marker)), Data(local.folder.path.utf8))
        XCTAssertEqual(try Data(contentsOf: prefix), Data("unchanged".utf8))
        XCTAssertEqual(try Data(contentsOf: companion.folder.appendingPathComponent(RuntimeStore.manifestName)), original)
        XCTAssertEqual(try restored.runnerClient?.targets().map(\.id), ["x64"])
    }
}
