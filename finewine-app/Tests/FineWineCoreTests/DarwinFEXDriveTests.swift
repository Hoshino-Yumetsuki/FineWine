// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Only disposable metadata and PE headers. The fake runner answers queries, never launches.
final class DarwinFEXDriveTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private lazy var localWine = wine()
    private var prefix: Prefix!
    private var drive: DarwinFEXDrive!
    private var root: URL { sandbox.root.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin") }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var c: URL { state.appendingPathComponent("home/prefix/drive_c", isDirectory: true) }
    private var exe: URL { c.appendingPathComponent("Program Files/示例/Run Me.EXE") }

    override func setUpWithError() throws {
        var saved = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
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

    private func seed() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        try write(exe, image())
        for folder in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    }

    private func image(machine: Int = 0x8664, dll: Bool = false) -> Data {
        var data = Data(count: 1024)
        func put(_ offset: Int, _ value: Int) {
            data.replaceSubrange(offset..<(offset + 2), with: Bytes.le16(value))
        }
        put(0, 0x5a4d); put(60, 64); put(64, 0x4550)
        put(68, machine); put(70, 1); put(84, 240); put(86, dll ? 0x2002 : 2)
        put(88, machine == 0x14c ? 0x10b : 0x20b); put(148, 512)
        put(340, 4096); put(344, 512); put(348, 512)
        return data
    }

    private func runner(check: Bool = true) throws -> WineRuntime {
        let folder = sandbox.root.appendingPathComponent(UUID().uuidString)
        let script = folder.appendingPathComponent("runner")
        sandbox.write("""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.msi.v1"]}' ;;
          targets) echo '{"targets":[{"id":"x64","state":"stopped"}]}' ;;
          check) echo '{"ok":\(check)}' ;;
          *) exit 127 ;;
        esac
        """, to: script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var manifest = RuntimeManifest(id: RuntimeStore.fexRunnerID, name: "FEX", version: "1", wineVersion: "",
                                       formatVersion: 3, root: folder.path)
        manifest.kind = "runner"
        manifest.runner = "runner"
        manifest.runnerProtocol = 1
        return WineRuntime(manifest: manifest, root: folder, kind: .external)
    }

    private func wine() -> WineRuntime {
        let manifest = RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12")
        return WineRuntime(manifest: manifest, root: sandbox.makeRuntime(manifest: manifest), kind: .bundled)
    }

    private func refused(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(DarwinFEXDrive.isInState(url), file: file, line: line)
        XCTAssertNil(drive.windowsPath(for: url, in: prefix), file: file, line: line)
        if url.path.hasPrefix(c.path + "/") {
            let path = "C:\\" + url.path.dropFirst(c.path.count + 1).replacingOccurrences(of: "/", with: "\\")
            XCTAssertNil(drive.executableURL(for: Program(name: "Tool", windowsPath: path), in: prefix), file: file, line: line)
        }
        XCTAssertFalse(OpenedFilePolicy.acceptsFile(url), file: file, line: line)
        XCTAssertFalse(OpenedFileSupport.fex(msi: true).accepts(url), file: file, line: line)
        XCTAssertFalse(OpenedFileSupport.wine(runs32Bit: true).accepts(url), file: file, line: line)
        for policy in OpenedFilePolicy.allCases {
            let route = policy.route(for: url, prefixes: [prefix], runtimes: [localWine], drive: drive)
            XCTAssertTrue(route == .unavailable || route == .unsupported, file: file, line: line)
            XCTAssertFalse(route.offersCreation, file: file, line: line)
        }
    }

    func testDocumentPickerIsConfinedToTheSelectedDriveAndCannotStageAnything() throws {
        try seed()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.command-open.v1"])
        let doc = c.appendingPathComponent("Notes/命令 & readme.txt")
        let alias = c.appendingPathComponent("Notes/alias.ini")
        let outside = sandbox.root.appendingPathComponent("outer.txt")
        let downloads = c.appendingPathComponent("users/user/Downloads/private.txt")
        for url in [doc, outside, downloads] { try write(url, Data()) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: outside)
        func picked(_ file: URL) -> String? {
            DarwinFEXDocument.commandPath(for: file, in: prefix, hello: hello, drive: drive)
        }
        XCTAssertEqual(picked(doc), #"C:\Notes\命令 & readme.txt"#)
        XCTAssertNil(DarwinFEXDocument.commandPath(for: doc, in: prefix, hello: nil, drive: drive))
        XCTAssertNil(drive.windowsPath(for: doc, in: prefix))
        for denied in [outside, alias, exe, downloads, c.appendingPathComponent("missing.txt")] {
            XCTAssertNil(picked(denied))
        }
        try fm.removeItem(at: owner)
        XCTAssertNil(picked(doc))
    }

    func testShowExecutableUsesOnlyTheVerifiedGuestDrive() throws {
        try seed()
        var program = Program(name: "Example", windowsPath: #"c:\Program Files\示例\Run Me.EXE"#)
        XCTAssertEqual(drive.executableURL(for: program, in: prefix)?.path, exe.path)
        program.runnerKey = "probe"
        XCTAssertNil(drive.executableURL(for: program, in: prefix))
        program.runnerKey = nil
        program.isCommand = true
        XCTAssertNil(drive.executableURL(for: program, in: prefix))
        program.isCommand = false
        for path in [exe.path, #"C:Run Me.EXE"#, #"Z:\Run Me.EXE"#, #"C:\..\Game.exe"#, #"C:\Program Files\\示例\Run Me.EXE"#] {
            program.windowsPath = path
            XCTAssertNil(drive.executableURL(for: program, in: prefix), path)
        }
        let downloads = c.appendingPathComponent("users/user/Downloads/Test.exe")
        try write(downloads, image())
        program.windowsPath = #"C:\users\user\Downloads\Test.exe"#
        XCTAssertEqual(drive.executableURL(for: program, in: prefix)?.path, downloads.path)
        prefix.metadata.settings.keepFEXDownloadsInPrefix = false
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        XCTAssertNil(drive.executableURL(for: program, in: prefix))
        XCTAssertNil(drive.windowsPath(for: downloads, in: prefix))
        prefix.metadata.settings.foldersKeptInPrefix.append(.downloads)
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        XCTAssertEqual(drive.executableURL(for: program, in: prefix)?.path, downloads.path)
        XCTAssertEqual(drive.windowsPath(for: downloads, in: prefix), program.windowsPath)
    }

    func testOnlyTheOwnedCDriveWinsBothPoliciesEvenWhenNotListed() throws {
        try seed()
        let fex = try runner(), local = localWine, failed = try runner(check: false)
        let broad = Prefix(metadata: PrefixMetadata(name: "Other", runtimeID: local.id), directory: sandbox.root)
        var another = Prefix(metadata: PrefixMetadata(name: "Other FEX", runtimeID: fex.id),
                             directory: sandbox.root.appendingPathComponent("Other"))
        another.metadata.runnerTarget = RuntimeStore.fexTarget
        XCTAssertEqual(drive.url(for: prefix)?.path, c.path)
        XCTAssertEqual(drive.windowsPath(for: exe, in: prefix), #"C:\Program Files\示例\Run Me.EXE"#)
        XCTAssertNil(drive.windowsPath(for: exe, in: broad))
        XCTAssertNil(drive.windowsPath(for: exe, in: another))
        let top = c.appendingPathComponent("Top.exe")
        try write(top, image())
        XCTAssertEqual(drive.windowsPath(for: top, in: prefix), #"C:\Top.exe"#)
        for policy in OpenedFilePolicy.allCases {
            let route = policy.route(for: exe, prefixes: [broad, another, prefix], runtimes: [local, fex],
                                     listed: [broad.id], drive: drive)
            XCTAssertEqual(route, .run(.existing(prefix)))
            XCTAssertFalse(route.offersCreation)
            XCTAssertEqual(route.destination { _ in XCTFail("Must not ask"); return nil }, .existing(prefix))
            XCTAssertEqual(policy.route(for: exe, prefixes: [broad, another], runtimes: [local, fex], drive: drive), .unavailable)
            XCTAssertEqual(policy.route(for: exe, prefixes: [prefix], runtimes: [local, fex],
                                        excluding: [prefix.id], drive: drive), .unavailable)
            XCTAssertEqual(policy.route(for: exe, prefixes: [prefix], runtimes: [local], drive: drive), .unavailable)
            XCTAssertEqual(policy.route(for: exe, prefixes: [prefix], runtimes: [local, failed], drive: drive), .unavailable)
        }
    }

    func testTwoClaimedStatesCannotBorrowOneAnothersProgram() throws {
        try seed()
        let first = try XCTUnwrap(prefix), original = exe
        prefix.metadata.id = UUID()
        prefix.directory = sandbox.root.appendingPathComponent("Second metadata", isDirectory: true)
        try write(metadata, JSONEncoder().encode(prefix.metadata))
        try seed()
        XCTAssertNotNil(drive.url(for: first))
        XCTAssertNotNil(drive.url(for: prefix))
        XCTAssertNil(drive.windowsPath(for: original, in: prefix))
        XCTAssertNil(drive.windowsPath(for: exe, in: first))
        let fex = try runner()
        for policy in OpenedFilePolicy.allCases {
            XCTAssertEqual(policy.route(for: original, prefixes: [prefix, first], runtimes: [fex], drive: drive),
                           .run(.existing(first)))
            XCTAssertEqual(policy.route(for: exe, prefixes: [first, prefix], runtimes: [fex], drive: drive),
                           .run(.existing(prefix)))
        }
        let jump = c.appendingPathComponent("Other.exe")
        try fm.createSymbolicLink(at: jump, withDestinationURL: original)
        refused(jump)
    }

    func testMissingStateIsNotCreatedAndMissingOrCopiedOwnerIsNeverAdopted() throws {
        XCTAssertNil(drive.url(for: prefix))
        refused(exe)
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try seed()
        var copy = try XCTUnwrap(prefix)
        copy.directory = sandbox.root.appendingPathComponent("Copied metadata")
        try write(copy.directory.appendingPathComponent(PrefixStore.metadataName), JSONEncoder().encode(copy.metadata))
        XCTAssertNil(drive.url(for: copy))
        XCTAssertNil(drive.windowsPath(for: exe, in: copy))
        XCTAssertNil(drive.owner(of: exe, among: [copy, prefix]))
        try write(owner, Data(copy.directory.path.utf8))
        XCTAssertNil(drive.url(for: prefix))
        refused(exe)
        try fm.removeItem(at: owner)
        refused(exe)
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testMetadataIdentityAndDedicatedPrefixAreRechecked() throws {
        try seed()
        let original = prefix.metadata
        var wrong = original
        wrong.id = UUID()
        try write(metadata, JSONEncoder().encode(wrong))
        refused(exe)
        wrong = original
        wrong.runnerTarget = "other"
        try write(metadata, JSONEncoder().encode(wrong))
        XCTAssertNil(drive.url(for: prefix))
        try write(metadata, JSONEncoder().encode(original))
        try write(prefix.directory.appendingPathComponent("system.reg"), Data([1]))
        refused(exe)
    }

    func testBusyStateIsNotExposedEvenWithoutAnAppBusyFlag() throws {
        try seed()
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(drive.url(for: prefix))
        refused(exe)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(drive.url(for: prefix)?.path, c.path)
    }

    func testWritableGuestAncestorsAndSharedMetadataAreRefused() throws {
        try seed()
        for url in [state, c, exe.deletingLastPathComponent(), exe] {
            let mode = try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: url.path)
            refused(exe)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let alias = sandbox.root.appendingPathComponent("shared-record")
        for url in [metadata, owner] {
            try fm.linkItem(at: url, to: alias)
            refused(exe)
            try fm.removeItem(at: alias)
        }
        XCTAssertNotNil(drive.windowsPath(for: exe, in: prefix))
    }

    func testNamespaceCannotBeStagedEvenOutsideDriveOrInAnotherHome() throws {
        try seed()
        for file in [state.appendingPathComponent("cache/app.exe"), root.appendingPathComponent("bad-id/game.exe"),
                     state.appendingPathComponent("home/prefix/drive_c-copy/app.exe"),
                     c.appendingPathComponent("setup.MSI"), c.appendingPathComponent("local.bat")] {
            try write(file, image())
            refused(file)
        }
        let otherHome = sandbox.root.appendingPathComponent("Different")
        let other = DarwinFEXDrive(environment: ["HOME": otherHome.path], home: otherHome, isolated: false)
        XCTAssertNil(other.windowsPath(for: exe, in: prefix))
        XCTAssertEqual(OpenedFilePolicy.autoCreate.route(for: exe, prefixes: [prefix], runtimes: [wine()], drive: other),
                       .unavailable)
        let env = ["HOME": otherHome.path, FineWinePaths.homeOverrideVariable: sandbox.root.path]
        let override = DarwinFEXDrive(environment: env, home: otherHome, isolated: true)
        XCTAssertEqual(override.url(for: prefix)?.path, c.path)
        XCTAssertTrue(DarwinFEXDrive.isInState(root))
        XCTAssertTrue(DarwinFEXDrive.isInState(URL(fileURLWithPath: exe.path.lowercased())))
    }

    func testOnlyTheStandardDarwinHomeAliasCanReachTheOwnedDrive() throws {
        try seed()
        let path = sandbox.root.path
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            let alias = String(path.dropFirst("/private".count))
            let alt = DarwinFEXDrive(environment: ["HOME": alias], home: sandbox.root, isolated: false)
            let file = URL(fileURLWithPath: alias + String(exe.path.dropFirst(path.count)))
            XCTAssertEqual(alt.windowsPath(for: file, in: prefix), #"C:\Program Files\示例\Run Me.EXE"#)
        }
        let redirected = sandbox.root.appendingPathComponent("indirect-home")
        try fm.createSymbolicLink(at: redirected, withDestinationURL: sandbox.root)
        let bad = DarwinFEXDrive(environment: ["HOME": redirected.path], home: sandbox.root, isolated: false)
        XCTAssertNil(bad.url(for: prefix))
        XCTAssertNil(bad.windowsPath(for: exe, in: prefix))
    }

    func testRejectsRedirectedAncestorsRecordsLeafAndOutsideAliases() throws {
        try seed()
        let moved = sandbox.root.appendingPathComponent("Moved")
        for url in [root, state, owner, prefix.directory, metadata, state.appendingPathComponent("home"),
                    c.deletingLastPathComponent(), c, exe.deletingLastPathComponent(), exe] {
            try fm.moveItem(at: url, to: moved)
            try fm.createSymbolicLink(at: url, withDestinationURL: moved)
            refused(exe)
            try fm.removeItem(at: url)
            try fm.moveItem(at: moved, to: url)
        }
        let outside = sandbox.root.appendingPathComponent("Linked")
        try fm.createSymbolicLink(at: outside, withDestinationURL: exe.deletingLastPathComponent())
        refused(outside.appendingPathComponent(exe.lastPathComponent))
        let link = c.appendingPathComponent("Linked.exe")
        try fm.linkItem(at: exe, to: link)
        refused(link)
        refused(exe)
    }

    func testWindowsPathNeverAliasesAnotherFileOrAcceptsAnUnusablePE() throws {
        try seed()
        for name in ["alias\\Game.exe", "bad:name.exe", "stream?.exe", "bad\nname.exe", "dir./app.exe", "dir /app.exe"] {
            let file = c.appendingPathComponent(name)
            try write(file, image())
            refused(file)
        }
        for data in [Data("MZ".utf8), image(dll: true), image(machine: 0x14c), image(machine: 0xaa64)] {
            try write(exe, data)
            refused(exe)
        }
        let pipe = c.appendingPathComponent("Pipe.exe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        refused(pipe)
    }

    func testOutsideFilesKeepTheUsualWineFirstAndFEXChoices() throws {
        let outside = root.deletingLastPathComponent().appendingPathComponent("FineWine-FEX-Darwin-copy/Game.exe")
        try write(outside, image())
        let local = wine(), fex = try runner()
        XCTAssertFalse(DarwinFEXDrive.isInState(outside))
        XCTAssertTrue(OpenedFilePolicy.acceptsFile(outside))
        XCTAssertEqual(OpenedFilePolicy.autoCreate.route(for: outside, prefixes: [], runtimes: [fex, local], drive: drive),
                       .run(.new(local, runnerTarget: nil)))
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: outside, prefixes: [], runtimes: [fex, local], drive: drive),
                       .choose([.new(local, runnerTarget: nil), .new(fex, runnerTarget: RuntimeStore.fexTarget)]))
    }
}
