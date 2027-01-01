// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

/// Only temporary metadata folders. No installed runtime, user HOME or runner is needed.
final class FEXPrefixDirectoryTests: XCTestCase {
    private let sandbox = Sandbox()
    private let volumes = FakeVolumes()
    private var store: PrefixStore { PrefixStore(paths: sandbox.paths, volumes: volumes) }
    private let fm = FileManager.default

    private func makeFEX() throws -> Prefix {
        var prefix = try store.create(name: "Original", runtimeID: RuntimeStore.fexRunnerID)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.programs = [Program(name: "App", windowsPath: #"C:\App.exe"#)]
        try store.save(prefix)
        return prefix
    }

    private func refused<T>(_ operation: @autoclosure () throws -> T,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertTrue(error is FineWineError, "\(error)", file: file, line: line)
        }
    }

    private func isolatedService(_ recorder: RecordingRunner) -> PrefixService {
        let wine = sandbox.makeRuntime(manifest: RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12"))
        let runtimes = RuntimeStore(paths: sandbox.paths, bundledRoot: wine, volumes: volumes)
        var service = PrefixService(paths: sandbox.paths, runner: recorder, runtimes: runtimes, volumes: volumes)
        service.findProcesses = { _ in XCTFail("Unexpected process lookup"); return [] }
        service.commandsOfProcesses = { _ in XCTFail("Unexpected command lookup"); return [] }
        service.endProcess = { _ in XCTFail("Unexpected TERM") }
        service.killProcess = { _ in XCTFail("Unexpected KILL") }
        return service
    }

    func testServiceRefusesBeforeRunnerStopOrShortcutAndGLDirectCleanup() throws {
        let recorder = RecordingRunner()
        let service = isolatedService(recorder)
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"\#(RuntimeStore.fexRunnerID)","features":["fex.darwin.v1"]}"#)
        fake.install(in: sandbox, id: RuntimeStore.fexRunnerID)
        let prefix = try makeFEX()
        let program = try XCTUnwrap(prefix.metadata.programs.first)
        let shortcut = try service.shortcuts.build(for: program, in: prefix, icon: nil)
        let dll = sandbox.root.appendingPathComponent("External/opengl32.dll")
        sandbox.write("placed", to: dll)
        let placement = GLDirect.Placement(programID: program.id,
                                           windowsPath: "Z:" + dll.path.replacingOccurrences(of: "/", with: "\\"),
                                           sha256: try XCTUnwrap(GLDirect.sha256(of: dll)))
        try GLDirect.savePlacements([placement], inPrefix: prefix.directory)
        RunnerProcesses.shared.add(Int32.max, name: "Stand-in", prefix: prefix.directory)
        defer { RunnerProcesses.shared.remove(Int32.max, prefix: prefix.directory) }

        refused(try service.duplicatePrefix(prefix, as: "Copy"))
        refused(try service.deletePrefix(prefix))
        XCTAssertTrue(fake.calls().isEmpty, "Refusal must precede runner hello and stop --force")
        XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
        XCTAssertEqual(service.shortcuts.list().map { $0.url.path }, [shortcut.path])
        XCTAssertEqual(GLDirect.placements(inPrefix: prefix.directory), [placement])
        XCTAssertEqual(try Data(contentsOf: dll), Data("placed".utf8))
        XCTAssertEqual(store.list(), [prefix])
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
    }

    func testServiceChecksDiskBeforeActingOnStaleWineHandle() throws {
        let recorder = RecordingRunner()
        let service = isolatedService(recorder)
        let wine = try store.create(name: "Original", runtimeID: "wine")
        let snapshot = try store.takeSnapshot(of: wine)
        var fex = wine
        fex.metadata.runtimeID = RuntimeStore.fexRunnerID // No target, no installed runner.
        try store.save(fex)
        let destination = sandbox.root.appendingPathComponent("Destination")
        let progress = CopyProgress()
        for handle in [wine, fex] {
            refused(try service.movePrefix(handle, to: .customFolder(destination), progress: progress))
            refused(try service.takeSnapshot(of: handle, progress: progress))
            refused(try service.restoreSnapshot(snapshot, over: handle, keepingCurrent: true, progress: progress,
                                                stage: { _ in XCTFail("Restore must not start a backup") }))
            refused(try service.duplicatePrefix(handle, as: "Copy"))
            refused(try service.deletePrefix(handle))
            XCTAssertFalse(service.wineAheadGate.isHeld(handle.id))
        }
        XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
        XCTAssertEqual(progress.totalBytes, 0)
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
        XCTAssertEqual(store.snapshots().map(\.id), [snapshot.id])
        XCTAssertEqual(store.list(), [fex])
    }

    func testRestorePreflightsSourceBeforeStoppingWineOrKeepingCurrent() throws {
        let recorder = RecordingRunner()
        var service = isolatedService(recorder)
        let wine = try store.create(name: "Wine", runtimeID: "wine")
        let snapshot = try store.takeSnapshot(of: wine)
        let marker = wine.directory.appendingPathComponent("current.txt")
        sandbox.write("keep", to: marker)

        func assertRejected(_ source: PrefixSnapshot) throws {
            let progress = CopyProgress()
            refused(try service.restoreSnapshot(source, over: wine, keepingCurrent: true, progress: progress,
                                                stage: { _ in XCTFail("Invalid source reached a restore stage") }))
            XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
            XCTAssertEqual(store.snapshots().map(\.id), [snapshot.id])
            XCTAssertEqual(progress.totalBytes, 0)
            XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
            XCTAssertFalse(service.wineAheadGate.isHeld(wine.id))
        }

        var wrongHeader = snapshot
        wrongHeader.prefixID = UUID()
        try assertRejected(wrongHeader)
        let saved = try XCTUnwrap(store.load(directory: snapshot.contents))
        var other = saved
        other.metadata.id = UUID()
        try store.save(other)
        try assertRejected(snapshot)
        var legacy = saved
        legacy.metadata.runtimeID = RuntimeStore.fexRunnerID
        try store.save(legacy)
        try assertRejected(snapshot) // Same ID, stale Wine listing, FEX contents.

        // Only the matching Wine source may stop Wine and preserve the current files.
        try store.save(saved)
        service.findProcesses = { _ in [] }
        service.commandsOfProcesses = { _ in [] }
        let restored = try service.restoreSnapshot(snapshot, over: wine, keepingCurrent: true)
        XCTAssertEqual(recorder.ran.map(\.arguments), [["-k"]])
        let kept = try XCTUnwrap(restored.kept)
        XCTAssertEqual(try Data(contentsOf: kept.contents.appendingPathComponent("current.txt")), Data("keep".utf8))
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertEqual(restored.prefix.id, wine.id)
    }

    func testServiceRefusesChangedOrUnreadableIdentityBeforeWineShutdown() throws {
        let recorder = RecordingRunner()
        let service = isolatedService(recorder)
        let wine = try store.create(name: "Original", runtimeID: "wine")
        let file = wine.directory.appendingPathComponent(PrefixStore.metadataName)
        var replacement = wine
        replacement.metadata.id = UUID()
        var changedRuntime = wine
        changedRuntime.metadata.runtimeID = "other-runner"
        var changedTarget = wine
        changedTarget.metadata.runnerTarget = RuntimeStore.fexTarget
        for stored in [replacement, changedRuntime, changedTarget, nil] as [Prefix?] {
            if let stored { try store.save(stored) } else { sandbox.write("{", to: file) }
            let data = try Data(contentsOf: file)
            refused(try service.duplicatePrefix(wine, as: "Copy"))
            refused(try service.takeSnapshot(of: wine))
            refused(try service.deletePrefix(wine))
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertFalse(service.wineAheadGate.isHeld(wine.id))
        }
        XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
    }

    func testRenameOnlyChangesDisplayName() throws {
        let prefix = try makeFEX()
        var stale = prefix
        stale.metadata.runnerTarget = nil
        stale.metadata.programs = []
        let renamed = try store.rename(stale, to: "  New name  ")
        var expected = prefix
        expected.metadata.name = "New name"
        XCTAssertEqual(renamed, expected)
        stale.metadata.id = UUID()
        refused(try store.rename(stale, to: "Wrong owner"))
        XCTAssertEqual(store.list(), [expected])
    }

    func testRefusesCopyBothMovePathsSnapshotAndDeletionBeforeTouchingFiles() throws {
        let prefix = try makeFEX()
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let before = try Data(contentsOf: metadata)
        let local = sandbox.root.appendingPathComponent("Local", isDirectory: true)
        let external = sandbox.root.appendingPathComponent("External", isDirectory: true)
        volumes.list = [VolumeInfo(root: sandbox.root, uuid: "A", name: "A", fileSystem: "apfs", isInternal: true),
                        VolumeInfo(root: external, uuid: "B", name: "B", fileSystem: "apfs", isInternal: false)]
        let progress = CopyProgress()
        XCTAssertTrue(prefix.isFEXMetadataPrefix)
        refused(try store.requireDirectoryOperation(prefix))
        refused(try store.duplicate(prefix, as: "Copy"))
        for destination in [local, external] {
            refused(try store.move(prefix, to: .customFolder(destination), progress: progress))
            XCTAssertFalse(fm.fileExists(atPath: destination.path))
        }
        refused(try store.takeSnapshot(of: prefix, progress: progress))
        refused(try store.delete(prefix))
        XCTAssertEqual(progress.totalBytes, 0)
        let snapshots = try XCTUnwrap(store.snapshotsFolder(for: .thisMac))
        XCTAssertFalse(fm.fileExists(atPath: snapshots.path))
        XCTAssertEqual(try Data(contentsOf: metadata), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: sandbox.paths.prefixes.path), [prefix.directory.lastPathComponent])
    }

    func testStaleCallerAndMissingTargetCannotBypassTheGuard() throws {
        let prefix = try store.create(name: "Missing target", runtimeID: RuntimeStore.fexRunnerID)
        XCTAssertNil(prefix.metadata.runnerTarget)
        refused(try store.requireDirectoryOperation(prefix))
        var stale = prefix
        stale.metadata.runtimeID = "another-runner"
        refused(try store.duplicate(stale, as: "Copy"))
        refused(try store.takeSnapshot(of: stale))
        refused(try store.delete(stale))
        XCTAssertEqual(store.list(), [prefix])
        // A readable runtime ID is sufficient even if the settings no longer decode.
        let file = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        sandbox.write(#"{"runtimeID":"\#(RuntimeStore.fexRunnerID)"}"#, to: file)
        XCTAssertNil(store.load(directory: prefix.directory))
        refused(try store.delete(stale))
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    func testRestoreChecksBothTheSavedFolderAndTheDestination() throws {
        let wine = try store.create(name: "Wine", runtimeID: "wine")
        let snapshot = try store.takeSnapshot(of: wine)
        let marker = wine.directory.appendingPathComponent("keep")
        sandbox.write("current", to: marker)
        var fex = wine
        fex.metadata.runtimeID = RuntimeStore.fexRunnerID
        fex.metadata.runnerTarget = RuntimeStore.fexTarget
        let progress = CopyProgress()
        // Same UUID: a Wine snapshot cannot replace FEX, even via an old Wine handle.
        refused(try store.restore(snapshot, over: fex, progress: progress))
        try store.save(fex)
        refused(try store.restore(snapshot, over: wine, progress: progress))
        XCTAssertEqual(store.list(), [fex])
        try store.save(wine)

        // Simulate a legacy metadata-only backup. Its header and the original list entry
        // still look like Wine. Neither restore route may rely on those hints.
        fex.directory = snapshot.contents
        try store.save(fex)
        XCTAssertFalse(snapshot.isFEXMetadataOnly)
        XCTAssertTrue(try XCTUnwrap(store.snapshots().first).isFEXMetadataOnly)
        refused(try store.restorablePrefix(in: snapshot))
        refused(try store.restore(snapshot, over: wine, progress: progress))
        refused(try store.restoreAsNew(snapshot, name: "Recovered", progress: progress))
        XCTAssertEqual(progress.totalBytes, 0)
        XCTAssertEqual(try Data(contentsOf: marker), Data("current".utf8))
        XCTAssertEqual(store.list(), [wine])
        XCTAssertEqual(store.load(directory: snapshot.contents)?.metadata, fex.metadata)
    }

    func testInterruptedMetadataCopiesAreLeftAlone() throws {
        let prefix = try makeFEX()
        let wine = try store.create(name: "Wine", runtimeID: "wine")
        let snapshot = try store.takeSnapshot(of: wine)
        let root = try XCTUnwrap(store.snapshotsFolder(for: .thisMac))
        let folders = [sandbox.paths.prefixes.appendingPathComponent(".leaving-" + wine.directory.lastPathComponent),
                       sandbox.paths.prefixes.appendingPathComponent(".copying-new"),
                       root.appendingPathComponent("group/.copying-snapshot/Prefix")]
        for folder in folders {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try store.save(Prefix(metadata: prefix.metadata, directory: folder))
        }
        store.recoverInterruptedWork()
        refused(try store.restore(snapshot, over: wine))
        for folder in folders { XCTAssertEqual(store.load(directory: folder)?.id, prefix.id) }
        XCTAssertEqual(store.list(), [prefix, wine])
    }

    func testWineAndOtherRunnersKeepDirectoryOperationsEvenWithAnX64Target() throws {
        let recorder = RecordingRunner()
        var service = isolatedService(recorder)
        service.findProcesses = { _ in [] }
        service.commandsOfProcesses = { _ in [] }
        for runtime in ["wine", "other-runner"] {
            var prefix = try store.create(name: runtime, runtimeID: runtime)
            if runtime == "other-runner" {
                prefix.metadata.runnerTarget = RuntimeStore.fexTarget
                try store.save(prefix)
            }
            XCTAssertFalse(prefix.isFEXMetadataPrefix)
            let copy = try service.duplicatePrefix(prefix, as: runtime + " copy")
            let destination = sandbox.root.appendingPathComponent(runtime, isDirectory: true)
            try store.drives.addCustomFolder(destination)
            let moved = try service.movePrefix(copy, to: .customFolder(destination))
            let snapshot = try service.takeSnapshot(of: moved, on: .thisMac)
            XCTAssertFalse(try XCTUnwrap(store.snapshots(of: moved.id).first).isFEXMetadataOnly)
            XCTAssertEqual(try service.restoreSnapshot(snapshot, over: moved, keepingCurrent: false).prefix, moved)
            try service.deletePrefix(moved)
            let restored = try store.restoreAsNew(snapshot, name: runtime + " restored")
            XCTAssertNotEqual(restored.id, moved.id)
            XCTAssertEqual(restored.metadata.runtimeID, runtime)
            XCTAssertEqual(restored.metadata.runnerTarget, prefix.metadata.runnerTarget)
        }
    }
}
