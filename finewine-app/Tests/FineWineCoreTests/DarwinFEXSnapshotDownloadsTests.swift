// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXSnapshotDownloadsTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private var guest: DarwinFEXLocalDirectory!
    private var prefix: Prefix!
    private var downloads: URL { box.root.appendingPathComponent("FEX/home/prefix/drive_c/users/user/Downloads") }

    override func setUpWithError() throws {
        guest = try DarwinFEXLocalDirectory(box.root).directory("FEX", create: true)
        var metadata = PrefixMetadata(name: "Original", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = RuntimeStore.fexTarget
        metadata.settings.keepFEXDownloadsInPrefix = false
        prefix = Prefix(metadata: metadata, directory: box.root.appendingPathComponent("Original"))

        // Let isShared(in:) find the grant without writing to the app's defaults.
        let suite = "FineWineTests.SnapshotDownloads.\(prefix.id.uuidString)"
        let choices = try XCTUnwrap(UserDefaults(suiteName: suite))
        DarwinFEXDownloads.recordChoice(in: prefix, defaults: choices)
        UserDefaults.standard.addSuite(named: suite)
        addTeardownBlock {
            UserDefaults.standard.removeSuite(named: suite)
            choices.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: prefix))
    }

    private func assertConflict(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try DarwinFEXSnapshotDownloads.validate(guest, for: prefix), file: file, line: line) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("snapshot.fex_downloads_conflict")), file: file, line: line)
        }
    }

    func testMissingAndEmptyDirectoriesAreLeftAlone() throws {
        try DarwinFEXSnapshotDownloads.validate(guest, for: prefix)
        XCTAssertFalse(try guest.exists("home"))
        try fm.createDirectory(at: downloads.deletingLastPathComponent(), withIntermediateDirectories: true)
        try DarwinFEXSnapshotDownloads.validate(guest, for: prefix)
        XCTAssertFalse(fm.fileExists(atPath: downloads.path))
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        try DarwinFEXSnapshotDownloads.validate(guest, for: prefix)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: downloads.path), [])
    }

    func testHiddenFileConflictsOnlyWithAnActiveGrantForThisPrefix() throws {
        let file = downloads.appendingPathComponent(".hidden")
        box.write("keep", to: file)
        var moved = prefix!
        moved.directory = box.root.appendingPathComponent("Moved")
        try DarwinFEXSnapshotDownloads.validate(guest, for: moved)
        var unshared = prefix!
        unshared.metadata.settings.keepFEXDownloadsInPrefix = true
        try DarwinFEXSnapshotDownloads.validate(guest, for: unshared)
        assertConflict()
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: prefix))
    }

    func testEmptySubfolderStillCountsAsContent() throws {
        try fm.createDirectory(at: downloads.appendingPathComponent("folder"), withIntermediateDirectories: true)
        assertConflict()
    }

    func testRegularFileIsNotADirectory() throws {
        box.write("keep", to: downloads)
        assertConflict()
        XCTAssertEqual(try Data(contentsOf: downloads), Data("keep".utf8))
    }

    func testRejectsDanglingLinkAndLinkToEmptyDirectory() throws {
        let target = box.root.appendingPathComponent("outside")
        try fm.createDirectory(at: downloads.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: downloads.path, withDestinationPath: target.path)
        assertConflict()
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        assertConflict()
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: downloads.path), target.path)
    }

    func testRejectsLinkedAncestorEvenWhenDownloadsIsMissing() throws {
        let user = downloads.deletingLastPathComponent()
        let target = box.root.appendingPathComponent("outside")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.createDirectory(at: user.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: user.path, withDestinationPath: target.path)
        assertConflict()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [])
    }

    func testUnreadableDirectoryIsNotAssumedEmpty() throws {
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: downloads.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: downloads.path) }
        assertConflict()
    }
}
