// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXMoveTests: XCTestCase {
    private typealias Dir = DarwinFEXLocalDirectory
    private typealias Placement = DarwinFEXPlacement
    private let box = Sandbox(), volumes = FakeVolumes(), fm = FileManager.default
    private lazy var local = VolumeInfo(root: box.root, uuid: "MAC", name: "Mac", fileSystem: "apfs", isInternal: true)
    private lazy var volume = VolumeInfo(root: box.root.appendingPathComponent("External", isDirectory: true), uuid: "DRIVE",
                                         name: "Drive", fileSystem: "apfs", isInternal: false)
    private lazy var store = PrefixStore(paths: box.paths, volumes: volumes)
    private var states: DarwinFEXShaderCaches!
    private var target: PrefixPlace { .drive("DRIVE") }
    private lazy var drive = DarwinFEXDrive(environment: [:], home: box.root, isolated: false)
    private lazy var editor = DarwinFEXGameFiles(environment: [:], home: box.root, isolated: false)

    override func setUpWithError() throws {
        states = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        store.fexSnapshotStates = states
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false, capacity: { _ in .max })
        volumes.list = [local, volume]
        try store.drives.use(volume)
    }

    private func anchor(_ prefix: Prefix) -> URL { states.root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private func source() throws -> Prefix {
        var prefix = try store.create(name: "测试 guest", runtimeID: RuntimeStore.fexRunnerID)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.settings.keepFEXDownloadsInPrefix = false
        prefix.metadata.programs = [Program(name: "App", windowsPath: #"C:\Game\Player.exe"#, shortcutPath: "/Example.app")]
        prefix.metadata.tagIDs = [UUID()]
        try store.save(prefix)
        box.write("icon", to: prefix.directory.appendingPathComponent("runner-icons/demo.png"))
        let state = anchor(prefix), wine = state.appendingPathComponent("home/prefix")
        try Dir.ensure(state).create("runner.owner", data: Data(prefix.directory.path.utf8))
        for file in [".finewine-ready", ".update-timestamp", "system.reg", "drive_c/windows/system32/kernel32.dll",
                     "drive_c/users/user/Documents/My Games/Game/video.ini", "drive_c/Game/slot.sav"] {
            box.write(file, to: wine.appendingPathComponent(file))
        }
        let devices = wine.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        for (name, dest) in [("c:", "../drive_c"), ("z:", "/")] {
            try fm.createSymbolicLink(atPath: devices.appendingPathComponent(name).path, withDestinationPath: dest)
        }
        return prefix
    }

    private func config(_ prefix: Prefix) throws -> DarwinFEXGameFiles.Snapshot {
        let files = try editor.scan(.documents, in: prefix).flatMap(\.files)
        return try editor.open(XCTUnwrap(files.first { $0.url.lastPathComponent == "video.ini" }), in: prefix)
    }

    func testMovesGuestAndListingTogetherAndCanReturnAfterVolumeRename() throws {
        let prefix = try source(), progress = CopyProgress()
        _ = try editor.save(Data("Mode=1".utf8), replacing: config(prefix), in: prefix)
        let moved = try store.move(prefix, to: target, progress: progress)
        XCTAssertEqual(progress.totalBytes, progress.copiedBytes)
        XCTAssertGreaterThan(progress.copiedBytes, 0)
        XCTAssertEqual(store.list(), [moved])
        XCTAssertEqual(moved.id, prefix.id)
        XCTAssertEqual(moved.metadata.programs, prefix.metadata.programs)
        XCTAssertEqual(moved.metadata.tagIDs, prefix.metadata.tagIDs)
        XCTAssertTrue(moved.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertFalse(fm.fileExists(atPath: prefix.directory.path))
        XCTAssertFalse(fm.fileExists(atPath: anchor(prefix).appendingPathComponent("home").path))
        XCTAssertFalse(fm.fileExists(atPath: anchor(prefix).appendingPathComponent(GameFileBackups.folderName).path))
        let first = try XCTUnwrap(drive.url(for: moved))
        XCTAssertTrue(first.path.hasPrefix(moved.directory.path + "/"))
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("Game/slot.sav"), encoding: .utf8), "drive_c/Game/slot.sav")
        XCTAssertEqual(try config(moved).backups.count, 1)
        let storage = DarwinFEXStorage(environment: [:], home: box.root, isolated: false)
        XCTAssertEqual(try storage.report(for: moved).folder.path, first.path)
        let health = DarwinFEXHealth(environment: [:], home: box.root, isolated: false)
        XCTAssertEqual(health.check(moved, freeBytes: { _ in .max }).first?.kind, .fexLocalInitialized)
        let snapshot = try store.takeSnapshot(of: moved, on: .thisMac)
        try Data("modified".utf8).write(to: first.appendingPathComponent("Game/slot.sav"))
        _ = try store.restore(snapshot, over: moved)
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("Game/slot.sav"), encoding: .utf8), "drive_c/Game/slot.sav")
        let other = box.root.appendingPathComponent("Reconnected", isDirectory: true)
        try fm.moveItem(at: volume.root, to: other)
        volumes.list = [local]
        XCTAssertTrue(store.list().isEmpty)
        XCTAssertNil(drive.url(for: moved))
        XCTAssertFalse(fm.fileExists(atPath: volume.root.path))
        volume.root = other
        volumes.list = [local, volume]
        store.refreshDrives()
        let renamed = try XCTUnwrap(store.prefix(id: prefix.id))
        XCTAssertTrue(try XCTUnwrap(drive.url(for: renamed)).path.hasPrefix(other.path + "/"))
        let copy = try store.duplicateFEX(renamed, as: "Copy", using: DarwinFEXDuplicate(states: states))
        XCTAssertNotEqual(copy.id, moved.id)
        XCTAssertTrue(try XCTUnwrap(drive.url(for: copy)).path.hasPrefix(anchor(copy).path + "/"))
        let returned = try store.move(renamed, to: .thisMac)
        XCTAssertEqual(returned.id, prefix.id)
        XCTAssertEqual(returned.directory, prefix.directory)
        XCTAssertEqual(try config(returned).backups.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: renamed.directory.path))
        XCTAssertEqual(try Data(contentsOf: returned.directory.appendingPathComponent("runner-icons/demo.png")), Data("icon".utf8))
    }

    func testHostSelectionStaysAtOriginalAnchor() throws {
        let prefix = try source()
        let local = anchor(prefix)
        let marker = "proton-eac.enabled", package = "proton-eac"
        let content = package + "/v2/lib64/fixture"
        box.write("selected", to: local.appendingPathComponent(marker))
        box.write("private", to: local.appendingPathComponent(content))

        func assertExcluded(_ directory: URL) throws {
            XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent(marker).path))
            XCTAssertFalse(fm.fileExists(atPath: directory.appendingPathComponent(package).path))
            XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(marker)), Data("selected".utf8))
            XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(content)), Data("private".utf8))
        }

        let snapshot = try store.takeSnapshot(of: prefix, on: .thisMac)
        try assertExcluded(snapshot.directory.appendingPathComponent("FEX"))
        let copy = try store.duplicateFEX(prefix, as: "Copy", using: DarwinFEXDuplicate(states: states))
        try assertExcluded(anchor(copy))
        let moved = try store.move(prefix, to: target)
        try assertExcluded(Placement.resolve(id: moved.id, entry: moved.directory, root: states.root).url)
        _ = try store.restore(snapshot, over: moved)
        let returned = try store.move(moved, to: .thisMac)
        try assertExcluded(Placement.resolve(id: returned.id, entry: returned.directory, root: states.root).url)
    }

    func testReturnAcceptsOnlyPrivateEmptyRenderMarkersAtTheGuestRoot() throws {
        let moved = try store.move(source(), to: target)
        let guest = try Placement.resolve(id: moved.id, entry: moved.directory, root: states.root).url
        let marker = ".game-0123456789abcdef0123456789abcdef.rendered"
        let file = guest.appendingPathComponent(marker)
        func reject(_ candidate: URL) throws {
            XCTAssertThrowsError(try store.move(moved, to: .thisMac), candidate.path)
            XCTAssertEqual(store.list(), [moved])
            XCTAssertNotNil(drive.url(for: moved))
            try fm.removeItem(at: candidate)
        }
        let root = try Dir(guest)
        for bad in [marker.replacingOccurrences(of: "ab", with: "AB"), marker + ".bak", marker + "\n",
                    marker.replacingOccurrences(of: "0123", with: "012")] {
            try root.create(bad, data: Data())
            try reject(guest.appendingPathComponent(bad))
        }
        try Dir(moved.directory).create(marker, data: Data())
        try reject(moved.directory.appendingPathComponent(marker))
        try root.create(marker, data: Data([1]))
        try reject(file)
        try root.create(marker, data: Data())
        XCTAssertEqual(chmod(file.path, 0o640), 0)
        try reject(file)
        _ = try root.directory(marker, create: true)
        try reject(file)
        let outside = box.root.appendingPathComponent("keep")
        try Dir(box.root).create("keep", data: Data())
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        try reject(file)
        try fm.linkItem(at: outside, to: file)
        try reject(file)
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
        try root.create(marker, data: Data())
        let returned = try store.move(moved, to: .thisMac)
        XCTAssertNotNil(drive.url(for: returned))
        XCTAssertFalse(fm.fileExists(atPath: moved.directory.path))
    }

    func testMaximumTreeDepthCanBeRolledBackAndMovedHome() throws {
        let original = try source()
        var leaf = try Dir(anchor(original)).directory("home")
        for _ in 1..<128 { leaf = try leaf.directory("d", create: true) }
        try interrupt(original, after: 2)
        store.recoverInterruptedWork()
        XCTAssertEqual(store.list(), [original])
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: PrefixDriveStore.prefixesFolder(on: volume).path).isEmpty)
        let moved = try store.move(original, to: target)
        let returned = try store.move(moved, to: .thisMac)
        XCTAssertFalse(fm.fileExists(atPath: moved.directory.path))
        let url = try Placement.resolve(id: returned.id, entry: returned.directory, root: states.root).url
        var copy = try Dir(url).directory("home")
        for _ in 1..<128 { copy = try copy.directory("d") }
        _ = try copy.directory("too-deep", create: true)
        XCTAssertThrowsError(try store.move(returned, to: target))
        XCTAssertTrue(try copy.exists("too-deep"))
    }

    func testRefusesBusyCancelledOfflineLowSpaceUnknownFilesAndStaleIdentity() throws {
        let prefix = try source(), owner = anchor(prefix).appendingPathComponent("runner.owner")
        let fd = try Dir(anchor(prefix))
        XCTAssertEqual(flock(fd.fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try store.move(prefix, to: target))
        XCTAssertEqual(flock(fd.fd, LOCK_UN), 0)
        let cancelled = CopyProgress()
        cancelled.cancel()
        XCTAssertThrowsError(try store.move(prefix, to: target, progress: cancelled))
        volumes.list = [local]
        XCTAssertThrowsError(try store.move(prefix, to: target))
        var full = volume
        full.availableBytes = PrefixStore.copyMargin
        volumes.list = [local, full]
        XCTAssertThrowsError(try store.move(prefix, to: target))
        volumes.list = [local, volume]
        let extra = prefix.directory.appendingPathComponent("untouched.bin")
        box.write("keep", to: extra)
        XCTAssertThrowsError(try store.move(prefix, to: target))
        XCTAssertEqual(try String(contentsOf: extra, encoding: .utf8), "keep")
        try fm.removeItem(at: extra)
        var stale = prefix
        stale.metadata.tagIDs = []
        XCTAssertThrowsError(try store.move(stale, to: target))
        XCTAssertEqual(store.list(), [prefix])
        XCTAssertEqual(try Data(contentsOf: owner), Data(prefix.directory.path.utf8))
        XCTAssertNotNil(drive.url(for: prefix))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: PrefixDriveStore.prefixesFolder(on: volume).path).isEmpty)
    }

    // Stop at each reversible boundary, drop every descriptor, then recover
    // as on startup. The hidden-only state cannot be found with store.list().
    private func interrupt(_ prefix: Prefix, after step: Int) throws {
        let source = try Dir(prefix.directory.deletingLastPathComponent()), entry = try Dir(prefix.directory)
        let local = try Dir(anchor(prefix)), destination = try Dir(PrefixDriveStore.prefixesFolder(on: volume))
        let token = UUID()
        let stage = try DarwinFEXSnapshot.Stage(in: destination, id: token.uuidString.lowercased())
        let guest = try Placement.guest(in: stage.folder, id: prefix.id, create: true)
        let receipt = try Placement.receipt(id: prefix.id, entry: stage.folder, state: guest)
        try stage.folder.create(Placement.marker, data: receipt)
        try guest.create("runner.owner", data: receipt)
        let live = DarwinFEXSnapshot.Trees(guest: local, entry: entry)
        let settings = try PrefixStore.encoder.encode(prefix.metadata)
        let digests = try live.fingerprints(progress: CopyProgress(), contents: true)
        let tx = try DarwinFEXMoveTransaction.begin(prefix, anchor: local, source: source, live: live,
                                                     target: stage, token: token, next: receipt,
                                                     digests: digests, settings: settings)
        guard step > 0 else { return }
        let copy = DarwinFEXSnapshot.Trees(guest: guest, entry: stage.folder)
        try live.copy(into: copy, settings: settings,
                      sizes: live.measure(progress: CopyProgress()), progress: CopyProgress())
        try tx.hideOriginal()
        if step > 1 { try tx.publish() }
        if step > 2 { try tx.commit() }
    }

    func testJournalRecoversBeforeAndAfterAtomicOwnerSwap() throws {
        let source = try source()
        for step in 0...3 {
            try interrupt(source, after: step)
            let journal = anchor(source).appendingPathComponent(Placement.journal)
            XCTAssertThrowsError(try store.save(source))
            XCTAssertNil(drive.url(for: source))
            if step == 1 { XCTAssertTrue(store.list().isEmpty) }
            volumes.list = [local]
            store.recoverInterruptedWork()
            XCTAssertTrue(fm.fileExists(atPath: journal.path))
            volumes.list = [local, volume]
            store.recoverInterruptedWork()
            XCTAssertFalse(fm.fileExists(atPath: journal.path))
            XCTAssertEqual(store.list().count, 1)
            let recovered = try XCTUnwrap(store.prefix(id: source.id))
            XCTAssertEqual(recovered.place, step < 3 ? .thisMac : target)
            XCTAssertNotNil(drive.url(for: recovered))
        }
    }

    func testRecoveryKeepsOriginalForCorruptSavesMetadataIconsAndMissingProof() throws {
        let prefix = try source()
        try interrupt(prefix, after: 3)
        let journal = anchor(prefix).appendingPathComponent(Placement.journal)
        let state = try Data(contentsOf: journal)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: state) as? [String: Any])
        let destination = PrefixDriveStore.prefixesFolder(on: volume).appendingPathComponent(prefix.directory.lastPathComponent)
        let guest = destination.appendingPathComponent(DarwinFEXShaderCaches.statePath)
            .appendingPathComponent(prefix.id.uuidString.lowercased())
        let save = "home/prefix/drive_c/Game/slot.sav"
        let old = anchor(prefix).appendingPathComponent(save)
        let source = prefix.directory.deletingLastPathComponent()
        let aside = try XCTUnwrap(fm.contentsOfDirectory(atPath: source.path).first { $0.hasPrefix(".fex-move-old-") })
        let oldIcon = source.appendingPathComponent(aside).appendingPathComponent("runner-icons/demo.png")
        func expectBlocked() throws {
            store.recoverInterruptedWork()
            XCTAssertTrue(fm.fileExists(atPath: journal.path))
            XCTAssertNil(drive.url(for: prefix))
            XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "drive_c/Game/slot.sav")
            XCTAssertEqual(try String(contentsOf: oldIcon, encoding: .utf8), "icon")
        }
        for folder in [guest, destination] {
            let busy = try Dir(folder)
            XCTAssertEqual(flock(busy.fd, LOCK_EX | LOCK_NB), 0)
            try expectBlocked()
            XCTAssertEqual(flock(busy.fd, LOCK_UN), 0)
        }
        for file in [guest.appendingPathComponent(save), destination.appendingPathComponent("runner-icons/demo.png")] {
            let data = try Data(contentsOf: file)
            var corrupt = data
            corrupt[0] ^= 0x01 // unchanged length, still a bootable guest
            try corrupt.write(to: file)
            try expectBlocked()
            try data.write(to: file)
        }
        let metadata = destination.appendingPathComponent(PrefixStore.metadataName)
        let settings = try Data(contentsOf: metadata)
        var changed = prefix.metadata
        changed.tagIDs = [] // still valid JSON with the same UUID
        try PrefixStore.encoder.encode(changed).write(to: metadata)
        try expectBlocked()
        try settings.write(to: metadata)
        record.removeValue(forKey: "digests")
        try JSONSerialization.data(withJSONObject: record).write(to: journal)
        try expectBlocked()
        try state.write(to: journal)
        store.recoverInterruptedWork()
        XCTAssertFalse(fm.fileExists(atPath: journal.path))
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertFalse(fm.fileExists(atPath: oldIcon.path))
        XCTAssertNotNil(drive.url(for: try XCTUnwrap(store.prefix(id: prefix.id))))
    }

    func testMissingPlacementAndRacingDestinationAreNotAdoptedOrDeleted() throws {
        let original = try source()
        try interrupt(original, after: 1)
        let rival = PrefixDriveStore.prefixesFolder(on: volume).appendingPathComponent(original.directory.lastPathComponent)
        let sentinel = rival.appendingPathComponent("unrelated.txt")
        box.write("keep", to: sentinel)
        store.recoverInterruptedWork()
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
        XCTAssertEqual(store.list(), [original])
        XCTAssertNotNil(drive.url(for: original))
        try fm.removeItem(at: rival)
        let moved = try store.move(original, to: target)
        let marker = moved.directory.appendingPathComponent(Placement.marker)
        try fm.removeItem(at: marker)
        XCTAssertNil(drive.url(for: moved))
        XCTAssertThrowsError(try store.save(moved))
        XCTAssertFalse(fm.fileExists(atPath: anchor(moved).appendingPathComponent("home").path))
    }

    func testRealCrossVolumeMove() throws {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_MOVE_VOLUME"], !path.isEmpty else {
            throw XCTSkip("Provide a fresh private folder on a separate local test volume")
        }
        let base = URL(fileURLWithPath: path, isDirectory: true)
        guard try Dir(base).device(requirePrivate: true) != Dir(box.root).device(),
              try fm.contentsOfDirectory(atPath: base.path).isEmpty else { return XCTFail("expected an empty private test volume") }
        volume.root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: volume.root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: volume.root) }
        volumes.list = [local, volume]
        try store.drives.use(volume)
        let prefix = try source(), moved = try store.move(prefix, to: target)
        let c = try XCTUnwrap(drive.url(for: moved))
        XCTAssertEqual(try Dir(c).device(), try Dir(base).device())
        let returned = try store.move(moved, to: .thisMac)
        XCTAssertEqual(try Dir(XCTUnwrap(drive.url(for: returned))).device(), try Dir(box.root).device())
        XCTAssertEqual(returned.id, prefix.id)
    }

    /// Run only with an explicitly selected local package. Neither the runner
    /// nor its control helpers can see a real prefix or the developer's HOME.
    func testMovedGuestReadsAndUpdatesItsOwnFileAndRegistry() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FINEWINE_RUN_FEX_MOVE_TESTS"] == "1", let path = env["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_MOVE_TESTS=1 and FINEWINE_TEST_FEX_X64 to run a real x64 guest")
        }
        let location = URL(fileURLWithPath: path).standardizedFileURL
        let folder = location.lastPathComponent == RuntimeStore.manifestName ? location.deletingLastPathComponent() : location
        let manifest = try XCTUnwrap(RuntimeStore.readManifest(in: folder))
        guard manifest.id == RuntimeStore.fexRunnerID, manifest.formatVersion == 3, manifest.isRunner,
              manifest.runnerProtocol == 1, manifest.declaredWineKeys.isEmpty else { return XCTFail("Not a Darwin FEX runner") }
        let runtime = WineRuntime(manifest: manifest, root: folder, kind: .external)
        let runner = try XCTUnwrap(runtime.runnerExecutable)
        let wrapper = box.root.appendingPathComponent("runner")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.root.path)
        try fm.createDirectory(at: box.root.appendingPathComponent("tmp"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: box.root.appendingPathComponent("packaged"), withDestinationURL: runner)
        box.write(#"""
        #!/bin/sh
        set -eu
        home="${0%/*}"
        exec /usr/bin/env -i HOME="$home" TMPDIR="$home/tmp" PATH=/usr/bin:/bin LANG=en_US.UTF-8 "$home/packaged" "$@"
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let client = RunnerClient(executable: wrapper, runtimeID: manifest.id)
        guard try client.hello().isDarwinFEX else { return XCTFail("Missing Darwin FEX hello") }
        var original = try store.create(name: "Moved guest", runtimeID: RuntimeStore.fexRunnerID)
        original.metadata.runnerTarget = RuntimeStore.fexTarget
        original.metadata.settings.matchAudioDevicePeriod = false
        original.metadata.settings.metalPipelineArchive = false
        try store.save(original)
        func command(_ args: [String], _ prefix: Prefix) throws -> String {
            guard prefix.id == original.id, prefix.directory.path.hasPrefix(box.root.path + "/") ||
                    prefix.directory.path.hasPrefix(volume.root.path + "/") else { throw DarwinFEXSnapshot.unsafe }
            let result = box.paths.logs.appendingPathComponent(UUID().uuidString + ".result.json")
            let invocation = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                              program: .path(#"C:\windows\system32\cmd.exe"#), arguments: ["/d", "/c"] + args, result: result)
            let output = try client.query(invocation, in: prefix.directory, timeout: 260)
            guard !output.timedOut, output.status == 0, let receipt = RunnerResult.read(from: result),
                  receipt.status == "exited", receipt.exitCode == 0, try client.running(prefix: prefix.directory).isEmpty else {
                _ = try? client.stop(prefix: prefix.directory, target: RuntimeStore.fexTarget, force: true)
                throw FineWineError("Failed in disposable guest: \(output.stderr.suffix(1024))")
            }
            return String(decoding: output.stdout, as: UTF8.self)
        }
        let key = #"HKCU\Software\FineWineMove"#
        func write(_ stamp: String, _ prefix: Prefix) throws {
            _ = try command(["echo FILE_\(stamp)>C:\\Move.txt"], prefix)
            _ = try command(["reg.exe", "add", key, "/v", "Stamp", "/t", "REG_SZ", "/d", "HKCU_\(stamp)", "/f"], prefix)
        }
        func verify(_ stamp: String, _ prefix: Prefix) throws {
            let result = try command(["type", #"C:\Move.txt"#], prefix)
            XCTAssertEqual(result.trimmingCharacters(in: .whitespacesAndNewlines), "FILE_\(stamp)")
            XCTAssertTrue(try command(["reg.exe", "query", key, "/v", "Stamp"], prefix).contains("HKCU_\(stamp)"))
        }
        if let path = env["FINEWINE_TEST_MOVE_VOLUME"], !path.isEmpty {
            let base = URL(fileURLWithPath: path, isDirectory: true)
            guard try Dir(base).device(requirePrivate: true) != Dir(box.root).device(),
                  try fm.contentsOfDirectory(atPath: base.path).isEmpty else { return XCTFail("expected an empty private test volume") }
            volume.root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: volume.root, withIntermediateDirectories: false)
            volumes.list = [local, volume]
            try store.drives.use(volume)
        }
        defer { if !volume.root.path.hasPrefix(box.root.path + "/") { try? fm.removeItem(at: volume.root) } }
        try write("local", original)
        let moved = try store.move(original, to: target)
        XCTAssertEqual(try Dir(XCTUnwrap(drive.url(for: moved))).device(), try Dir(volume.root).device())
        XCTAssertFalse(fm.fileExists(atPath: anchor(original).appendingPathComponent("home").path))
        try verify("local", moved)
        try write("away", moved)
        let returned = try store.move(moved, to: .thisMac)
        XCTAssertEqual(try Dir(XCTUnwrap(drive.url(for: returned))).device(), try Dir(box.root).device())
        try verify("away", returned)
    }
}
