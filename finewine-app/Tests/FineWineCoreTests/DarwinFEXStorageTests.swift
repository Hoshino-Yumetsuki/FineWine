// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Synthetic UUID state only. No app, Finder, private user folders or runner process.
final class DarwinFEXStorageTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var prefix: Prefix!
    private var state: URL { home.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin/" + prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var c: URL { state.appendingPathComponent("home/prefix/drive_c", isDirectory: true) }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var storage: DarwinFEXStorage { storageWith(.init()) }

    private func storageWith(_ limits: DarwinFEXStorage.Limits) -> DarwinFEXStorage {
        DarwinFEXStorage(environment: [:], home: home, isolated: false, limits: limits)
    }

    override func setUpWithError() throws {
        home = realTemporaryDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        var info = PrefixMetadata(name: "Fixture", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = "x64"
        prefix = Prefix(metadata: info, directory: home.appendingPathComponent("Metadata", isDirectory: true))
        try write(metadata, JSONEncoder().encode(info))
    }

    override func tearDownWithError() throws { if let home { try fm.removeItem(at: home) } }

    private func write(_ url: URL, _ data: Data = Data(repeating: 7, count: 8192)) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func seed() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        try fm.createDirectory(at: c, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for path in [state, state.deletingLastPathComponent()] {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
    }

    private func allocated(_ url: URL) throws -> Int64 {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_blocks * Int64(DEV_BSIZE)
    }

    private func expect(_ expected: DarwinFEXStorage.Failure, _ action: @autoclosure () throws -> StorageReport,
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) { error in
            XCTAssertEqual(error as? DarwinFEXStorage.Failure, expected, file: file, line: line)
        }
    }

    func testMissingOrUnownedStateIsNotZeroOrCreated() throws {
        expect(.unavailable, try storage.report(for: prefix))
        XCTAssertNil(storage.freeBytes(for: prefix))
        XCTAssertNil(storage.finderURL(for: prefix, relativePath: []))
        XCTAssertFalse(fm.fileExists(atPath: state.path))
        try seed()
        let empty = try storage.report(for: prefix)
        XCTAssertEqual(empty.total, 0)
        XCTAssertTrue(empty.entries.isEmpty)
        XCTAssertEqual(empty.folder.path, c.path)
        try write(owner, Data("other".utf8))
        expect(.unavailable, try storage.report(for: prefix))
        XCTAssertNil(storage.freeBytes(for: prefix))
        XCTAssertNil(storage.finderURL(for: prefix, relativePath: []))
        try fm.removeItem(at: owner)
        expect(.unavailable, try storage.report(for: prefix))
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testReportOnlyIncludesAllocatedGuestBlocksWithNestedLargestFiles() throws {
        try seed()
        let game = c.appendingPathComponent("Program Files/示例/game #1%.pak")
        let save = c.appendingPathComponent("users/user/.save")
        let sparse = c.appendingPathComponent("sparse.bin")
        try write(game, Data(repeating: 1, count: 512 << 10))
        try write(save)
        try write(sparse, Data())
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 256 << 20)
        try handle.close()
        for url in [prefix.directory.appendingPathComponent("other"), state.appendingPathComponent("dxmt-cache/item"),
                    state.appendingPathComponent("home/prefix/system.reg"), home.appendingPathComponent("Downloads/outside")] {
            try write(url)
        }
        let report = try storage.report(for: prefix)
        XCTAssertEqual(report.total, try allocated(game) + allocated(save) + allocated(sparse))
        XCTAssertEqual(report.files, 3)
        XCTAssertEqual(report.folders, 4)
        XCTAssertEqual(report.entries.first?.name, "Program Files")
        XCTAssertEqual(report.entries.first?.files, 1)
        XCTAssertEqual(report.entries.first?.folders, 1)
        XCTAssertFalse(report.entries.contains { $0.kind == .prefixData })
        let row = try XCTUnwrap(report.largestFiles.first { $0.name == game.lastPathComponent })
        let parts = try XCTUnwrap(DarwinFEXStorage.relativePath(for: row, in: report))
        XCTAssertEqual(parts, ["Program Files", "示例", "game #1%.pak"])
        XCTAssertEqual(storage.finderURL(for: prefix, relativePath: parts)?.path, game.path)
        let sub = try storage.report(for: prefix, relativePath: ["Program Files"])
        XCTAssertEqual(sub.total, try allocated(game))
        XCTAssertEqual(DarwinFEXStorage.relativePath(for: row, in: sub), Array(parts.dropFirst()))
        XCTAssertNil(DarwinFEXStorage.relativePath(for: try XCTUnwrap(report.entries.first), in: sub))
    }

    func testWritableLogsCountByStatButAreNeverFinderTargets() throws {
        try seed()
        let log = c.appendingPathComponent("Logs/wine.log")
        let writable = c.appendingPathComponent("trace.log")
        let unreadable = c.appendingPathComponent("private.log")
        let shared = c.appendingPathComponent("Shared", isDirectory: true)
        for file in [log, writable, unreadable, shared.appendingPathComponent("skip.log")] { try write(file) }
        let parts = ["Logs", "wine.log"]
        XCTAssertEqual(storage.finderURL(for: prefix, relativePath: parts)?.path, log.path)
        for (file, mode) in [(log, 0o660), (writable, 0o666), (unreadable, 0o000), (shared, 0o770)] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        let report = try storage.report(for: prefix)
        let logBytes = try allocated(log)
        XCTAssertGreaterThan(logBytes, 0)
        XCTAssertEqual(report.total, try logBytes + allocated(writable) + allocated(unreadable))
        XCTAssertEqual(report.files, 3)
        XCTAssertEqual(report.folders, 1)
        XCTAssertEqual(try storage.report(for: prefix, relativePath: ["Logs"]).total, logBytes)
        let row = try XCTUnwrap(report.largestFiles.first { $0.name == "wine.log" })
        XCTAssertEqual(DarwinFEXStorage.relativePath(for: row, in: report), parts)
        for path in [parts, ["trace.log"], ["private.log"], ["Shared"], ["Shared", "skip.log"]] {
            XCTAssertNil(storage.finderURL(for: prefix, relativePath: path))
            expect(.unavailable, try storage.report(for: prefix, relativePath: path))
        }
    }

    func testFreeBytesUsesTheDriveVolumeWithoutScanning() throws {
        try seed()
        try write(c.appendingPathComponent("Logs/wine.log"))
        let noWalk = storageWith(.init(entries: 0, seconds: 0))
        expect(.budgetExceeded, try noWalk.report(for: prefix))
        let available = try XCTUnwrap(noWalk.freeBytes(for: prefix))
        var volume = statfs()
        XCTAssertEqual(statfs(c.path, &volume), 0)
        XCTAssertGreaterThanOrEqual(available, 0)
        XCTAssertEqual(available % Int64(volume.f_bsize), 0)
        XCTAssertLessThanOrEqual(available, Int64(volume.f_blocks) * Int64(volume.f_bsize))
        // A valid metadata volume is not a fallback for a removed or redirected C:.
        let moved = home.appendingPathComponent("Moved", isDirectory: true)
        try fm.moveItem(at: c, to: moved)
        XCTAssertNil(noWalk.freeBytes(for: prefix))
        try fm.createSymbolicLink(at: c, withDestinationURL: moved)
        XCTAssertNil(noWalk.freeBytes(for: prefix))
    }

    func testVolumeAccountingUsesAvailableBlocksAndRejectsInvalidValues() {
        var volume = statfs()
        volume.f_bsize = 4096
        volume.f_bfree = 20
        volume.f_bavail = 7
        XCTAssertNil(DarwinFEXStorage.availableBytes(on: volume))
        volume.f_flags = UInt32(MNT_LOCAL)
        XCTAssertEqual(DarwinFEXStorage.availableBytes(on: volume), 7 * 4096)
        volume.f_bavail = 0
        XCTAssertEqual(DarwinFEXStorage.availableBytes(on: volume), 0)
        volume.f_bavail = UInt64(Int64.max) / 4096 + 1
        XCTAssertNil(DarwinFEXStorage.availableBytes(on: volume))
        volume.f_bsize = 0
        XCTAssertNil(DarwinFEXStorage.availableBytes(on: volume))
    }

    func testDeviceAndOwnerBoundaryWithoutMountingAnotherVolume() {
        var info = stat()
        info.st_uid = getuid()
        info.st_dev = 1
        info.st_nlink = 1
        for mode in [S_IFREG | 0o660, S_IFDIR | 0o700] {
            info.st_mode = mode
            XCTAssertTrue(DarwinFEXStorage.canMeasure(info, on: 1))
            XCTAssertFalse(DarwinFEXStorage.canMeasure(info, on: 2))
            info.st_uid = getuid() &+ 1
            XCTAssertFalse(DarwinFEXStorage.canMeasure(info, on: 1))
            info.st_uid = getuid()
        }
    }

    func testRejectsLinksSpecialFilesAndDownloadsShadowWithoutOpeningThem() throws {
        try seed()
        let foreign = home.appendingPathComponent("Outside/private.txt")
        try write(foreign)
        try fm.createSymbolicLink(at: c.appendingPathComponent("redirect"), withDestinationURL: foreign.deletingLastPathComponent())
        try fm.createSymbolicLink(at: c.appendingPathComponent("file-link"), withDestinationURL: foreign)
        try fm.linkItem(at: foreign, to: c.appendingPathComponent("hard"))
        XCTAssertEqual(mkfifo(c.appendingPathComponent("pipe").path, 0o600), 0)
        let download = ["users", "user", "Downloads"]
        try write(c.appendingPathComponent("users/user/Downloads/local.bin"))
        XCTAssertEqual(try storage.report(for: prefix).files, 1)
        prefix.metadata.settings.keepFEXDownloadsInPrefix = false
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        XCTAssertEqual(try storage.report(for: prefix).files, 0)
        for path in [["redirect"], ["redirect", "private.txt"], ["file-link"], ["hard"], ["pipe"],
                     download, download + ["local.bin"], ["USERS", "USER", "downloads"]] {
            XCTAssertNil(storage.finderURL(for: prefix, relativePath: path))
            expect(.unavailable, try storage.report(for: prefix, relativePath: path))
        }
        prefix.metadata.settings.foldersKeptInPrefix.append(.downloads)
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        XCTAssertEqual(try storage.report(for: prefix).files, 1)
        XCTAssertEqual(try storage.report(for: prefix, relativePath: download).files, 1)
        XCTAssertNotNil(storage.finderURL(for: prefix, relativePath: download))
    }

    func testBusyIsDistinctFromMissingAndLockIsReleased() throws {
        try seed()
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        expect(.busy, try storage.report(for: prefix))
        XCTAssertNil(storage.freeBytes(for: prefix))
        XCTAssertNil(storage.finderURL(for: prefix, relativePath: []))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertNoThrow(try storage.report(for: prefix))
        XCTAssertNotNil(storage.freeBytes(for: prefix))
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    }

    func testRelativeComponentsAndChangedTargetsFailClosed() throws {
        try seed()
        let folder = c.appendingPathComponent("Game", isDirectory: true)
        try write(folder.appendingPathComponent("asset"))
        let report = try storage.report(for: prefix)
        let parts = try XCTUnwrap(DarwinFEXStorage.relativePath(for: XCTUnwrap(report.largestFiles.first), in: report))
        XCTAssertEqual(storage.finderURL(for: prefix, relativePath: ["Game"])?.path, folder.path)
        for path in [[""], ["."], [".."], ["Game", ".."], ["Game/asset"], ["/"], ["Z:"], ["C:\\Game"],
                     ["Game\0ignored"], ["asset\n"], [String(repeating: "x", count: 256)]] {
            expect(.unavailable, try storage.report(for: prefix, relativePath: path))
            XCTAssertNil(storage.finderURL(for: prefix, relativePath: path))
        }
        let moved = home.appendingPathComponent("Moved")
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
        XCTAssertNil(storage.finderURL(for: prefix, relativePath: parts))
        expect(.unavailable, try storage.report(for: prefix, relativePath: ["Game"]))
        XCTAssertEqual(try storage.report(for: prefix).files, 0)
    }

    func testWrongRuntimeTargetUUIDAndLocalWineMarkersAreRefused() throws {
        try seed()
        for id in ["vm", "wine"] {
            var other = prefix!
            other.metadata.runtimeID = id
            expect(.unavailable, try storage.report(for: other))
            XCTAssertNil(storage.freeBytes(for: other))
            XCTAssertNil(storage.finderURL(for: other, relativePath: []))
        }
        var wrong = prefix!
        wrong.metadata.runnerTarget = "other"
        expect(.unavailable, try storage.report(for: wrong))
        var stale = prefix.metadata
        stale.id = UUID()
        try write(metadata, JSONEncoder().encode(stale))
        expect(.unavailable, try storage.report(for: prefix))
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        try write(prefix.directory.appendingPathComponent("system.reg"))
        expect(.unavailable, try storage.report(for: prefix))
    }

    func testBoundedReportsAndCancellationNeverPublishPartialTotals() throws {
        try seed()
        for i in 0..<14 { try write(c.appendingPathComponent("Data/\(i)")) }
        try write(c.appendingPathComponent("Other"))
        let full = try storage.report(for: prefix)
        XCTAssertEqual(full.files, 15)
        XCTAssertEqual(full.largestFiles.count, PrefixStorage.largestFileCount)
        expect(.budgetExceeded, try storageWith(.init(entries: 3)).report(for: prefix))
        expect(.budgetExceeded, try storageWith(.init(rows: 1)).report(for: prefix))
        expect(.budgetExceeded, try storageWith(.init(depth: 1)).report(for: prefix))
        expect(.budgetExceeded, try storageWith(.init(seconds: 0)).report(for: prefix))
        expect(.cancelled, try storage.report(for: prefix, isCancelled: { true }))
        let counter = LockedBox<Int>(0)
        expect(.cancelled, try storage.report(for: prefix, isCancelled: {
            counter.set(counter.get() + 1)
            return counter.get() >= 5
        }))
        XCTAssertEqual(try storage.report(for: prefix).total, full.total)
    }
}
