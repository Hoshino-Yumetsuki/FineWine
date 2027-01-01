// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Synthetic UUID states, guest trees and minimal PE images only. No runner or Finder.
final class DarwinFEXGameFilesTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private var prefix: Prefix!
    private var api: DarwinFEXGameFiles { DarwinFEXGameFiles(environment: [:], home: sandbox.root, isolated: false) }
    private var root: URL { sandbox.root.appendingPathComponent(DarwinFEXShaderCaches.statePath, isDirectory: true) }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var wine: URL { state.appendingPathComponent("home/prefix", isDirectory: true) }
    private var c: URL { wine.appendingPathComponent("drive_c", isDirectory: true) }
    private var user: URL { c.appendingPathComponent("users/user", isDirectory: true) }
    private var docs: URL { user.appendingPathComponent("Documents", isDirectory: true) }
    private var config: URL { docs.appendingPathComponent("My Games/示例/Config/video #1%.ini", isDirectory: false) }
    private var history: URL { state.appendingPathComponent(GameFileBackups.folderName, isDirectory: true) }
    private var outside: URL { sandbox.root.appendingPathComponent("Outside/other.ini", isDirectory: false) }
    private let original = Data("Mode=1\r\n".utf8)
    private let edited = Data("Mode=2\r\n".utf8)

    override func setUpWithError() throws {
        var info = PrefixMetadata(name: "Fixture", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        prefix = Prefix(metadata: info, directory: sandbox.root.appendingPathComponent("Meta", isDirectory: true))
        try persist()
    }

    private func write(_ url: URL, _ data: Data, mode: Int = 0o600) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func persist() throws { try write(metadata, JSONEncoder().encode(prefix.metadata)) }

    private func seed() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        try write(wine.appendingPathComponent(".finewine-ready"), Data())
        try write(wine.appendingPathComponent(".update-timestamp"), Data("1\n".utf8))
        try write(wine.appendingPathComponent("system.reg"), Data("REGEDIT4\n".utf8))
        try write(c.appendingPathComponent("windows/system32/kernel32.dll"), Data([1]))
        try write(config, original, mode: 0o644)
        for dir in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
    }

    private func image(machine: Int = 0x8664) -> Data {
        var pe = PEBuilder.make(images: [])
        pe.replaceSubrange(0x84..<0x86, with: Bytes.le16(machine))
        pe.replaceSubrange(0x96..<0x98, with: Bytes.le16(2))
        pe.replaceSubrange(0xd4..<0xd8, with: Bytes.le32(0x400))
        return pe
    }

    private func row() throws -> GameFile {
        try XCTUnwrap(api.scan(.documents, in: prefix).flatMap(\.files).first { $0.url.path == config.path })
    }

    private func expect<T>(_ error: DarwinFEXGameFiles.Failure, _ action: @autoclosure () throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) {
            XCTAssertEqual($0 as? DarwinFEXGameFiles.Failure, error, file: file, line: line)
        }
    }

    func testInterruptedBootstrapOrRedirectedMarkerIsNotAUsableDrive() throws {
        try seed()
        let current = try api.open(row(), in: prefix)
        let ready = wine.appendingPathComponent(".finewine-ready")
        try fm.removeItem(at: ready)
        expect(.unavailable, try api.scan(.documents, in: prefix))
        XCTAssertTrue(api.roots(for: .documents, in: prefix).isEmpty)
        XCTAssertNil(api.finderURL(for: config, in: prefix))
        XCTAssertThrowsError(try api.save(edited, replacing: current, in: prefix))
        XCTAssertFalse(fm.fileExists(atPath: ready.path))
        try fm.createSymbolicLink(at: ready, withDestinationURL: config)
        expect(.unavailable, try api.scan(.documents, in: prefix))
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertFalse(fm.fileExists(atPath: history.path))
    }

    func testOrdinaryWineInstallFoldersStillUseTheLocalPrefix() throws {
        prefix.metadata.runtimeID = "wine"
        prefix.metadata.runnerTarget = nil
        prefix.metadata.programs = [Program(name: "Local", windowsPath: #"C:\Games\Local\run.exe"#)]
        try persist()
        let local = prefix.directory.appendingPathComponent("drive_c/Games/Local", isDirectory: true)
        try write(local.appendingPathComponent("run.exe"), Data([1]))
        try write(local.appendingPathComponent("game.ini"), original)
        XCTAssertEqual(try GameFiles.installFolders(for: prefix).map(DarwinFEXLocalDirectory.path),
                       [try DarwinFEXLocalDirectory.path(local)])
        XCTAssertEqual(GameFiles.scanInstallFolders(for: prefix).flatMap(\.files).map(\.name), ["game.ini"])
        XCTAssertTrue(GameFiles.hasSettingsFiles(for: prefix))
        XCTAssertFalse(fm.fileExists(atPath: state.path))
    }

    func testOnlyExistingGuestRootsAndRealGroups() throws {
        expect(.unavailable, try api.scan(.documents, in: prefix))
        XCTAssertTrue(api.roots(for: .documents, in: prefix).isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: state.path))
        try seed()
        try write(c.appendingPathComponent("users/Another/Documents/wrong.ini"), edited)
        try write(c.appendingPathComponent("users/Public/Documents/public.ini"), edited)
        try write(user.appendingPathComponent("Downloads/ignored.ini"), edited)
        try write(docs.appendingPathComponent(".hidden/hidden.ini"), edited)
        XCTAssertTrue(try api.scan(.savedGames, in: prefix).isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("Saved Games").path))
        for place in [GameFileRoot.documents, .savedGames, .local, .roaming, .localLow] {
            let folder = user.appendingPathComponent(place.relativePath, isDirectory: true)
            if place != .documents { try write(folder.appendingPathComponent("Example/file.sav"), original) }
            if [.local, .roaming, .localLow].contains(place) {
                let ignored = folder.appendingPathComponent("Microsoft/ignored.ini", isDirectory: false)
                try write(ignored, original)
                XCTAssertNil(api.finderURL(for: ignored, in: prefix))
            }
            XCTAssertEqual(api.roots(for: place, in: prefix).map(\.path), [folder.path])
            XCTAssertEqual(api.finderURL(for: folder, in: prefix)?.path, folder.path)
            let groups = try api.scan(place, in: prefix)
            XCTAssertEqual(groups.map(\.name), [place == .documents ? "My Games/示例" : "Example"])
            let group = try XCTUnwrap(groups.first)
            XCTAssertEqual(group.files.count, 1)
            XCTAssertEqual(api.finderURL(for: group.folder, in: prefix)?.path, group.folder.path)
        }
        let file = try row()
        XCTAssertEqual(file.name, "Config/video #1%.ini")
        XCTAssertEqual(try api.open(file, in: prefix).data, original)
        XCTAssertEqual(api.finderURL(for: file.url, in: prefix)?.path, config.path)
        XCTAssertTrue(api.hasSettingsFiles(for: prefix))
        XCTAssertFalse(fm.fileExists(atPath: history.path))
    }

    func testOnlyRecordedInstalledAMD64ProgramsAndSettings() throws {
        try seed()
        let game = c.appendingPathComponent("Steam/steamapps/common/Example", isDirectory: true)
        let exe = game.appendingPathComponent("bin/Run.exe")
        let ini = game.appendingPathComponent("cfg/game.ini")
        try write(exe, image())
        try write(ini, original)
        for name in ["cfg/raw.txt", "redist/wrong.ini", "data/runtimeinitializeonloads.json", "other.dll"] {
            try write(game.appendingPathComponent(name), edited)
        }
        try write(game.appendingPathComponent("big.json"), Data(count: GameFiles.installSizeLimit + 1))
        let program = Program(name: "Not a folder", windowsPath: #"C:\Steam\steamapps\common\Example\bin\Run.exe"#,
                              workingDirectory: #"Z:\Outside"#)
        prefix.metadata.programs = [program]
        XCTAssertTrue(api.roots(for: .gameFolder, in: prefix).isEmpty) // not saved yet
        for sub in ["Command", "Key", "Unknown", "Windows", "FineWineInput", "users/user/Downloads", "Broken"] {
            try write(c.appendingPathComponent(sub + "/Run.exe"), sub == "Broken" ? image(machine: 0x14c) : image())
            try write(c.appendingPathComponent(sub + "/not.ini"), edited)
        }
        var command = Program(name: "Command", windowsPath: #"C:\Command\Run.exe"#)
        command.isCommand = true
        prefix.metadata.programs += [command, Program(name: "Key", windowsPath: #"C:\Key\Run.exe"#, runnerKey: "key")]
        for path in [#"Z:\Unknown\Run.exe"#, #"C:\..\Unknown\Run.exe"#, #"C:\Windows\Run.exe"#, #"C:\FineWineInput\Run.exe"#,
                     #"C:\users\user\Downloads\Run.exe"#, #"C:\Broken\Run.exe"#, #"C:\Unknown\Missing.exe"#] {
            prefix.metadata.programs.append(Program(name: "Not installed", windowsPath: path))
        }
        try persist()
        XCTAssertEqual(api.roots(for: .gameFolder, in: prefix).map(\.path), [game.path])
        let groups = try api.scan(.gameFolder, in: prefix)
        XCTAssertEqual(groups.map(\.name), ["Example/cfg"])
        XCTAssertEqual(groups.flatMap(\.files).map(\.name), ["game.ini"])
        let file = try XCTUnwrap(groups.first?.files.first)
        let open = try api.open(file, in: prefix)
        expect(.tooLarge, try api.save(Data(count: GameFiles.installSizeLimit + 1), replacing: open, in: prefix))
        XCTAssertNil(api.finderURL(for: game.appendingPathComponent("cfg/raw.txt", isDirectory: false), in: prefix))
        XCTAssertNil(api.finderURL(for: game.appendingPathComponent("redist/wrong.ini", isDirectory: false), in: prefix))
        try fm.removeItem(at: exe)
        XCTAssertNil(api.finderURL(for: file.url, in: prefix))
        XCTAssertThrowsError(try api.save(edited, replacing: open, in: prefix))
        XCTAssertEqual(try Data(contentsOf: ini), original)
    }

    func testSaveRestoreRetentionAndNoPathBasedBackupAccess() throws {
        try seed()
        let first = try api.open(row(), in: prefix)
        XCTAssertTrue(first.backups.isEmpty)
        let saved = try api.save(edited, replacing: first, in: prefix)
        XCTAssertEqual(saved.data, edited)
        XCTAssertEqual(try Data(contentsOf: config), edited)
        XCTAssertEqual(try api.open(saved.file, in: prefix).data, edited)
        let backup = try XCTUnwrap(saved.backups.first)
        XCTAssertTrue(backup.url.path.hasPrefix(history.path + "/"))
        XCTAssertNil(api.finderURL(for: backup.url, in: prefix))
        XCTAssertFalse(fm.fileExists(atPath: prefix.directory.appendingPathComponent(GameFileBackups.folderName).path))
        var info = stat()
        XCTAssertEqual(lstat(config.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o644)
        expect(.changed, try api.save(original, replacing: first, in: prefix))
        var current = try api.restore(backup, replacing: saved, in: prefix)
        XCTAssertEqual(current.data, original)
        XCTAssertEqual(current.backups.count, 2)
        for i in 0..<GameFileBackups.kept {
            current = try api.save(Data("Value=\(i)".utf8), replacing: current, in: prefix)
        }
        XCTAssertEqual(current.backups.count, GameFileBackups.kept)
        XCTAssertFalse(fm.fileExists(atPath: backup.url.path))
        XCTAssertEqual(try api.scan(.documents, in: prefix).flatMap(\.files).count, 1)
    }

    func testInterruptedDraftIsNotOfferedAsACommittedBackup() throws {
        try seed()
        let first = try api.save(edited, replacing: api.open(row(), in: prefix), in: prefix)
        let committed = try XCTUnwrap(first.backups.first)
        let originalInode = try XCTUnwrap(first.file.fexIdentity?.inode)
        let partial = committed.url.deletingLastPathComponent()
            .appendingPathComponent("2222222222222222-\(originalInode)-\(UUID().uuidString).bak")
        try write(partial, Data("partial".utf8))
        let reopened = try api.open(row(), in: prefix)
        XCTAssertEqual(reopened.backups, [committed])
        XCTAssertEqual(try api.restore(committed, replacing: reopened, in: prefix).data, original)
        XCTAssertEqual(try Data(contentsOf: partial), Data("partial".utf8))
    }

    func testFullHistoryBudgetRejectsBeforeChangingTarget() throws {
        try seed()
        let saved = try api.save(edited, replacing: api.open(row(), in: prefix), in: prefix)
        let directory = try XCTUnwrap(saved.backups.first).url.deletingLastPathComponent()
        for i in 1...63 { try write(directory.appendingPathComponent("unrelated-\(i)"), Data()) }
        let open = try api.open(row(), in: prefix)
        expect(.budgetExceeded, try api.save(original, replacing: open, in: prefix))
        XCTAssertEqual(try api.open(open.file, in: prefix).data, edited)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path).count, 64)
        try fm.removeItem(at: directory.appendingPathComponent("unrelated-1"))
        let updated = try api.save(original, replacing: open, in: prefix)
        XCTAssertEqual(updated.backups.count, 2)
        XCTAssertEqual(try api.open(updated.file, in: prefix).data, original)
    }

    func testNoSymlinksHardlinksSpecialFilesOrEscapingURLs() throws {
        try seed()
        try write(outside, edited)
        let link = docs.appendingPathComponent("link.ini", isDirectory: false)
        let hard = docs.appendingPathComponent("hard.ini", isDirectory: false)
        let redirect = docs.appendingPathComponent("redirect", isDirectory: true)
        let pipe = docs.appendingPathComponent("pipe.ini", isDirectory: false)
        let writable = docs.appendingPathComponent("writable.ini", isDirectory: false)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        try fm.createSymbolicLink(at: redirect, withDestinationURL: outside.deletingLastPathComponent())
        try fm.linkItem(at: outside, to: hard)
        try write(writable, original, mode: 0o660)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertEqual(try api.scan(.documents, in: prefix).flatMap(\.files).map(\.url.path), [config.path])
        let traversal = try XCTUnwrap(URL(string: docs.absoluteString + "../Downloads/untrusted.ini"))
        for url in [link, hard, redirect, redirect.appendingPathComponent("other.ini"), pipe, writable, outside, traversal,
                    c, metadata, docs.appendingPathComponent("a\\b"), user.appendingPathComponent("Downloads/") ] {
            XCTAssertNil(api.finderURL(for: url, in: prefix))
            let forged = GameFile(url: url, name: "fake", size: 0, modified: nil)
            XCTAssertThrowsError(try api.open(forged, in: prefix))
        }
        let file = try row(), open = try api.open(file, in: prefix)
        try fm.moveItem(at: docs, to: user.appendingPathComponent("Moved", isDirectory: true))
        try fm.createSymbolicLink(at: docs, withDestinationURL: outside.deletingLastPathComponent())
        XCTAssertTrue(api.roots(for: .documents, in: prefix).isEmpty)
        XCTAssertTrue(try api.scan(.documents, in: prefix).isEmpty)
        XCTAssertNil(api.finderURL(for: file.url, in: prefix))
        XCTAssertThrowsError(try api.save(edited, replacing: open, in: prefix))
        XCTAssertEqual(try Data(contentsOf: outside), edited)
    }

    func testReplacedAndExternallyModifiedFilesNeverOverwrite() throws {
        try seed()
        let file = try row()
        let open = try api.open(file, in: prefix)
        let replacement = Data("Mode=9\r\n".utf8)
        try write(config, replacement)
        expect(.changed, try api.save(edited, replacing: open, in: prefix))
        XCTAssertEqual(try Data(contentsOf: config), replacement)
        let fresh = try row()
        try fm.moveItem(at: config, to: config.deletingLastPathComponent().appendingPathComponent("old.ini"))
        try write(config, replacement)
        expect(.changed, try api.open(fresh, in: prefix))
        let pending = try api.open(row(), in: prefix)
        try fm.removeItem(at: config)
        try write(outside, original)
        try fm.createSymbolicLink(at: config, withDestinationURL: outside)
        XCTAssertThrowsError(try api.save(edited, replacing: pending, in: prefix))
        XCTAssertEqual(try Data(contentsOf: outside), original)
        XCTAssertFalse(fm.fileExists(atPath: history.path))
    }

    func testBackupRedirectionTamperAndWrongSelection() throws {
        try seed()
        let open = try api.open(row(), in: prefix)
        try write(outside, original)
        try fm.createSymbolicLink(at: history, withDestinationURL: outside.deletingLastPathComponent())
        XCTAssertThrowsError(try api.save(edited, replacing: open, in: prefix))
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.deletingLastPathComponent().path), ["other.ini"])
        try fm.removeItem(at: history)
        let saved = try api.save(edited, replacing: open, in: prefix)
        let backup = try XCTUnwrap(saved.backups.first)
        let forged = GameFileBackups.Backup(url: outside, date: backup.date, sequence: 1)
        expect(.changed, try api.restore(forged, replacing: saved, in: prefix))
        try fm.removeItem(at: backup.url)
        try fm.createSymbolicLink(at: backup.url, withDestinationURL: outside)
        XCTAssertThrowsError(try api.restore(backup, replacing: saved, in: prefix))
        XCTAssertEqual(try Data(contentsOf: config), edited)
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    func testBusyWrongOwnerAndDifferentUUIDAreNotEmptyDrives() throws {
        try seed()
        let file = try row(), current = try api.open(file, in: prefix)
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        expect(.busy, try api.scan(.documents, in: prefix))
        expect(.busy, try api.open(file, in: prefix))
        expect(.busy, try api.save(edited, replacing: current, in: prefix))
        XCTAssertNil(api.finderURL(for: file.url, in: prefix))
        XCTAssertTrue(api.roots(for: .documents, in: prefix).isEmpty)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let originalPrefix = prefix!
        prefix.metadata.id = UUID()
        prefix.directory = sandbox.root.appendingPathComponent("OtherMeta", isDirectory: true)
        try persist()
        try seed()
        XCTAssertEqual(try api.scan(.documents, in: prefix).count, 1)
        XCTAssertNil(api.finderURL(for: file.url, in: prefix))
        XCTAssertThrowsError(try api.open(file, in: prefix))
        XCTAssertThrowsError(try api.save(edited, replacing: current, in: prefix))
        XCTAssertEqual(try Data(contentsOf: config), original)
        prefix = originalPrefix
        try write(owner, Data("not this prefix".utf8))
        expect(.unavailable, try api.save(edited, replacing: current, in: prefix))
        for runtime in ["wine", "vm"] {
            var other = originalPrefix
            other.metadata.runtimeID = runtime
            expect(.unavailable, try api.scan(.documents, in: other))
        }
        XCTAssertEqual(try Data(contentsOf: config), original)
    }

    func testBoundedCancellableAndTextOnly() throws {
        try seed()
        expect(.cancelled, try api.scan(.documents, in: prefix, isCancelled: { true }))
        let calls = LockedBox<Int>(0)
        expect(.cancelled, try api.scan(.documents, in: prefix, isCancelled: {
            calls.set(calls.get() + 1)
            return calls.get() >= 3
        }))
        let snapshot = try api.open(row(), in: prefix)
        expect(.tooLarge, try api.save(Data(count: TextFileContents.sizeLimit + 1), replacing: snapshot, in: prefix))
        expect(.unavailable, try api.save(Data([0, 1, 0]), replacing: snapshot, in: prefix))
        try write(config, Data(count: TextFileContents.sizeLimit + 1))
        expect(.tooLarge, try api.open(row(), in: prefix))
        try write(config, Data([0, 1, 0]))
        let binary = try api.open(row(), in: prefix)
        expect(.unavailable, try api.save(edited, replacing: binary, in: prefix))
        try write(docs.appendingPathComponent(String(repeating: "d/", count: 62) + "deep.ini"), original)
        expect(.budgetExceeded, try api.scan(.documents, in: prefix))
    }
}
