// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Synthetic shell links and PE headers in an isolated HOME. Batch tests use
/// the real metadata store and a fake runner, never a real guest or application.
final class DarwinFEXProgramsTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private var prefix: Prefix!
    private var drive: DarwinFEXDrive!
    private var root: URL { sandbox.root.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin") }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var c: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var desktop: URL { c.appendingPathComponent("users/user/Desktop") }
    private var shared: URL { c.appendingPathComponent("users/Public/Desktop") }
    private var menu: URL { c.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu") }
    private var userMenu: URL { c.appendingPathComponent("users/user/AppData/Roaming/Microsoft/Windows/Start Menu") }
    private var exe: URL { c.appendingPathComponent("Apps/Example.exe") }
    private let path = #"C:\Apps\Example.exe"#

    override func setUpWithError() throws {
        var saved = PrefixMetadata(name: "Programs", runtimeID: RuntimeStore.fexRunnerID)
        saved.runnerTarget = RuntimeStore.fexTarget
        prefix = Prefix(metadata: saved, directory: sandbox.root.appendingPathComponent("Metadata", isDirectory: true))
        drive = DarwinFEXDrive(environment: ["HOME": sandbox.root.path], home: sandbox.root, isolated: false)
        try write(metadata, JSONEncoder().encode(saved))
    }

    private func write(_ file: URL, _ data: Data) throws {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func image(machine: Int = 0x8664, dll: Bool = false) -> Data {
        var pe = PEBuilder.make(images: [])
        pe.replaceSubrange(0x84..<0x86, with: Bytes.le16(machine))
        pe.replaceSubrange(0x96..<0x98, with: Bytes.le16(dll ? 0x2002 : 2))
        pe.replaceSubrange(0xd4..<0xd8, with: Bytes.le32(0x400)) // SizeOfHeaders
        return pe
    }

    private func seed() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        try write(exe, image())
        for dir in [state, root] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
    }

    private func scan() -> [Program] { DarwinFEXPrograms.scan(in: prefix, drive: drive) }

    func testFourGuestRootsSortedAndNoImportSideEffects() throws {
        try seed()
        let saved = try Data(contentsOf: metadata)
        let original = try Data(contentsOf: owner)
        try write(desktop.appendingPathComponent("Delta.lnk"), LinkBuilder.make(target: path))
        try write(shared.appendingPathComponent("Alpha.LNK"),
                  LinkBuilder.make(target: #"c:\Top.exe"#, withIDList: false))
        try write(c.appendingPathComponent("Top.exe"), image())
        try write(userMenu.appendingPathComponent("Programs/Group/Bravo.lnk"),
                  LinkBuilder.make(target: #"C:\Program Files\示例\Game.EXE"#, unicodeLinkInfo: true))
        try write(c.appendingPathComponent("Program Files/示例/Game.EXE"), image())
        try write(menu.appendingPathComponent("Programs/Charlie.lnk"),
                  LinkBuilder.make(target: #"C:\users\user\AppData\Local\Tools\Tool.exe"#))
        try write(c.appendingPathComponent("users/user/AppData/Local/Tools/Tool.exe"), image())
        let programs = scan()
        XCTAssertEqual(programs.map(\.name), ["Alpha", "Bravo", "Charlie", "Delta"])
        XCTAssertEqual(programs.map(\.windowsPath), [#"C:\Top.exe"#, #"C:\Program Files\示例\Game.EXE"#,
                                                   #"C:\users\user\AppData\Local\Tools\Tool.exe"#, path])
        XCTAssertEqual(programs.first?.workingDirectory, #"C:\"#)
        XCTAssertEqual(try Data(contentsOf: metadata), saved)
        XCTAssertEqual(try Data(contentsOf: owner), original)
        XCTAssertTrue(prefix.metadata.programs.isEmpty)
        XCTAssertEqual(scan().map(\.windowsPath), programs.map(\.windowsPath))
    }

    func testOnlyVerifiedTargetAndShortcutFilenameAreUsed() throws {
        try seed()
        let data = LinkBuilder.make(target: path, name: "Misleading title", workingDirectory: #"Z:\private"#,
                                    arguments: #"/c start --arg %ENV%"#, icon: #"\\server\other.ico"#)
        try write(desktop.appendingPathComponent("Example App.lnk"), data)
        try write(menu.appendingPathComponent("Another name.lnk"), LinkBuilder.make(target: path, arguments: "--other"))
        let found = scan()
        XCTAssertEqual(found.count, 1)
        let item = try XCTUnwrap(found.first)
        XCTAssertEqual(item.name, "Example App")
        XCTAssertEqual(item.windowsPath, path)
        XCTAssertEqual(item.workingDirectory, #"C:\Apps"#)
        XCTAssertEqual(item.arguments, [])
        XCTAssertEqual(item.environment, [])
        XCTAssertNil(item.iconPath)
        XCTAssertNil(item.shortcutPath)
        XCTAssertNil(item.runnerKey)
        XCTAssertFalse(item.isCommand)
        var existing = Program(name: "Saved", windowsPath: path.lowercased(), arguments: ["--keep"])
        prefix.metadata.programs = [existing]
        XCTAssertTrue(scan().isEmpty)
        existing.isCommand = true
        prefix.metadata.programs = [existing]
        XCTAssertEqual(scan().map(\.windowsPath), [path])
    }

    func testNeverEnumeratesOtherProfilesDownloadsOrGeneralDriveFolders() throws {
        try seed()
        for folder in ["users/other/Desktop", "users/user/Downloads", "users/user/Documents",
                       "users/user/Desktop/Nested",
                       "users/other/AppData/Roaming/Microsoft/Windows/Start Menu", "Games", "windows", "ProgramData"] {
            try write(c.appendingPathComponent(folder + "/Outside.lnk"), LinkBuilder.make(target: path))
        }
        try write(sandbox.root.appendingPathComponent("Desktop/Host.lnk"), LinkBuilder.make(target: path))
        try write(menu.appendingPathComponent("1/2/3/4/5/6/7/Too deep.lnk"), LinkBuilder.make(target: path))
        let ignored = ["users/user/Downloads/Tool.exe", "users/other/Apps/Tool.exe", "FineWineInput/input.exe"]
        for (i, local) in ignored.enumerated() {
            try write(c.appendingPathComponent(local), image())
            try write(desktop.appendingPathComponent("Other \(i).lnk"),
                      LinkBuilder.make(target: "C:\\" + local.replacingOccurrences(of: "/", with: "\\")))
        }
        XCTAssertTrue(scan().isEmpty)
    }

    func testMissingAndBusyStateNeverClaimsOrReadsAnotherPrefix() throws {
        XCTAssertTrue(scan().isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try seed()
        try write(desktop.appendingPathComponent("Real.lnk"), LinkBuilder.make(target: path))
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(scan().isEmpty)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(scan().map(\.windowsPath), [path])
        var copy = try XCTUnwrap(prefix)
        copy.directory = sandbox.root.appendingPathComponent("Copied metadata")
        try write(copy.directory.appendingPathComponent(PrefixStore.metadataName), JSONEncoder().encode(copy.metadata))
        XCTAssertTrue(DarwinFEXPrograms.scan(in: copy, drive: drive).isEmpty)
        var wrong = prefix.metadata
        wrong.id = UUID()
        try write(metadata, JSONEncoder().encode(wrong))
        XCTAssertTrue(scan().isEmpty)
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        try write(owner, Data(sandbox.root.path.utf8))
        XCTAssertTrue(scan().isEmpty)
        try fm.removeItem(at: owner)
        XCTAssertTrue(scan().isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testRejectsLinkedFoldersShortcutsAndTargetsIncludingLinksInsideDrive() throws {
        try seed()
        let link = menu.appendingPathComponent("Programs/Group/Real.lnk")
        try write(link, LinkBuilder.make(target: path))
        let moved = c.appendingPathComponent("Elsewhere")
        for url in [menu, link.deletingLastPathComponent(), link, exe.deletingLastPathComponent(), exe] {
            try fm.moveItem(at: url, to: moved)
            try fm.createSymbolicLink(at: url, withDestinationURL: moved)
            XCTAssertTrue(scan().isEmpty)
            try fm.removeItem(at: url)
            try fm.moveItem(at: moved, to: url)
        }
        for url in [link, exe] {
            try fm.linkItem(at: url, to: moved)
            XCTAssertTrue(scan().isEmpty)
            try fm.removeItem(at: moved)
        }
        XCTAssertEqual(scan().map(\.windowsPath), [path])
        try fm.removeItem(at: link)
        let outside = sandbox.root.appendingPathComponent("Outside")
        try write(outside.appendingPathComponent("Host.lnk"), LinkBuilder.make(target: path))
        try fm.createSymbolicLink(at: menu.appendingPathComponent("Jump"), withDestinationURL: outside)
        XCTAssertTrue(scan().isEmpty)
    }

    func testRejectsInvalidProgramsWithoutDroppingValidNeighbors() throws {
        try seed()
        for (i, target) in [#"Z:\Apps\Example.exe"#, #"\\server\share\Example.exe"#, #"C:Apps\Example.exe"#,
                            #"C:\Apps\..\Apps\Example.exe"#, #"C:\Apps\.\Example.exe"#, #"C:\Apps\\Example.exe"#,
                            #"%SystemDrive%\Apps\Example.exe"#, #"C:\Missing.exe"#, #"C:\App.msi"#,
                            #"C:\Apps\Example.exe:other.exe"#, #"C:\Apps\Example.exe --option"#].enumerated() {
            try write(desktop.appendingPathComponent("Invalid \(i).lnk"), LinkBuilder.make(target: target))
        }
        let rejected = [image(machine: 0x14c), image(machine: 0xaa64), image(dll: true), Data("MZ".utf8)]
        for (i, data) in rejected.enumerated() {
            try write(c.appendingPathComponent("Bad\(i).exe"), data)
            try write(desktop.appendingPathComponent("Bad\(i).lnk"), LinkBuilder.make(target: "C:\\Bad\(i).exe"))
        }
        try write(desktop.appendingPathComponent("Uninstall Example.lnk"), LinkBuilder.make(target: path))
        try write(desktop.appendingPathComponent("Fake.url"), LinkBuilder.make(target: path))
        try write(desktop.appendingPathComponent("Broken.lnk"), Data(path.utf8))
        try write(desktop.appendingPathComponent("Huge.lnk"), LinkBuilder.make(target: path) + Data(count: 64 << 10))
        XCTAssertEqual(mkfifo(desktop.appendingPathComponent("Pipe.lnk").path, 0o600), 0)
        XCTAssertTrue(scan().isEmpty)
        try write(desktop.appendingPathComponent("Valid.lnk"), LinkBuilder.make(target: path))
        XCTAssertEqual(scan().map(\.name), ["Valid"])
    }

    func testWritableLinkOrTargetIsNotOffered() throws {
        try seed()
        let link = desktop.appendingPathComponent("Example.lnk")
        try write(link, LinkBuilder.make(target: path))
        for file in [link, exe] {
            try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
            XCTAssertTrue(scan().isEmpty)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        XCTAssertEqual(scan().map(\.windowsPath), [path])
    }

    func testCannotReadATargetFromOutsideLinkInfo() throws {
        try seed()
        let file = shared.appendingPathComponent("Broken.lnk")
        var link = LinkBuilder.make(target: path, withIDList: false)
        link.replaceSubrange(0x4c..<0x50, with: Bytes.le32(0x1c)) // strings outside declared block
        try write(file, link)
        XCTAssertTrue(scan().isEmpty)
        link = LinkBuilder.make(target: path, withIDList: false, unicodeLinkInfo: true)
        link.replaceSubrange(0x68..<0x6c, with: Bytes.le32(0xffff_ffff))
        try write(file, link)
        XCTAssertTrue(scan().isEmpty)
        link = LinkBuilder.make(target: path, withIDList: false)
        link[4] = 0 // not the shell link class
        try write(file, link)
        XCTAssertTrue(scan().isEmpty)
    }
}

extension DarwinFEXProgramsTests {
    private var preset: RunnerProgram {
        RunnerProgram(key: "architecture", name: "Architecture", path: #"C:\windows\system32\fex-x64-guest.exe"#)
    }
    private var secondLink: URL { menu.appendingPathComponent("Programs/Second.lnk") }
    private var secondExe: URL { c.appendingPathComponent("Tools/Second.exe") }
    private var secondPath: String { #"C:\Tools\Second.exe"# }

    private func batch() throws -> (PrefixService, [Program]) {
        let hello = #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1"]}"#
        let fake = FakeRunner(in: sandbox, hello: hello)
        fake.install(in: sandbox, id: RuntimeStore.fexRunnerID)
        addTeardownBlock {
            XCTAssertTrue(fake.calls("launch").isEmpty)
            XCTAssertTrue(fake.calls("run-file").isEmpty)
        }
        let volumes = FakeVolumes()
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: nil, volumes: volumes)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store, volumes: volumes)
        try seed()
        // The scanner-only fixtures use a plain JSONEncoder. Re-read the exact
        // ISO-8601 snapshot that the service will compare just before saving.
        try service.prefixes.save(prefix)
        prefix = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
        XCTAssertTrue(service.runnerRuntime(for: prefix)?.runnerHello?.isDarwinFEX == true)
        try write(desktop.appendingPathComponent("First.lnk"), LinkBuilder.make(target: path, arguments: "--ignored"))
        try write(secondExe, image())
        try write(secondLink, LinkBuilder.make(target: secondPath))
        let choices = scan()
        let first = try XCTUnwrap(choices.first { $0.windowsPath == path })
        let second = try XCTUnwrap(choices.first { $0.windowsPath == secondPath })
        return (service, [first, second])
    }

    private func rejectBatch(_ service: PrefixService, _ selected: [Program],
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try Data(contentsOf: metadata)
        XCTAssertThrowsError(try service.addRunnerPrograms([preset], installed: selected, to: prefix, drive: drive),
                             file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: metadata), before, "No partial application or probe save",
                       file: file, line: line)
    }

    func testManualBatchSavesOnlySelectedPathsAndKeepsTheProbeKeySeparate() throws {
        let existing = Program(name: "Configured", windowsPath: #"C:\Apps\Saved.exe"#, arguments: ["--keep"],
                               environment: [.init(name: "Existing", value: "keep")])
        prefix.metadata.programs = [existing]
        let (service, choices) = try batch()
        try write(c.appendingPathComponent("Other.exe"), image())
        try write(shared.appendingPathComponent("Other.lnk"), LinkBuilder.make(target: #"C:\Other.exe"#))
        XCTAssertEqual(scan().count, 3)

        var selected = choices
        selected[0].id = existing.id
        selected[0].runnerKey = preset.key
        selected[0].arguments = ["--injected"]
        selected[0].environment = [.init(name: "Injected", value: "not from this link")]
        selected[0].workingDirectory = #"Z:\elsewhere"#
        selected[0].shortcutPath = "/unused/Other.app"
        selected[0].iconPath = "fex-icon:" + String(repeating: "a", count: 64) + ".png"
        XCTAssertTrue(DarwinFEXProgramIcon.isToken(selected[0].iconPath))
        selected[0].isCommand = true
        selected[0].openGLThroughDirect3D9 = true
        let result = try service.addRunnerPrograms([preset], installed: selected, to: prefix, drive: drive)
        XCTAssertEqual(result.added, 3)
        let saved = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
        XCTAssertEqual(saved.metadata, result.prefix.metadata)
        XCTAssertEqual(saved.program(id: existing.id), existing)
        let programs = saved.metadata.programs
        XCTAssertEqual(programs.count, 4)
        XCTAssertEqual(Set(programs.map(\.id)).count, 4)
        XCTAssertEqual(programs.compactMap(\.runnerKey), [preset.key])
        XCTAssertEqual(programs.first { $0.runnerKey == preset.key }?.windowsPath, preset.path)
        for choice in choices {
            let app = try XCTUnwrap(programs.first { $0.windowsPath == choice.windowsPath })
            XCTAssertNotEqual(app.id, choice.id)
            XCTAssertEqual(app, Program(id: app.id, name: choice.name, windowsPath: choice.windowsPath,
                                        workingDirectory: WindowsPath.directory(choice.windowsPath)))
        }
        XCTAssertEqual(DarwinFEXPrograms.scan(in: saved, drive: drive).map(\.name), ["Other"])
    }

    func testManualBatchRejectsStaleOwnerAndBusyStateWithoutWriting() throws {
        let (service, selected) = try batch()
        let original = try Data(contentsOf: owner)
        try write(owner, Data(sandbox.root.appendingPathComponent("Previous owner").path.utf8))
        try rejectBatch(service, selected)
        try fm.removeItem(at: owner)
        try rejectBatch(service, selected)
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
        try write(owner, original)
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        try rejectBatch(service, selected)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(scan().count, 2)
    }

    func testManualBatchRechecksSecondShortcutAndExecutableBeforeSavingAnything() throws {
        let (service, selected) = try batch()
        try fm.removeItem(at: secondLink)
        XCTAssertEqual(scan().map(\.windowsPath), [path])
        try rejectBatch(service, selected)
        try write(secondLink, LinkBuilder.make(target: path))
        try rejectBatch(service, selected)
        try write(secondLink, LinkBuilder.make(target: secondPath))
        try fm.removeItem(at: secondExe)
        try rejectBatch(service, selected)
        try fm.createSymbolicLink(at: secondExe, withDestinationURL: exe)
        try rejectBatch(service, selected)
        try fm.removeItem(at: secondExe)
        try write(secondExe, image(machine: 0x14c))
        try rejectBatch(service, selected)
    }

    func testManualBatchDoesNotRevertAnUnrelatedMetadataEditAfterSelection() throws {
        let (service, selected) = try batch()
        var newer = try XCTUnwrap(prefix)
        newer.metadata.name = "Renamed while choosing"
        try service.prefixes.save(newer)
        XCTAssertEqual(scan().map(\.windowsPath), selected.map(\.windowsPath), "Both links still resolve")
        try rejectBatch(service, selected)
        XCTAssertEqual(service.prefixes.load(directory: prefix.directory)?.metadata, newer.metadata)
    }

    func testManualBatchRejectsDuplicateChangedAndAlreadyConfiguredSelections() throws {
        let (service, selected) = try batch()
        try rejectBatch(service, selected + [selected[0]])
        var renamed = selected
        renamed[1].name = "Changed after selection"
        try rejectBatch(service, renamed)
        var collision = preset
        collision.path = secondPath.lowercased()
        let before = try Data(contentsOf: metadata)
        XCTAssertThrowsError(try service.addRunnerPrograms([collision], installed: selected, to: prefix, drive: drive))
        XCTAssertEqual(try Data(contentsOf: metadata), before)

        // Even with a fresh prefix snapshot, a stale selection must not replace
        // a user's existing program at the same path or discard its options.
        let existing = Program(name: "Custom", windowsPath: secondPath.lowercased(), arguments: ["--keep"])
        prefix.metadata.programs = [existing]
        try service.prefixes.save(prefix)
        prefix = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
        XCTAssertEqual(scan().map(\.windowsPath), [path])
        try rejectBatch(service, selected)
        XCTAssertEqual(service.prefixes.load(directory: prefix.directory)?.metadata.programs, [existing])
    }
}
