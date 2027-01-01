// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWine
@testable import FineWineCore

final class OfflineSnapshotPresentationTests: XCTestCase {
    private final class Volumes: VolumeProviding, @unchecked Sendable {
        var connected: [VolumeInfo] = []
        func mounted() -> [VolumeInfo] { connected }
        func volume(containing url: URL) -> VolumeInfo? {
            connected.last { url.standardizedFileURL.path.hasPrefix($0.root.standardizedFileURL.path) }
        }
    }

    func testLocalFEXSnapshotRestoresAsNewWhileSourceDriveIsOffline() throws {
        let fm = FileManager.default
        // URL.resolvingSymlinksInPath may strip /private, unlike the runner's canonical HOME.
        let canonical = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(canonical) }
        let base = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let paths = FineWinePaths(root: base.appendingPathComponent("Support"), shortcuts: base.appendingPathComponent("Shortcuts"))
        let volumes = Volumes()
        let local = VolumeInfo(root: base, uuid: "MAC", name: "Mac", fileSystem: "apfs", isInternal: true)
        let disk = VolumeInfo(root: base.appendingPathComponent("Disk"), uuid: "DISK", name: "Disk", fileSystem: "apfs", isInternal: false)
        volumes.connected = [local, disk]
        var store = PrefixStore(paths: paths, volumes: volumes)
        let states = try DarwinFEXShaderCaches(environment: [:], home: base, isolated: false)
        guard states.root.path == base.appendingPathComponent(DarwinFEXShaderCaches.statePath).path else {
            return XCTFail("The runner HOME must be inside the temporary directory")
        }
        store.fexSnapshotStates = states
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: base, isolated: false, capacity: { _ in .max })
        let place = try store.drives.use(disk)
        var source = try store.create(name: "Game", runtimeID: RuntimeStore.fexRunnerID, place: place)
        source.metadata.runnerTarget = RuntimeStore.fexTarget
        try store.save(source)
        func state(_ prefix: Prefix) -> URL { states.root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
        try DarwinFEXLocalDirectory.ensure(state(source)).create("runner.owner", data: Data(source.directory.path.utf8))
        let wine = state(source).appendingPathComponent("home/prefix")
        let devices = wine.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        try fm.createDirectory(at: wine.appendingPathComponent("drive_c/windows/system32"), withIntermediateDirectories: true)
        for file in [".finewine-ready", ".update-timestamp", "system.reg", "drive_c/windows/system32/kernel32.dll"] {
            try Data(file.utf8).write(to: wine.appendingPathComponent(file))
        }
        store.refreshDrives()
        let snapshot = try store.takeSnapshot(of: source, on: .thisMac)
        let changed = Data("after snapshot".utf8)
        try changed.write(to: wine.appendingPathComponent("system.reg"))
        volumes.connected = [local] // The path is still readable; only the volume identity went away.
        store.refreshDrives()
        let drive = try XCTUnwrap(store.drives.drive("DISK"))
        let away = drive.prefixes.map { (drive, $0) }
        let sections = SnapshotRecoverySections(snapshots: store.snapshots(), prefixes: store.list(), disconnected: away)
        XCTAssertTrue(sections.orphaned.isEmpty)
        XCTAssertEqual(sections.offline.map(\.driveName), [disk.name])
        let available = try XCTUnwrap(sections.offline.first?.snapshot)
        XCTAssertEqual(available.id, snapshot.id)
        XCTAssertEqual(SnapshotKind(available), .fex)
        XCTAssertTrue(SnapshotKind(available).allowsActions(for: nil, busy: false, running: false))
        XCTAssertNil(source.idleSnapshotTarget(current: store.prefix(id: source.id), busy: false, running: false))
        XCTAssertThrowsError(try store.restore(available, over: source))
        let copy = try store.restoreAsNew(available, name: "Recovered")
        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.place, .thisMac)
        XCTAssertEqual(try Data(contentsOf: state(copy).appendingPathComponent("home/prefix/system.reg")), Data("system.reg".utf8))
        XCTAssertEqual(try Data(contentsOf: wine.appendingPathComponent("system.reg")), changed)

        volumes.connected = [local, disk]
        store.refreshDrives()
        XCTAssertEqual(Set(store.list().map(\.id)), [source.id, copy.id])
        let reconnected = SnapshotRecoverySections(snapshots: store.snapshots(), prefixes: store.list(), disconnected: away)
        XCTAssertTrue(reconnected.offline.isEmpty, "Live entries must win even if remembered drive data is stale")
        XCTAssertTrue(reconnected.orphaned.isEmpty)
        XCTAssertEqual(store.snapshots(of: source.id), [available])
    }

    func testMetadataOnlyStaysNonRestorableAndIsNotMistakenForADeletedSource() {
        let prefix = KnownPrefix(id: UUID(), name: "Game", programCount: 0)
        let drive = PrefixDrive(uuid: "A", name: "Game disk", lastMountPath: "/Volumes/Game", prefixes: [prefix])
        var old = PrefixSnapshot(prefixID: prefix.id, prefixName: prefix.name, note: "", createdAt: Date(), bytes: 10)
        old.isFEXMetadataOnly = true
        let deleted = PrefixSnapshot(prefixID: UUID(), prefixName: prefix.name, note: "", createdAt: Date(), bytes: 20)
        let sections = SnapshotRecoverySections(snapshots: [old, deleted], prefixes: [], disconnected: [(drive, prefix)])
        XCTAssertEqual(sections.offline.map(\.snapshot), [old])
        XCTAssertEqual(sections.orphaned, [deleted])
        XCTAssertFalse(SnapshotKind(old).allowsActions(for: nil, busy: false, running: false))
        XCTAssertTrue(SnapshotKind(deleted).allowsActions(for: nil, busy: false, running: false))
    }

    func testTwoVolumesWithTheSameSnapshotHaveDistinctRowsAndCancellationKeys() {
        let prefix = KnownPrefix(id: UUID(), name: "Game", programCount: 1)
        let disk = PrefixDrive(uuid: "A", name: "Source", lastMountPath: "/Volumes/A", prefixes: [prefix])
        var local = PrefixSnapshot(prefixID: prefix.id, prefixName: prefix.name, note: "", createdAt: Date(), bytes: 42)
        local.directory = URL(fileURLWithPath: "/example/Local/Snapshots/Game/1")
        var backup = local
        backup.place = .drive("B")
        backup.directory = URL(fileURLWithPath: "/example/B/Snapshots/Game/1")
        let copies = [backup, local]
        let sections = SnapshotRecoverySections(snapshots: copies, prefixes: [], disconnected: [(disk, prefix), (disk, prefix)])
        XCTAssertEqual(sections.offline.map(\.snapshot), copies)
        XCTAssertEqual(Set(sections.offline.map(\.snapshot.copyKey)).count, 2)
        var replacement = backup
        replacement.place = .drive("C")
        XCTAssertNotEqual(backup.copyKey, replacement.copyKey, "A reused mount path must not adopt another disk’s progress")
        let forgotten = SnapshotRecoverySections(snapshots: copies, prefixes: [], disconnected: [])
        XCTAssertTrue(forgotten.offline.isEmpty)
        XCTAssertEqual(forgotten.orphaned.map(\.copyKey), sections.offline.map(\.snapshot.copyKey))
    }
}
