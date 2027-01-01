// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// No runner, game, real HOME or user documents. Even the public-font link is dangling.
final class DarwinFEXDuplicateTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private lazy var store = PrefixStore(paths: box.paths)
    private var source: Prefix!
    private var states: DarwinFEXShaderCaches!
    private var root: URL { box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath) }
    private func state(_ p: Prefix) -> URL { root.appendingPathComponent(p.id.uuidString.lowercased()) }
    private var state: URL { state(source) }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private let text = "存档/test.ini"
    private var files: DarwinFEXGameFiles { DarwinFEXGameFiles(environment: [:], home: box.root, isolated: false) }
    private let original = Data("Mode=1\r\n".utf8)
    private let edited = Data("Mode=2\r\n".utf8)

    override func setUpWithError() throws {
        let env = ["HOME": box.root.path]
        states = try DarwinFEXShaderCaches(environment: env, isolated: false)
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: env, isolated: false, capacity: { _ in .max })
        var prefix = try store.create(name: "Original", runtimeID: RuntimeStore.fexRunnerID)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.programs = [Program(name: "App", windowsPath: #"C:\App.exe"#, shortcutPath: "original.app")]
        prefix.metadata.settings.keepFEXDownloadsInPrefix = false
        prefix.metadata.tagIDs = [UUID()]
        prefix.metadata.steamAppID = "1"
        try store.save(prefix)
        source = prefix
        box.write(prefix.directory.path, to: state.appendingPathComponent("runner.owner"))
        for folder in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.appendingPathComponent("runner.owner").path)
        for file in [".finewine-ready", ".update-timestamp", "system.reg", "user.reg", "drive_c/windows/system32/kernel32.dll"] {
            box.write(file, to: state.appendingPathComponent("home/prefix/" + file))
        }
        box.write("save", to: drive.appendingPathComponent(text))
        box.write("cached", to: state.appendingPathComponent("dxmt-cache/cache"))
        box.write("transient", to: state.appendingPathComponent("request-other/input.exe"))
        box.write("icon", to: source.directory.appendingPathComponent("fex-program-icons/saved.png"))
        let devices = state.appendingPathComponent("home/prefix/dosdevices")
        let fonts = drive.appendingPathComponent("windows/Fonts")
        for folder in [devices, fonts] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        try fm.createSymbolicLink(atPath: fonts.appendingPathComponent("Test.ttf").path,
                                  withDestinationPath: "/System/Library/Fonts/Supplemental/Test.ttf")
    }

    private func duplicate(using operation: DarwinFEXDuplicate? = nil) throws -> Prefix {
        try store.duplicateFEX(source, as: "Copy", using: operation ?? DarwinFEXDuplicate(states: states))
    }

    private func unchanged() throws {
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [source.id.uuidString.lowercased()])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.prefixes.path), [source.directory.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: drive.appendingPathComponent(text)), Data("save".utf8))
    }

    func testIndependentOwnerGuestHistoryAndPrograms() throws {
        let before = try saveConfig()
        let sourceBackup = try XCTUnwrap(before.backups.first)
        source.metadata.programs.removeAll() // stale caller; copy what is on disk
        let saved = try XCTUnwrap(store.load(directory: source.directory))
        let copy = try duplicate()
        XCTAssertEqual(store.load(directory: copy.directory), copy)
        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.metadata.tagIDs, saved.metadata.tagIDs)
        XCTAssertNil(copy.metadata.steamAppID)
        XCTAssertTrue(copy.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertNotEqual(try XCTUnwrap(copy.metadata.programs.first).id, saved.metadata.programs.first?.id)
        XCTAssertNil(copy.metadata.programs.first?.shortcutPath)
        XCTAssertEqual(try Data(contentsOf: copy.directory.appendingPathComponent("fex-program-icons/saved.png")), Data("icon".utf8))
        XCTAssertFalse(fm.fileExists(atPath: copy.driveC.path))
        let guest = state(copy)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: guest.path)), ["runner.owner", "home", GameFileBackups.folderName])
        XCTAssertEqual(try Data(contentsOf: guest.appendingPathComponent("runner.owner")), Data(copy.directory.path.utf8))
        let opened = try openConfig(in: copy)
        XCTAssertEqual(opened.data, edited)
        XCTAssertEqual(opened.backups.count, 1)
        let backup = try XCTUnwrap(opened.backups.first)
        XCTAssertTrue(backup.url.path.hasPrefix(guest.appendingPathComponent(GameFileBackups.folderName).path + "/"))
        XCTAssertEqual(backup.date, sourceBackup.date)
        let restored = try files.restore(backup, replacing: opened, in: copy)
        XCTAssertEqual(restored.data, original)
        XCTAssertEqual(restored.backups.count, 2)
        XCTAssertEqual(try openConfig(in: copy).data, original)
        let unchanged = try openConfig(in: saved)
        XCTAssertEqual(unchanged.data, edited)
        XCTAssertEqual(unchanged.backups, before.backups)
        XCTAssertEqual(try Data(contentsOf: sourceBackup.url), original)
        XCTAssertEqual(try Data(contentsOf: guest.appendingPathComponent("home/prefix/user.reg")), Data("user.reg".utf8))
        let cloned = try XCTUnwrap(DarwinFEXDrive(environment: ["HOME": box.root.path], isolated: false).url(for: copy))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: cloned.appendingPathComponent("windows/Fonts/Test.ttf").path),
                       "/System/Library/Fonts/Supplemental/Test.ttf")
        let file = cloned.appendingPathComponent(text)
        XCTAssertEqual(try Data(contentsOf: file), Data("save".utf8))
        try Data("new".utf8).write(to: file)
        XCTAssertEqual(try Data(contentsOf: drive.appendingPathComponent(text)), Data("save".utf8))
        XCTAssertEqual(store.load(directory: source.directory), saved)
        XCTAssertThrowsError(try self.duplicate())
    }

    private func openConfig(in prefix: Prefix) throws -> DarwinFEXGameFiles.Snapshot {
        let rows = try files.scan(.documents, in: prefix).flatMap(\.files)
        let file = try XCTUnwrap(rows.first { $0.url.lastPathComponent == "video.ini" })
        return try files.open(file, in: prefix)
    }

    private func saveConfig() throws -> DarwinFEXGameFiles.Snapshot {
        box.write(original, to: drive.appendingPathComponent("users/user/Documents/My Games/示例/video.ini"))
        let first = try openConfig(in: source)
        XCTAssertTrue(first.backups.isEmpty)
        return try files.save(edited, replacing: first, in: source)
    }

    func testDuplicateDoesNotPromoteUncommittedOrMismatchedBackups() throws {
        let saved = try saveConfig()
        let committed = try XCTUnwrap(saved.backups.first)
        let folder = committed.url.deletingLastPathComponent()
        // Before RENAME_SWAP the draft names the live file's inode, not its own.
        let live = try XCTUnwrap(saved.file.fexIdentity?.inode)
        let draft = folder.appendingPathComponent("2222222222222222-\(live)-\(UUID().uuidString).bak")
        // A second record claims the inode of a different, committed backup.
        var info = stat()
        XCTAssertEqual(lstat(committed.url.path, &info), 0)
        let mismatch = folder.appendingPathComponent("2222222222222223-\(info.st_ino)-\(UUID().uuidString).bak")
        box.write("partial", to: draft)
        box.write("wrong", to: mismatch)
        XCTAssertEqual(try openConfig(in: source).backups, [committed])

        let ordinary = DarwinFEXDuplicate(states: states) { _, _, _ in errno = ENOTSUP; return -1 }
        let copy = try duplicate(using: ordinary)
        let opened = try openConfig(in: copy)
        XCTAssertEqual(opened.backups.map(\.date), [committed.date])
        let backup = try XCTUnwrap(opened.backups.first)
        XCTAssertEqual(try files.restore(backup, replacing: opened, in: copy).data, original)
        XCTAssertEqual(try openConfig(in: source).data, edited)
        XCTAssertEqual(try openConfig(in: source).backups, [committed])
        XCTAssertEqual(try Data(contentsOf: draft), Data("partial".utf8))
        XCTAssertEqual(try Data(contentsOf: mismatch), Data("wrong".utf8))
    }

    func testCannotClaimBusyOrUnownedState() throws {
        try states.withState(id: source.id, directory: source.directory, exclusive: true) { _, _, _, _ in
            XCTAssertThrowsError(try self.duplicate()) { XCTAssertEqual($0.localizedDescription, tr("runner.fex.busy")) }
        }
        try unchanged()
        try Data("foreign".utf8).write(to: state.appendingPathComponent("runner.owner"))
        XCTAssertThrowsError(try duplicate())
        try unchanged()
    }

    func testRejectsGuestEscapesHardLinksAndPartialBootstrap() throws {
        let external = box.root.appendingPathComponent("Never copy")
        box.write("untouched", to: external)
        let leaf = drive.appendingPathComponent("outside")
        try fm.createSymbolicLink(at: leaf, withDestinationURL: external)
        XCTAssertThrowsError(try duplicate())
        try unchanged()
        try fm.removeItem(at: leaf)
        try fm.linkItem(at: external, to: leaf)
        XCTAssertThrowsError(try duplicate())
        try unchanged()
        try fm.removeItem(at: leaf)
        try fm.removeItem(at: state.appendingPathComponent("home/prefix/.finewine-ready"))
        XCTAssertThrowsError(try duplicate())
        try unchanged()
        XCTAssertEqual(try Data(contentsOf: external), Data("untouched".utf8))
    }

    func testNoCloneVolumeAndInterruptedCopy() throws {
        var files = 0
        let fail = DarwinFEXDuplicate(states: states) { _, _, _ in files += 1; errno = files < 3 ? ENOTSUP : ENOSPC; return -1 }
        XCTAssertThrowsError(try duplicate(using: fail))
        XCTAssertEqual(files, 3)
        try unchanged()
        let ordinary = DarwinFEXDuplicate(states: states) { _, _, _ in errno = ENOTSUP; return -1 }
        let result = try duplicate(using: ordinary)
        XCTAssertEqual(try Data(contentsOf: state(result).appendingPathComponent("home/prefix/drive_c/" + text)), Data("save".utf8))
    }

    func testMetadataCollisionAfterStagingDoesNotOverwriteOrOrphanGuest() throws {
        var collision: URL?
        let racer = DarwinFEXDuplicate(states: states) { [self] _, _, _ in
            if collision == nil {
                let names = try! fm.contentsOfDirectory(atPath: box.paths.prefixes.path)
                let hidden = names.first { $0.hasPrefix(".fex-duplicate-") }!
                let id = UUID(uuidString: String(hidden.suffix(36)))!
                let leaf = PrefixStore.folderName(for: "Copy", id: id)
                collision = box.paths.prefixes.appendingPathComponent(leaf)
                box.write("existing", to: collision!)
            }
            errno = ENOTSUP
            return -1
        }
        XCTAssertThrowsError(try duplicate(using: racer))
        let file = try XCTUnwrap(collision)
        XCTAssertEqual(try Data(contentsOf: file), Data("existing".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [source.id.uuidString.lowercased()])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: box.paths.prefixes.path)),
                       [source.directory.lastPathComponent, file.lastPathComponent])
    }

    func testChangedMetadataDuringCopyRollsBackBothStages() throws {
        var changed = false
        let swap = DarwinFEXDuplicate(states: states) { [self] _, _, _ in
            if !changed {
                changed = true
                var new = source!
                new.metadata.name = "Other"
                try! store.save(new)
            }
            errno = ENOTSUP
            return -1
        }
        XCTAssertThrowsError(try duplicate(using: swap))
        XCTAssertTrue(changed)
        try unchanged()
        XCTAssertEqual(store.load(directory: source.directory)?.name, "Other")
    }
}
