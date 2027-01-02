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

    func testLiveMesaCacheIsAbsentFromMeasurementFingerprintsAndCopy() throws {
        let home = box.root.appendingPathComponent("source/home")
        let keep = [".cache/mesa-old/save", "prefix/drive_c/Game/.cache/mesa/save"]
        for name in keep { box.write("save", to: home.appendingPathComponent(name)) }
        let before = try tree.measureTree("home", from: source)
        let digest = try tree.fingerprint("home", from: source)

        let shader = home.appendingPathComponent(".cache/mesa/mesa_shader_cache/index")
        box.write(Data(repeating: 7, count: (1 << 20) + 17), to: shader)
        let measured = try tree.measureTree("home", from: source)
        XCTAssertEqual(measured.bytes, before.bytes)
        XCTAssertEqual(measured.allocated, before.allocated)
        progress.beginVerification(.max) // Do not cap the counter at the expected size.
        XCTAssertEqual(try tree.fingerprint("home", from: source), digest)
        XCTAssertEqual(progress.stage.completedBytes, before.bytes)
        progress.endVerification()

        try tree.copyTree("home", from: source, to: target)
        XCTAssertEqual(progress.copiedBytes, before.bytes)
        let copied = box.root.appendingPathComponent("target/home")
        XCTAssertFalse(fm.fileExists(atPath: copied.appendingPathComponent(".cache/mesa").path))
        for name in keep { XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent(name)), Data("save".utf8)) }

        let identity = try tree.fingerprint("home", from: source, contents: false)
        try Data([1]).write(to: shader)
        XCTAssertEqual(try tree.fingerprint("home", from: source, contents: false), identity)
    }

    func testMesaNameDoesNotExemptFilesOrLinksFromGuestRules() throws {
        let mesa = box.root.appendingPathComponent("source/home/.cache/mesa")
        box.write("save", to: mesa)
        XCTAssertEqual(try tree.measureTree("home", from: source).bytes, 4)
        try fm.removeItem(at: mesa)
        try fm.createSymbolicLink(atPath: mesa.path, withDestinationPath: "../prefix")
        XCTAssertThrowsError(try tree.measureTree("home", from: source))
        XCTAssertThrowsError(try tree.fingerprint("home", from: source))
        XCTAssertThrowsError(try tree.fingerprint("home", from: source, contents: false))
        XCTAssertThrowsError(try tree.copyTree("home", from: source, to: target))
    }

    func testPortableFingerprintBindsTreeShapeNamesAndEmptyEntriesNotCreationOrder() throws {
        for (root, names) in [("source", ["a", "b"]), ("target", ["b", "a"])] {
            let home = box.root.appendingPathComponent(root + "/home")
            for name in names { box.write(name, to: home.appendingPathComponent("存档/" + name)) }
            try fm.createDirectory(at: home.appendingPathComponent("empty"), withIntermediateDirectories: false)
        }
        let original = try tree.fingerprint("home", from: source)
        // A manifest written by another build must use the same tree encoding.
        XCTAssertEqual(original.base64EncodedString(), "s6/4JKRHz5jtnuFd/4lUfHj3ML2Z0SHwZQ6oID5cxQ8=")
        XCTAssertEqual(try tree.fingerprint("home", from: target), original)
        XCTAssertNotEqual(try tree.fingerprint("home", from: source, contents: false),
                          try tree.fingerprint("home", from: target, contents: false))

        let home = box.root.appendingPathComponent("target/home")
        let a = home.appendingPathComponent("存档/a"), b = home.appendingPathComponent("存档/b")
        try fm.moveItem(at: a, to: home.appendingPathComponent("a"))
        XCTAssertNotEqual(try tree.fingerprint("home", from: target), original)
        try fm.moveItem(at: home.appendingPathComponent("a"), to: a)
        try fm.moveItem(at: b, to: home.appendingPathComponent("存档/c"))
        XCTAssertNotEqual(try tree.fingerprint("home", from: target), original)
        try fm.moveItem(at: home.appendingPathComponent("存档/c"), to: b)
        let empty = home.appendingPathComponent("empty")
        try fm.removeItem(at: empty)
        XCTAssertNotEqual(try tree.fingerprint("home", from: target), original)
        try Data().write(to: empty)
        XCTAssertNotEqual(try tree.fingerprint("home", from: target), original)
    }

    func testFingerprintsDetectSameSizeSaveEditBeyondFirstChunkWithoutCountingCopyBytes() throws {
        let slot = box.root.appendingPathComponent("source/home/slot.sav")
        let size = (2 << 20) + 17
        box.write(Data(repeating: 0xAB, count: size), to: slot)
        progress.setTotal(100)
        progress.finishFile(7)
        let local = try tree.fingerprint("home", from: source, contents: false)
        let original = try tree.fingerprint("home", from: source)
        XCTAssertEqual(try tree.fingerprint("home", from: source, contents: false), local)

        let file = try FileHandle(forWritingTo: slot)
        try file.seek(toOffset: UInt64(size - 1))
        try file.write(contentsOf: Data([0xCD]))
        try file.close()
        XCTAssertEqual(try tree.measureTree("home", from: source).bytes, Int64(size))
        XCTAssertNotEqual(try tree.fingerprint("home", from: source), original)
        XCTAssertNotEqual(try tree.fingerprint("home", from: source, contents: false), local)
        try Data(repeating: 0xAB, count: size).write(to: slot, options: .atomic)
        XCTAssertEqual(try tree.fingerprint("home", from: source), original)
        XCTAssertNotEqual(try tree.fingerprint("home", from: source, contents: false), local)
        XCTAssertEqual(progress.copiedBytes, 7)
        XCTAssertEqual(progress.totalBytes, 100)
    }

    func testLightweightFingerprintNeedsNoReadAccessToRegularFileContents() throws {
        let slot = box.root.appendingPathComponent("source/home/private.sav")
        box.write("save", to: slot)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: slot.path)
        XCTAssertEqual(try tree.fingerprint("home", from: source, contents: false).count, 32)
    }

    func testFingerprintUsesAllowedLinkTextWithoutReadingItsDestination() throws {
        let fonts = box.root.appendingPathComponent("source/home/prefix/drive_c/windows/Fonts")
        try fm.createDirectory(at: fonts, withIntermediateDirectories: true)
        let link = fonts.appendingPathComponent("NotInstalled.ttf")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/System/Library/Fonts/NotInstalled.ttf")
        let first = try tree.fingerprint("home", from: source)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/System/Library/Fonts/Supplemental/NotInstalled.ttf")
        XCTAssertNotEqual(try tree.fingerprint("home", from: source), first)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/tmp/NotInstalled.ttf")
        for contents in [true, false] {
            XCTAssertThrowsError(try tree.fingerprint("home", from: source, contents: contents))
        }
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
            for contents in [true, false] {
                XCTAssertThrowsError(try tree.fingerprint(name, from: source, contents: contents), name)
                XCTAssertThrowsError(try DarwinFEXTreeCopy(archive: true).fingerprint(name, from: source, contents: contents), name)
            }
            XCTAssertThrowsError(try tree.copyTree(name, from: source, to: target), name)
        }
        XCTAssertEqual(progress.copiedBytes, 0)
    }

    private func makeBackup(in history: DarwinFEXLocalDirectory) throws -> DarwinFEXGameFiles.BackupName {
        try history.create("original", data: Data([1, 2]))
        var info = stat()
        XCTAssertEqual(fstatat(history.fd, "original", &info, AT_SYMLINK_NOFOLLOW), 0)
        let key = DarwinFEXGameFiles.BackupName(inode: info.st_ino)
        let valid = key.filename(for: key.inode)
        XCTAssertEqual(renameat(history.fd, "original", history.fd, valid), 0)
        return key
    }

    func testBothPassesIgnoreMismatchedBackupsAndCopyRebindsCommittedInode() throws {
        let name = GameFileBackups.folderName
        let history = try source.directory(name, create: true)
        let key = try makeBackup(in: history)
        let valid = key.filename(for: key.inode)
        var info = stat()
        XCTAssertEqual(fstatat(history.fd, valid, &info, AT_SYMLINK_NOFOLLOW), 0)
        let original = try tree.fingerprint(name, from: source)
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
        XCTAssertEqual(try tree.fingerprint(name, from: source), original)
        XCTAssertEqual(try tree.fingerprint(name, from: target), original)
    }

    func testPlainFolderCopyKeepsArchiveHistoryPortableAndRebindsOnlyOnRestore() throws {
        let name = GameFileBackups.folderName
        let key = try makeBackup(in: source.directory(name, create: true))
        let filename = key.filename(for: key.inode)
        let expected = try tree.fingerprint(name, from: source)
        let finder = try DarwinFEXLocalDirectory(box.root).directory("finder", create: true)
        let copied = box.root.appendingPathComponent("finder/" + name)
        try fm.copyItem(at: box.root.appendingPathComponent("source/" + name), to: copied)
        let backup = copied.appendingPathComponent(filename)
        var info = stat()
        XCTAssertEqual(lstat(backup.path, &info), 0)
        XCTAssertNotEqual(info.st_ino, key.inode)
        XCTAssertEqual(try tree.measureTree(name, from: finder).bytes, 0)
        XCTAssertNotEqual(try tree.fingerprint(name, from: finder), expected)

        let archive = DarwinFEXTreeCopy(progress: progress, archive: true)
        XCTAssertEqual(try archive.measureTree(name, from: finder).bytes, 2)
        XCTAssertEqual(try archive.fingerprint(name, from: finder), expected)
        try archive.copyTree(name, from: finder, to: target)
        XCTAssertEqual(progress.copiedBytes, 2)
        let restored = box.root.appendingPathComponent("target/" + name)
        let entries = try fm.contentsOfDirectory(at: restored, includingPropertiesForKeys: nil)
        XCTAssertEqual(entries.count, 1)
        let file = try XCTUnwrap(entries.first)
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(file.lastPathComponent, key.filename(for: info.st_ino))
        XCTAssertEqual(try Data(contentsOf: file), Data([1, 2]))
        XCTAssertEqual(try tree.fingerprint(name, from: target), expected)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copied.path), [filename])

        for other in ["\(key.stamp + 1)-\(key.inode)-\(key.id.uuidString).bak",
                      "\(key.stamp)-\(key.inode)-\(UUID().uuidString).bak"] {
            let changed = copied.appendingPathComponent(other)
            try fm.moveItem(at: backup, to: changed)
            XCTAssertNotEqual(try archive.fingerprint(name, from: finder), expected)
            try fm.moveItem(at: changed, to: backup)
        }
        try fm.setAttributes([.posixPermissions: 0o660], ofItemAtPath: backup.path)
        XCTAssertThrowsError(try archive.measureTree(name, from: finder))
        XCTAssertThrowsError(try archive.fingerprint(name, from: finder))
    }

    func testRebindingSameTimestampBackupsCannotReorderThePortableDigest() throws {
        let name = GameFileBackups.folderName
        let first = try source.directory(name, create: true), second = try target.directory(name, create: true)
        let a = UUID().uuidString, b = UUID().uuidString
        try first.create("123-1-\(a).bak", data: Data([1]))
        try first.create("123-2-\(b).bak", data: Data([2]))
        try second.create("123-2-\(a).bak", data: Data([1]))
        try second.create("123-1-\(b).bak", data: Data([2]))
        let archive = DarwinFEXTreeCopy(archive: true)
        XCTAssertEqual(try archive.measureTree(name, from: source).bytes, 2)
        XCTAssertEqual(try archive.fingerprint(name, from: source), try archive.fingerprint(name, from: target))
    }

    func testCancellationStopsEitherPassBeforeCreatingOutput() throws {
        _ = try source.directory("home", create: true)
        progress.cancel()
        for contents in [true, false] {
            XCTAssertThrowsError(try tree.fingerprint("home", from: source, contents: contents)) {
                XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
            }
        }
        XCTAssertThrowsError(try tree.measureTree("home", from: source)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertThrowsError(try tree.copyTree("home", from: source, to: target)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertFalse(try target.exists("home"))
    }

    func testCancellationDuringSingleLargeFingerprint() throws {
        let home = try source.directory("home", create: true)
        try home.create("large", data: Data())
        let file = box.root.appendingPathComponent("source/home/large")
        XCTAssertEqual(truncate(file.path, 1 << 30), 0)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(10)) { [progress] in
            progress.cancel()
        }
        XCTAssertThrowsError(try tree.fingerprint("home", from: source)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage))
        }
        XCTAssertEqual(progress.copiedBytes, 0)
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
