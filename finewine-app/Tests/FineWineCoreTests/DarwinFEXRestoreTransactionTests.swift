// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Crash boundaries are deterministic: stop after N successful exchanges, then
/// recover with a freshly opened descriptor just as a subsequent app launch does.
final class DarwinFEXRestoreTransactionTests: XCTestCase {
    private typealias Transaction = DarwinFEXRestoreTransaction
    private typealias Directory = DarwinFEXLocalDirectory
    private let box = Sandbox()
    private let fm = FileManager.default
    private lazy var store = PrefixStore(paths: box.paths, volumes: FakeVolumes())
    private var prefix: Prefix!
    private var stateURL: URL!
    private var live: DarwinFEXSnapshot.Trees!
    private let old = Data("original".utf8), new = Data("replacement".utf8)
    private let backup = GameFileBackups.folderName, icon = PrefixService.runnerIconsFolder

    override func setUpWithError() throws {
        let states = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        store.fexSnapshotStates = states
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false, capacity: { _ in .max })
        prefix = try store.create(name: "Transaction", runtimeID: RuntimeStore.fexRunnerID)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        try store.save(prefix)
        stateURL = states.root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true)
        let guest = try Directory.ensure(stateURL)
        try guest.create("runner.owner", data: Data(prefix.directory.path.utf8))
        try guest.directory("home", create: true).create("file", data: old)
        try guest.directory(backup, create: true).create("previous", data: old)
        live = try .init(guest: guest, entry: Directory(prefix.directory))
    }

    private func begin() throws -> Transaction {
        let token = UUID(), name = token.uuidString.lowercased()
        let next = try DarwinFEXSnapshot.Trees(guest: DarwinFEXDuplicate.Stage(in: live.guest, id: name).folder,
                                               entry: DarwinFEXDuplicate.Stage(in: live.entry, id: name).folder)
        try next.guest.directory("home", create: true).create("file", data: new)
        try next.entry.directory(icon, create: true).create("icon.png", data: new)
        var metadata = prefix.metadata
        metadata.settings.dpi = 192
        try next.entry.create(PrefixStore.metadataName, data: PrefixStore.encoder.encode(metadata))
        return try Transaction.begin(id: prefix.id, token: token, live: live, staged: next)
    }

    private func assertOriginal() throws {
        XCTAssertFalse(try live.guest.exists(Transaction.marker))
        XCTAssertEqual(try live.guest.directory("home").read("file", limit: 128), old)
        XCTAssertEqual(try live.guest.directory(backup).read("previous", limit: 128), old)
        XCTAssertFalse(try live.entry.exists(icon))
        XCTAssertEqual(store.list(), [prefix])
        XCTAssertEqual(try live.guest.read("runner.owner", limit: 4096), Data(prefix.directory.path.utf8))
    }

    func testAllInterruptionBoundariesRecoverWithoutASecondToggle() throws {
        for count in 0...Transaction.names.count {
            let transaction = try begin()
            for index in 0..<count { try transaction.exchange(index) }
            XCTAssertThrowsError(try store.fexSnapshotStates!.withState(id: prefix.id, directory: prefix.directory,
                                                                       exclusive: true) { _, _, _, _ in XCTFail("Pending state exposed") })
            store.recoverInterruptedWork()
            try assertOriginal()
            store.recoverInterruptedWork()
            try assertOriginal()
            for url in [stateURL!, prefix.directory] {
                XCTAssertFalse(try fm.contentsOfDirectory(atPath: url.path).contains { $0.hasPrefix(".fex-duplicate-") })
            }
        }
    }

    func testFailureAfterLastExchangeRollsBothRootsBack() throws {
        let transaction = try begin()
        XCTAssertThrowsError(try transaction.commit(verify: {}, verifyResult: {
            XCTAssertEqual(try self.live.guest.directory("home").read("file", limit: 128), self.new)
            XCTAssertTrue(try self.live.entry.exists(self.icon))
            XCTAssertEqual(self.store.load(directory: self.prefix.directory)?.metadata.settings.dpi, 192)
            throw FineWineError("simulated verification failure")
        })) { XCTAssertEqual($0 as? FineWineError, FineWineError("simulated verification failure")) }
        try assertOriginal()
    }

    func testCancellationAfterFirstExchangeIsReversible() throws {
        let transaction = try begin()
        var calls = 0
        XCTAssertThrowsError(try transaction.commit(verify: {
            calls += 1
            if calls == 2 { throw FineWineError(FolderCopy.cancelledMessage) }
        }, verifyResult: { XCTFail("Cancelled operation reached commit") }))
        XCTAssertEqual(calls, 2)
        try assertOriginal()
    }

    func testOrdinaryMetadataEditsCannotInvalidatePendingRollback() throws {
        let transaction = try begin()
        try transaction.exchange(0)
        XCTAssertEqual(flock(live.guest.fd, LOCK_EX | LOCK_NB), 0)
        store.recoverInterruptedWork()
        XCTAssertEqual(flock(live.guest.fd, LOCK_UN), 0)
        var changed = prefix!
        changed.metadata.tagIDs = [UUID()]
        XCTAssertThrowsError(try store.save(changed)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("snapshot.fex_interrupted")))
        }
        XCTAssertThrowsError(try store.rename(prefix, to: "Renamed"))
        var stale = changed
        stale.metadata.id = UUID()
        stale.metadata.runtimeID = "wine"
        XCTAssertThrowsError(try store.save(stale))
        store.recoverInterruptedWork()
        try assertOriginal()
        try store.save(changed)
        XCTAssertEqual(store.list(), [changed])
    }

    func testAbandonedReplacementStagesAreReclaimedButUntrackedFoldersSurvive() throws {
        let token = UUID(), name = token.uuidString.lowercased()
        let entry = try DarwinFEXDuplicate.Stage(in: live.entry, id: name)
        let guest = try DarwinFEXDuplicate.Stage(in: live.guest, id: name)
        let other = try DarwinFEXDuplicate.Stage(in: live.guest, id: UUID().uuidString.lowercased())
        try other.folder.create("unrelated", data: old)
        try DarwinFEXSnapshotWork.record(.replacement, token: token, entry: entry, guest: guest)
        try guest.folder.directory("home", create: true).create("incomplete", data: new)
        store.recoverInterruptedWork()
        store.recoverInterruptedWork()
        XCTAssertFalse(try live.guest.exists(guest.name))
        XCTAssertFalse(try live.entry.exists(entry.name))
        XCTAssertFalse(try live.guest.exists(DarwinFEXSnapshotWork.marker))
        XCTAssertTrue(try live.guest.directory(other.name).exists("unrelated"))
        try assertOriginal()
    }

    func testUnpublishedPairCleanupRequiresBothInodesAndNoWriter() throws {
        let token = UUID(), uuid = token.uuidString.lowercased()
        let root = try Directory(stateURL.deletingLastPathComponent()), listing = try Directory(box.paths.prefixes)
        let entry = try DarwinFEXDuplicate.Stage(in: listing, id: uuid)
        var guest = try DarwinFEXDuplicate.Stage(in: root, id: uuid)
        try guest.folder.create("runner.owner", data: Data(box.paths.prefixes.appendingPathComponent("new").path.utf8))
        try DarwinFEXSnapshotWork.record(.newPrefix, token: token, entry: entry, guest: guest)
        try guest.publish(as: uuid)
        store.recoverInterruptedWork()
        XCTAssertTrue(try root.exists(uuid))
        XCTAssertTrue(try listing.exists(entry.name))
        XCTAssertEqual(flock(entry.folder.fd, LOCK_UN), 0)
        XCTAssertEqual(flock(guest.folder.fd, LOCK_EX | LOCK_NB), 0)
        store.recoverInterruptedWork()
        XCTAssertTrue(try root.exists(uuid))
        XCTAssertEqual(flock(guest.folder.fd, LOCK_UN), 0)
        store.recoverInterruptedWork()
        store.recoverInterruptedWork()
        XCTAssertFalse(try root.exists(uuid))
        XCTAssertFalse(try listing.exists(entry.name))
        try assertOriginal()
    }

    func testUnpublishedSnapshotCleanupDoesNotAdoptALookalike() throws {
        let root = try Directory.ensure(XCTUnwrap(store.snapshotsFolder(for: .thisMac))).directory("group", create: true)
        let token = UUID()
        let entry = try DarwinFEXDuplicate.Stage(in: root, id: token.uuidString.lowercased())
        let other = try DarwinFEXDuplicate.Stage(in: root, id: UUID().uuidString.lowercased())
        try DarwinFEXSnapshotWork.record(.archive, token: token, entry: entry)
        try other.folder.create(DarwinFEXSnapshotWork.marker, data: entry.folder.read(DarwinFEXSnapshotWork.marker, limit: 1024))
        store.recoverInterruptedWork()
        XCTAssertTrue(try root.exists(entry.name))
        XCTAssertEqual(flock(entry.folder.fd, LOCK_UN), 0)
        store.recoverInterruptedWork()
        XCTAssertFalse(try root.exists(entry.name))
        XCTAssertTrue(try root.exists(other.name))
        try assertOriginal()
    }

    func testBusyOrUnexpectedReplacementKeepsTheJournalAndBothVersions() throws {
        let transaction = try begin()
        try transaction.exchange(0)
        XCTAssertEqual(flock(live.guest.fd, LOCK_EX | LOCK_NB), 0)
        store.recoverInterruptedWork()
        XCTAssertEqual(flock(live.guest.fd, LOCK_UN), 0)
        XCTAssertTrue(try live.guest.exists(Transaction.marker))
        let home = stateURL.appendingPathComponent("home")
        let moved = stateURL.appendingPathComponent("manual-backup")
        try fm.moveItem(at: home, to: moved)
        box.write("third version", to: home.appendingPathComponent("file"))
        XCTAssertThrowsError(try store.recoverFEXRestore(of: prefix))
        XCTAssertTrue(try live.guest.exists(Transaction.marker))
        XCTAssertEqual(try transaction.staged.guest.directory("home").read("file", limit: 128), old)
        XCTAssertEqual(try live.guest.directory("home").read("file", limit: 128), Data("third version".utf8))
        try fm.moveItem(at: home, to: box.root.appendingPathComponent("third"))
        try fm.moveItem(at: moved, to: home)
        try store.recoverFEXRestore(of: prefix)
        try assertOriginal()
    }
}
