// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Volume identity and capacity are simulated. The listing, runner HOME and editor history are real files.
final class FEXSnapshotCrossVolumeTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private let volumes = FakeVolumes()
    private lazy var local = VolumeInfo(root: box.root, uuid: "LOCAL", name: "Mac", fileSystem: "apfs", isInternal: true)
    private lazy var drive = VolumeInfo(root: box.root.appendingPathComponent("Backup", isDirectory: true),
                                        uuid: "BACKUP", name: "Backup", fileSystem: "apfs", isInternal: false)
    private let target = PrefixPlace.drive("BACKUP")
    private lazy var store = PrefixStore(paths: box.paths, volumes: volumes)
    private lazy var files = DarwinFEXGameFiles(environment: [:], home: box.root, isolated: false)
    private var states: DarwinFEXShaderCaches!
    private let slot = "home/prefix/drive_c/Game/slot.sav"
    private let config = "users/user/Documents/My Games/Game/video.ini"
    private let icon = "runner-icons/game.png"
    private let picture = Data(repeating: 0xFF, count: 16 << 10)
    private let saved = Data(repeating: 0xAB, count: 1 << 20)
    private let later = Data("after snapshot".utf8)
    private let initial = Data("Mode=1\r\n".utf8)
    private let edited = Data("Mode=2\r\n".utf8)

    override func setUpWithError() throws {
        states = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        guard states.root.path == box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath).path else {
            throw FineWineError("Refusing a runner HOME outside the test sandbox")
        }
        store.fexSnapshotStates = states
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false,
                                                        capacity: { _ in .max })
        volumes.list = [local]
    }

    private func connect() throws {
        volumes.list = [local, drive]
        try store.drives.use(drive)
    }

    private func state(_ prefix: Prefix) -> URL {
        states.root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true)
    }

    private func makePrefix(on place: PrefixPlace = .thisMac) throws -> Prefix {
        let name = place == .thisMac ? "Local game" : "Drive game"
        var prefix = try store.create(name: name, runtimeID: RuntimeStore.fexRunnerID, place: place)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.settings.dpi = 144
        try store.save(prefix)
        box.write(picture, to: prefix.directory.appendingPathComponent(icon))
        let root = state(prefix)
        try DarwinFEXLocalDirectory.ensure(root).create("runner.owner", data: Data(prefix.directory.path.utf8))
        let wine = root.appendingPathComponent("home/prefix")
        for file in [".finewine-ready", ".update-timestamp", "system.reg", "drive_c/windows/system32/kernel32.dll"] {
            box.write(file, to: wine.appendingPathComponent(file))
        }
        let devices = wine.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        box.write(saved, to: root.appendingPathComponent(slot))
        box.write(initial, to: wine.appendingPathComponent("drive_c/" + config))
        return prefix
    }

    private func oneByteShort(on place: PrefixPlace, needed: Int64) -> FineWineError {
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return FineWineError(tr("move.err_low_space", store.placeName(place), format(needed - 1), format(needed)))
    }

    func testDriveMustFitGuestEvenWhenItAlreadyHoldsTheMetadata() throws {
        try connect()
        for place in [PrefixPlace.thisMac, target] {
            let source = try makePrefix(on: place)
            let first = try store.takeSnapshot(of: source, on: target)
            XCTAssertGreaterThan(first.bytes, Int64(saved.count))
            let needed = first.bytes + PrefixStore.copyMargin
            var full = drive
            full.availableBytes = needed - 1
            volumes.list = [local, full]
            let progress = CopyProgress()
            XCTAssertThrowsError(try store.takeSnapshot(of: source, on: target, progress: progress)) {
                XCTAssertEqual($0 as? FineWineError, self.oneByteShort(on: self.target, needed: needed))
            }
            XCTAssertEqual(progress.copiedBytes, 0)
            XCTAssertEqual(store.snapshots(of: source.id).map(\.id), [first.id])
            let group = first.directory.deletingLastPathComponent()
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: group.path), [first.directory.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: state(source).appendingPathComponent(slot)), saved)
            full.availableBytes = needed
            volumes.list = [local, full]
            XCTAssertEqual(try store.takeSnapshot(of: source, on: target).bytes, first.bytes)
            volumes.list = [local, drive]
        }
    }

    func testBothRestoresRequireSpaceOnTheLocalGuestVolume() throws {
        try connect()
        let source = try makePrefix()
        let snapshot = try store.takeSnapshot(of: source, on: target)
        let live = state(source).appendingPathComponent(slot)
        try later.write(to: live)
        let needed = snapshot.bytes + PrefixStore.copyMargin
        var full = local
        full.availableBytes = needed - 1
        volumes.list = [full, drive]
        let expected = oneByteShort(on: .thisMac, needed: needed)
        XCTAssertThrowsError(try store.restore(snapshot, over: source)) { XCTAssertEqual($0 as? FineWineError, expected) }
        XCTAssertThrowsError(try store.restoreAsNew(snapshot, name: "Copy")) { XCTAssertEqual($0 as? FineWineError, expected) }
        XCTAssertEqual(try Data(contentsOf: live), later)
        XCTAssertEqual(store.list(), [source])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: states.root.path), [state(source).lastPathComponent])
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: PrefixDriveStore.prefixesFolder(on: drive).path).isEmpty)
        XCTAssertEqual(try store.restorablePrefix(in: snapshot).id, source.id)
        full.availableBytes = needed
        volumes.list = [full, drive]
        _ = try store.restore(snapshot, over: source)
        XCTAssertEqual(try Data(contentsOf: live), saved)
    }

    func testLocalSnapshotCanCloneTheGuestWhenOnlyMetadataCrossesVolumes() throws {
        try connect()
        let source = try makePrefix(on: target)
        var tight = local
        tight.availableBytes = PrefixStore.copyMargin + Int64(picture.count) + 100_000
        volumes.list = [tight, drive]
        let snapshot = try store.takeSnapshot(of: source, on: .thisMac)
        XCTAssertTrue(snapshot.isFEXSnapshot)
        XCTAssertGreaterThan(snapshot.bytes + PrefixStore.copyMargin, try XCTUnwrap(tight.availableBytes))
        XCTAssertEqual(try Data(contentsOf: snapshot.directory.appendingPathComponent("FEX/" + slot)), saved)
    }

    func testLocalSnapshotStillNeedsRoomForIconsOnTheMetadataDrive() throws {
        try connect()
        let source = try makePrefix(on: target)
        let snapshot = try store.takeSnapshot(of: source, on: .thisMac)
        let live = state(source).appendingPathComponent(slot)
        let image = source.directory.appendingPathComponent(icon)
        try later.write(to: live)
        try later.write(to: image)
        let needed = PrefixStore.copyMargin + Int64(picture.count)
        var full = drive
        full.availableBytes = needed - 1
        volumes.list = [local, full]
        XCTAssertThrowsError(try store.restore(snapshot, over: source)) {
            XCTAssertEqual($0 as? FineWineError, self.oneByteShort(on: self.target, needed: needed))
        }
        XCTAssertEqual(try Data(contentsOf: live), later)
        XCTAssertEqual(try Data(contentsOf: image), later)
        full.availableBytes = needed // The guest itself stays local.
        volumes.list = [local, full]
        XCTAssertEqual(try store.restore(snapshot, over: source).place, target)
        XCTAssertEqual(try Data(contentsOf: live), saved)
        XCTAssertEqual(try Data(contentsOf: image), picture)
    }

    func testDisconnectedDriveRejectsNewSnapshotsAndStaleHandlesEvenIfStillReadable() throws {
        try connect()
        let source = try makePrefix()
        let away = try makePrefix(on: target)
        let snapshot = try store.takeSnapshot(of: source, on: target)
        let live = state(source).appendingPathComponent(slot)
        try later.write(to: live)
        volumes.list = [local] // Leave the folder intact: ENOENT must not be what protects it.
        XCTAssertNil(store.snapshotsFolder(for: target))
        XCTAssertTrue(store.snapshots().isEmpty)
        XCTAssertThrowsError(try store.takeSnapshot(of: source, on: target)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("location.err_not_connected", self.drive.name)))
        }
        XCTAssertThrowsError(try store.takeSnapshot(of: away, on: .thisMac))
        XCTAssertThrowsError(try store.restorablePrefix(in: snapshot))
        XCTAssertThrowsError(try store.restore(snapshot, over: source))
        XCTAssertThrowsError(try store.restoreAsNew(snapshot, name: "Copy"))
        XCTAssertThrowsError(try store.deleteSnapshot(snapshot))
        XCTAssertEqual(try Data(contentsOf: live), later)
        volumes.list = [local, drive]
        XCTAssertEqual(Set(store.list().map(\.id)), [source.id, away.id])
        XCTAssertEqual(store.snapshots().map(\.id), [snapshot.id])
    }

    func testReconnectedDriveRestoresFromItsNewMountPath() throws {
        try connect()
        try roundTrip(makePrefix()) {
            volumes.list = [local]
            XCTAssertTrue(store.snapshots().isEmpty)
            let moved = box.root.appendingPathComponent("Backup 2", isDirectory: true)
            try fm.moveItem(at: drive.root, to: moved)
            drive.root = moved
            volumes.list = [local, drive] // Same UUID, no new registration.
            store.refreshDrives()
        }
    }

    private func openConfig(_ prefix: Prefix) throws -> DarwinFEXGameFiles.Snapshot {
        let rows = try files.scan(.documents, in: prefix).flatMap(\.files)
        return try files.open(XCTUnwrap(rows.first { $0.url.lastPathComponent == "video.ini" }), in: prefix)
    }

    private func info(_ file: URL) throws -> stat {
        var result = stat()
        guard lstat(file.path, &result) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return result
    }

    private func assertBackup(in root: URL, key: DarwinFEXGameFiles.BackupName, device: dev_t) throws {
        let history = root.appendingPathComponent(GameFileBackups.folderName + "/" + config)
        let entries = try fm.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
        XCTAssertEqual(entries.count, 1)
        let backup = try XCTUnwrap(entries.first)
        let identity = try info(backup)
        XCTAssertEqual(identity.st_dev, device)
        XCTAssertEqual(identity.st_nlink, 1)
        // Two volumes may assign the same inode number. Preserve the stamp and UUID, not the source inode.
        XCTAssertEqual(backup.lastPathComponent, key.filename(for: identity.st_ino))
        XCTAssertEqual(try Data(contentsOf: backup), initial)
    }

    private func roundTrip(_ source: Prefix, reconnect: () throws -> Void = {}) throws {
        let editor = try files.save(edited, replacing: openConfig(source), in: source)
        let original = try XCTUnwrap(editor.backups.first)
        let key = try XCTUnwrap(DarwinFEXGameFiles.BackupName(original.url.lastPathComponent))
        // A pre-swap draft references the live file's inode. Rebinding it would invent a second backup.
        let draft = DarwinFEXGameFiles.BackupName(inode: try XCTUnwrap(editor.file.fexIdentity?.inode))
        box.write("draft", to: original.url.deletingLastPathComponent().appendingPathComponent(draft.filename(for: draft.inode)))
        let live = state(source).appendingPathComponent(slot)
        let homeDevice = try info(live).st_dev
        let progress = CopyProgress()
        let taken = try store.takeSnapshot(of: source, on: target, progress: progress)
        XCTAssertEqual(progress.copiedBytes, taken.bytes)
        try later.write(to: live)
        var changed = source
        changed.metadata.settings.dpi = 192
        try store.save(changed)
        try reconnect()

        let snapshot = try XCTUnwrap(store.snapshots(of: source.id).first)
        XCTAssertEqual(snapshot.id, taken.id)
        XCTAssertEqual(taken.place, target)
        XCTAssertEqual(snapshot.place, target)
        XCTAssertTrue(snapshot.isFEXSnapshot)
        XCTAssertTrue(snapshot.directory.path.hasPrefix(drive.root.appendingPathComponent("FineWine/Snapshots").path + "/"))
        let archive = snapshot.directory.appendingPathComponent("FEX")
        let driveDevice = try info(drive.root).st_dev
        XCTAssertEqual(try info(archive.appendingPathComponent(slot)).st_dev, driveDevice)
        XCTAssertFalse(fm.fileExists(atPath: archive.appendingPathComponent("runner.owner").path))
        try assertBackup(in: archive, key: key, device: driveDevice)

        let copy = try store.restoreAsNew(snapshot, name: "Recovered")
        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.place, target)
        XCTAssertEqual(copy.directory.deletingLastPathComponent().path, PrefixDriveStore.prefixesFolder(on: drive).path)
        XCTAssertEqual(try info(copy.directory).st_dev, driveDevice)
        XCTAssertFalse(fm.fileExists(atPath: copy.driveC.path))
        XCTAssertEqual(try Data(contentsOf: copy.directory.appendingPathComponent(icon)), picture)
        let copiedSlot = state(copy).appendingPathComponent(slot)
        XCTAssertEqual(try info(copiedSlot).st_dev, homeDevice)
        XCTAssertEqual(try Data(contentsOf: copiedSlot), saved)
        let copyOnly = Data("copy only".utf8)
        try copyOnly.write(to: copiedSlot)
        XCTAssertEqual(try Data(contentsOf: state(copy).appendingPathComponent("runner.owner")), Data(copy.directory.path.utf8))
        try assertBackup(in: state(copy), key: key, device: homeDevice)
        let opened = try openConfig(copy)
        XCTAssertEqual(opened.data, edited)
        let backup = try XCTUnwrap(opened.backups.first)
        XCTAssertNotEqual(try info(backup.url).st_ino, try info(original.url).st_ino) // Both live on this Mac.
        XCTAssertEqual(try files.restore(backup, replacing: opened, in: copy).data, initial)
        XCTAssertEqual(try openConfig(source).data, edited)
        XCTAssertEqual(try Data(contentsOf: live), later)

        let restored = try store.restore(snapshot, over: changed)
        XCTAssertEqual(restored, source)
        XCTAssertEqual(try info(live).st_dev, homeDevice)
        XCTAssertEqual(try Data(contentsOf: live), saved)
        XCTAssertEqual(try Data(contentsOf: copiedSlot), copyOnly)
        try assertBackup(in: state(restored), key: key, device: homeDevice)
        XCTAssertEqual(try openConfig(restored).data, edited)
        XCTAssertEqual(try openConfig(copy).data, initial)
        XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent(slot)), saved)
        try assertBackup(in: archive, key: key, device: driveDevice)
    }

    /// Opt in with an existing, empty, user-owned 0700 directory, not a volume root.
    func testRealCrossDeviceCloneFallbackAndBackupRebinding() throws {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_SNAPSHOT_VOLUME"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_TEST_SNAPSHOT_VOLUME to a new empty private directory on another local volume")
        }
        guard path.hasPrefix("/"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            return XCTFail("Expected a plain absolute directory path")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let parent = try DarwinFEXLocalDirectory(url) // O_NOFOLLOW_ANY, owned by this user.
        let device = try parent.device(requirePrivate: true)
        guard device != (try info(box.root).st_dev) else { throw XCTSkip("The supplied directory is on the sandbox device") }
        var volume = statfs()
        guard fstatfs(parent.fd, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) == 0 else {
            return XCTFail("Cannot verify a writable local volume")
        }
        guard let available = DarwinFEXStorage.availableBytes(on: volume),
              available >= PrefixStore.copyMargin + 2 * Int64(saved.count) else { throw XCTSkip("Insufficient scratch space") }
        drive.availableBytes = available
        let mount = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard !mount.isEmpty, url.path.hasPrefix(mount + "/"), try fm.contentsOfDirectory(atPath: url.path).isEmpty else {
            return XCTFail("Refusing a mount point or nonempty directory")
        }

        // Exclusive mkdirat and identity-checked cleanup of this one random child. Never adopt the supplied folder.
        let scratch = try DarwinFEXDuplicate.Stage(in: parent, id: UUID().uuidString)
        defer {
            scratch.discard()
            XCTAssertFalse(try parent.exists(scratch.name))
        }
        drive.root = url.appendingPathComponent(scratch.name, isDirectory: true)
        guard try DarwinFEXDuplicate.same(scratch.folder, DarwinFEXLocalDirectory(drive.root)),
              try scratch.folder.device(requirePrivate: true) == device else { return XCTFail("Scratch directory changed") }
        try connect()
        let source = try makePrefix()
        let live = state(source).appendingPathComponent(slot)
        XCTAssertNotEqual(try info(live).st_dev, device)
        let input = open(live.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard input >= 0 else { return XCTFail("Could not open the test save") }
        defer { close(input) }
        let result = DarwinFEXTreeCopy.cloneFile(input, scratch.folder.fd, "clone-probe")
        let code = errno
        guard result == -1, [EXDEV, ENOTSUP, ENOSYS].contains(code) else {
            return XCTFail("Expected a cross-device clone failure, got status \(result), errno \(code)")
        }
        try roundTrip(source)
    }
}
