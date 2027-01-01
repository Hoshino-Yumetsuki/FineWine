// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXTreeCopyTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private var source, target: DarwinFEXLocalDirectory!
    private let progress = CopyProgress()
    private var tree: DarwinFEXTreeCopy { DarwinFEXTreeCopy(progress: progress) }

    override func setUpWithError() throws {
        let root = try DarwinFEXLocalDirectory(box.root)
        source = try root.directory("source", create: true)
        target = try root.directory("target", create: true)
    }

    func testMeasureAndCopyShareProgressAcrossTreesWithoutFollowingWineLinks() throws {
        let home = box.root.appendingPathComponent("source/home/prefix")
        let file = home.appendingPathComponent("drive_c/存档.ini")
        box.write("save", to: file)
        let devices = home.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        box.write("image", to: box.root.appendingPathComponent("source/icons/one.png"))

        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        let guest = try tree.measureTree("home", from: source)
        let icons = try tree.measureTree("icons", from: source)
        XCTAssertEqual(guest.bytes, 4)
        XCTAssertEqual(guest.allocated, info.st_blocks * Int64(DEV_BSIZE))
        XCTAssertEqual(icons.bytes, 5)
        XCTAssertEqual(progress.totalBytes, 0)
        XCTAssertEqual(progress.copiedBytes, 0)
        XCTAssertFalse(try target.exists("home"))

        progress.setTotal(guest.bytes + icons.bytes)
        let fallback = DarwinFEXTreeCopy(progress: progress) { _, _, _ in errno = EXDEV; return -1 }
        try fallback.copyTree("home", from: source, to: target)
        XCTAssertEqual(progress.copiedBytes, guest.bytes)
        let copied = box.root.appendingPathComponent("target/home/prefix")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copied.appendingPathComponent("dosdevices/z:").path), "/")
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("drive_c/存档.ini")), Data("save".utf8))
        try tree.copyTree("icons", from: source, to: target)
        XCTAssertEqual(progress.totalBytes, 9)
        XCTAssertEqual(progress.copiedBytes, 9)
    }

    func testBothPassesRejectNonLeafRootsUnsafeLinksAndHardLinks() throws {
        let home = try source.directory("home", create: true)
        let nested = try home.directory("nested", create: true)
        try nested.create("file", data: Data([1]))
        let file = box.root.appendingPathComponent("source/home/nested/file")
        try fm.linkItem(at: file, to: box.root.appendingPathComponent("other"))
        let devices = box.root.appendingPathComponent("source/unsafe/prefix/dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        for name in [".", "..", "home/nested", "home\0ignored", "home", "unsafe"] {
            XCTAssertThrowsError(try tree.measureTree(name, from: source), name)
            XCTAssertThrowsError(try tree.copyTree(name, from: source, to: target), name)
        }
        XCTAssertEqual(progress.copiedBytes, 0)
    }

    func testBothPassesIgnoreMismatchedBackupsAndCopyRebindsCommittedInode() throws {
        let name = GameFileBackups.folderName
        let history = try source.directory(name, create: true)
        try history.create("original", data: Data([1, 2]))
        var info = stat()
        XCTAssertEqual(fstatat(history.fd, "original", &info, AT_SYMLINK_NOFOLLOW), 0)
        let key = DarwinFEXGameFiles.BackupName(inode: info.st_ino)
        let valid = key.filename(for: key.inode)
        XCTAssertEqual(renameat(history.fd, "original", history.fd, valid), 0)
        let draft = DarwinFEXGameFiles.BackupName(inode: info.st_ino)
        try history.create(draft.filename(for: draft.inode), data: Data([3]))

        let totals = try tree.measureTree(name, from: source)
        XCTAssertEqual(totals.bytes, 2)
        XCTAssertEqual(totals.allocated, info.st_blocks * Int64(DEV_BSIZE))
        progress.setTotal(totals.bytes)
        let fallback = DarwinFEXTreeCopy(progress: progress) { _, _, _ in errno = EXDEV; return -1 }
        try fallback.copyTree(name, from: source, to: target)
        let folder = box.root.appendingPathComponent("target/" + name)
        let files = try fm.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 1)
        let copied = try XCTUnwrap(files.first)
        XCTAssertEqual(lstat(folder.appendingPathComponent(copied).path, &info), 0)
        XCTAssertEqual(copied, key.filename(for: info.st_ino))
        XCTAssertNotEqual(copied, valid)
        XCTAssertEqual(progress.copiedBytes, totals.bytes)
    }

    func testCancellationStopsEitherPassBeforeCreatingOutput() throws {
        _ = try source.directory("home", create: true)
        progress.cancel()
        XCTAssertThrowsError(try tree.measureTree("home", from: source)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertThrowsError(try tree.copyTree("home", from: source, to: target)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertFalse(try target.exists("home"))
    }

    func testCancellationDuringSingleLargeFallbackFile() throws {
        let home = try source.directory("home", create: true)
        try home.create("large", data: Data())
        let size: Int64 = 64 << 20
        let file = box.root.appendingPathComponent("source/home/large")
        XCTAssertEqual(truncate(file.path, size), 0)
        let totals = try tree.measureTree("home", from: source)
        XCTAssertEqual(totals.bytes, size)
        progress.setTotal(size)
        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { [progress] in
            ready.signal()
            while progress.copiedBytes == 0 && !progress.isCancelled { usleep(100) }
            progress.cancel()
        }
        defer { progress.cancel() }
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
        let fallback = DarwinFEXTreeCopy(progress: progress) { _, _, _ in errno = ENOTSUP; return -1 }
        XCTAssertThrowsError(try fallback.copyTree("home", from: source, to: target)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertGreaterThan(progress.copiedBytes, 0)
        XCTAssertLessThan(progress.copiedBytes, size)
    }
}
