// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXCommandTests: XCTestCase {
    private func command(_ path: String = #"C:\windows\system32\cmd.exe"#,
                         environment: [EnvironmentVariable] = []) -> Program {
        var program = Program(name: "Command", windowsPath: path, environment: environment)
        program.isCommand = true
        return program
    }

    private func log(_ extra: String) -> CommandLog {
        CommandLog(file: URL(fileURLWithPath: "/unused/private-command.log"), extraChannels: extra)
    }

    private func defaults() -> PrefixSettings {
        var settings = PrefixSettings()
        settings.matchAudioDevicePeriod = false
        settings.useGlobalPipelineArchiveLimit = false
        return settings
    }

    // Mirror runner.py's launch_context: only the basename, isCommand and name/value
    // pairs go to the real FineWineRunnerPlan decoder. No file or subprocess needed.
    private func plan(_ program: Program, _ settings: PrefixSettings,
                      _ rows: [EnvironmentVariable]) throws -> [String: Any] {
        let launch: [String: Any] = ["executable": WindowsPath.lastComponent(program.windowsPath),
                                     "isCommand": program.isCommand,
                                     "environment": rows.map { ["name": $0.name, "value": $0.value] }]
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let input = try JSONSerialization.data(withJSONObject: ["settings": saved, "launch": launch])
        let policy = try DarwinFEXLaunchPolicy(input: input, displayScale: 1)
        let output = try JSONEncoder().encode(policy)
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("private-command.log"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
    }

    func testDefaultsAndOrderedCommandLogChannelsReachRunnerPlan() throws {
        let program = command()
        for (logging, field, base) in [(false, "-all", "-all"), (false, "", "-all"),
                                       (true, "", PrefixSettings.debugLoggingWineChannels),
                                       (true, "-all", PrefixSettings.debugLoggingWineChannels),
                                       (true, "err+all", "err+all")] {
            var settings = defaults()
            settings.debugLogging = logging
            settings.debugChannels = field
            let rows = try DarwinFEXCommand.environment(for: program, settings: settings,
                                                         log: log(" , +pid, , trace+driverinit, -pid, +pid, "))
            let expected = base + ",+pid,trace+driverinit,-pid,+pid"
            XCTAssertEqual(rows.map(\.name), ["WINEDEBUG"])
            XCTAssertEqual(rows.map(\.value), [expected])
            XCTAssertEqual(try plan(program, settings, rows)["debugChannels"] as? String, expected)
        }
    }

    func testLastExactCommandValueWinsOverPrefixWithoutCopyingPrefixRows() throws {
        var settings = defaults()
        settings.debugChannels = "+seh"
        settings.environment = [.init(name: "WINEDEBUG", value: "invalid;shadowed"),
                                .init(name: "WINEDEBUG", value: "warn+threadname"),
                                .init(name: "PrefixFlag", value: "prefix")]
        let prefixOnly = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log("+pid"))
        XCTAssertEqual(prefixOnly.map(\.name), ["WINEDEBUG"])
        XCTAssertEqual(prefixOnly.map(\.value), ["warn+threadname,+pid"])
        XCTAssertEqual(try plan(command(), settings, prefixOnly)["debugChannels"] as? String, "warn+threadname,+pid")

        let flag = EnvironmentVariable(name: "GameFlag", value: "two words")
        let dll = EnvironmentVariable(name: "WINEDLLOVERRIDES", value: "ddraw=b")
        let original: [EnvironmentVariable] = [.init(name: "WINEDEBUG", value: "invalid;shadowed"), flag,
                                                .init(name: "WINEDEBUG", value: "trace+service"), dll,
                                                .init(name: "winedebug", value: "+ignored")]
        let program = command("/unused/Endfield.EXE", environment: original)
        let rows = try DarwinFEXCommand.environment(for: program, settings: settings, log: log(" +pid "))
        XCTAssertEqual(rows.filter { $0.name != "WINEDEBUG" }, original.filter { $0.name != "WINEDEBUG" })
        XCTAssertEqual(rows.filter { $0.name == "WINEDEBUG" }.map(\.value), ["trace+service,+pid"])
        XCTAssertEqual(program.environment, original)
        let output = try plan(program, settings, rows)
        XCTAssertEqual(output["debugChannels"] as? String, "trace+service,+pid")
        XCTAssertEqual(output["windowsEnvironment"] as? [String: String],
                       ["PrefixFlag": "prefix", "GameFlag": "two words"])
        XCTAssertEqual(output["guestEnvironment"] as? [String: String], [:])
        XCTAssertEqual(output["dllOverrides"] as? [String: String], ["ddraw": "b"])
        XCTAssertEqual(output["prependArguments"] as? [String], [])
    }

    func testFileOnlyLogDoesNotSynthesizeAnOverrideAndExplicitSilenceStaysSilent() throws {
        var settings = defaults()
        settings.debugLogging = true
        settings.metalPipelineArchive = true
        let empty = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(" ,\t, "))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try plan(command(), settings, empty)["debugChannels"] as? String,
                       PrefixSettings.debugLoggingWineChannels)

        for value in ["", "-all"] {
            let silence = EnvironmentVariable(name: "WINEDEBUG", value: value)
            for fromCommand in [false, true] {
                settings.environment = fromCommand ? [] : [silence]
                let program = command(environment: fromCommand ? [silence] : [])
                let unchanged = try DarwinFEXCommand.environment(for: program, settings: settings, log: log(""))
                XCTAssertEqual(unchanged, program.environment)
                XCTAssertEqual(try plan(program, settings, unchanged)["debugChannels"] as? String, "-all")
                let rows = try DarwinFEXCommand.environment(for: program, settings: settings, log: log("+console"))
                let output = try plan(program, settings, rows)
                XCTAssertEqual(output["debugChannels"] as? String, "-all,+console")
                XCTAssertEqual((output["dxmt"] as? [String: Any])?["logArchive"] as? Bool, true)
            }
        }
    }

    func testCombinedChannelGrammarAndByteBoundaryDoNotEchoValues() throws {
        let settings = defaults()
        let full = "+" + String(repeating: "x", count: 1024 - "-all,+".utf8.count)
        let rows = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(full))
        XCTAssertEqual(try plan(command(), settings, rows)["debugChannels"] as? String, "-all," + full)
        for invalid in [full + "x", "+private;echo", "+private\n", "+private\0", "++private", "private", "+中文"] {
            XCTAssertThrowsError(try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(invalid))) {
                XCTAssertEqual($0 as? FineWineError, FineWineError("invalid Wine debug channel list"))
            }
        }
        let invalid = command(environment: [.init(name: "WINEDEBUG", value: "private;invalid")])
        XCTAssertThrowsError(try DarwinFEXCommand.environment(for: invalid, settings: settings, log: log("+pid")))
    }

    func testDocumentLogPreservesCommandRowsButDoesNotTurnTheFileIntoAnExecutable() throws {
        let settings = defaults()
        let flag = EnvironmentVariable(name: "AppFlag", value: "guest-only")
        let item = command(#"C:\My Docs\private.ini"#, environment: [flag])
        let rows = try DarwinFEXCommand.environment(for: item, settings: settings, log: log("+pid"))
        XCTAssertEqual(item.environment, [flag])
        XCTAssertEqual(rows.map(\.name), ["AppFlag", "WINEDEBUG"])
        XCTAssertEqual(rows.map(\.value), ["guest-only", "-all,+pid"])
        // The runner supplies the executable of the association to Plan, never the document.
        XCTAssertThrowsError(try plan(item, settings, rows))
        let output = try plan(command(#"C:\windows\system32\notepad.exe"#), settings, rows)
        XCTAssertEqual(output["windowsEnvironment"] as? [String: String], ["AppFlag": "guest-only"])
        XCTAssertEqual(output["prependArguments"] as? [String], [])
        XCTAssertEqual(output["debugChannels"] as? String, "-all,+pid")
    }

    func testRejectsSavedProgramsInstallersAndAppKeysEvenForFileOnlyLogging() {
        var saved = command()
        saved.isCommand = false
        var probe = command()
        probe.runnerKey = "architecture"
        var withArguments = command(#"C:\notes.txt"#)
        withArguments.arguments = ["/p"]
        for var program in [saved, probe, command("/unused/package.MsI"), command(#"C:\Setup.msi"#),
                            withArguments, command("/unused/notes.txt"), command(#"C:\..\notes.ini"#),
                            command("other.bat"), command(".exe")] {
            program.environment = [.init(name: "GameFlag", value: "private")]
            for extra in ["", "+pid"] {
                XCTAssertThrowsError(try DarwinFEXCommand.environment(for: program, settings: defaults(), log: log(extra))) {
                    XCTAssertFalse($0.localizedDescription.contains("private"))
                }
            }
        }
    }
}

/// An initialized disposable guest and a separate package. No host Wine, GUI or real prefix.
final class DarwinFEXDocumentTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private let id = UUID()
    private var state: URL { sandbox.root.appendingPathComponent(DarwinFEXShaderCaches.statePath + "/" + id.uuidString.lowercased()) }
    private var wine: URL { state.appendingPathComponent("home/prefix") }
    private var drive: URL { wine.appendingPathComponent("drive_c") }
    private var document: URL { drive.appendingPathComponent("Docs/Notes & 测试.txt") }
    private var editor: URL { drive.appendingPathComponent("windows/system32/notepad.exe") }
    private var package: URL { sandbox.root.appendingPathComponent("runtime") }
    private var reference: URL { package.appendingPathComponent("opt/wine-devel/lib/wine/x86_64-windows/notepad.exe") }
    private let raw = Data(#"c:\DOCS\notes & 测试.TXT"#.utf8)
    private var lock: Int32 = -1

    override func setUpWithError() throws {
        try fm.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try DarwinFEXLocalDirectory(state).create("runner.owner", data: Data(sandbox.root.appendingPathComponent("prefix").path.utf8))
        sandbox.write("", to: wine.appendingPathComponent(".finewine-ready"))
        sandbox.write("1", to: wine.appendingPathComponent(".update-timestamp"))
        sandbox.write("REGEDIT4", to: wine.appendingPathComponent("system.reg"))
        sandbox.write("MZ", to: drive.appendingPathComponent("windows/system32/kernel32.dll"))
        let devices = wine.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        sandbox.write("", to: document)
        var image = PEBuilder.make(images: [])
        let marker = "Wine builtin DLL\0".utf8
        image.replaceSubrange(0x40..<(0x40 + marker.count), with: marker)
        image.replaceSubrange(0x84..<0x86, with: Bytes.le16(0x8664))
        image.replaceSubrange(0x96..<0x98, with: Bytes.le16(2))
        image.replaceSubrange(0xd4..<0xd8, with: Bytes.le32(0x400))
        sandbox.write(image, to: editor)
        sandbox.write(image, to: reference)
        lock = open(state.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(lock, 3)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
    }

    override func tearDownWithError() throws {
        if lock >= 0 { close(lock) }
    }

    private func check(_ input: Data? = nil, fd: Int32? = nil) throws {
        try DarwinFEXDocument.check(input: input ?? raw, stateFD: fd ?? lock, package: SnapshotDirectory(package))
    }

    func testExplicitNotepadUsesTheSameLockedDocumentAndHandlerAfterSaving() throws {
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.command-open.v1"])
        var request = Program(name: "Notepad", windowsPath: "NOTEPAD.EXE", arguments: [String(decoding: raw, as: UTF8.self)])
        request.isCommand = true
        XCTAssertNil(FEXCommandTarget(request, hello: hello), "bare EXE names never reach launch --path")
        let documentCommand = try XCTUnwrap(DarwinFEXDocument.notepadCommand(request))
        let saved = try JSONDecoder().decode(Program.self, from: JSONEncoder().encode(documentCommand))
        XCTAssertEqual(FEXCommandTarget(saved, hello: hello), .guestDocument)
        XCTAssertEqual(saved.id, request.id)
        XCTAssertTrue(saved.arguments.isEmpty)
        let bytes = Data(saved.windowsPath.utf8)
        XCTAssertEqual(bytes, raw)
        try check(bytes)
        try fm.removeItem(at: document)
        XCTAssertThrowsError(try check(bytes), "Notepad must not create a missing file")
        sandbox.write("restored", to: document)
        try check(bytes)
        try fm.removeItem(at: editor)
        XCTAssertThrowsError(try check(bytes), "the requested application cannot choose its own handler")
        request.isCommand = false
        XCTAssertNil(DarwinFEXDocument.notepadCommand(request))
        request.isCommand = true
        request.runnerKey = "architecture"
        XCTAssertNil(DarwinFEXDocument.notepadCommand(request))
        request.runnerKey = nil
        request.workingDirectory = #"C:\other"#
        XCTAssertNil(DarwinFEXDocument.notepadCommand(request))
    }

    func testSystemEditorPasteNeedsTheExactDocumentAndVerifiedHandlerOnEveryLaunch() throws {
        var metadata = PrefixMetadata(id: id, name: "Commands", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = RuntimeStore.fexTarget
        let prefix = Prefix(metadata: metadata, directory: sandbox.root.appendingPathComponent("prefix"))
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.command-open.v1"])
        let path = #"C:\Docs\Release  Notes.txt"#
        let line = #"C:\Windows\SYSTEM32\Notepad.exe "# + path
        let rawEXE = try Program.command(line, in: prefix, onRunner: true)
        XCTAssertNil(FEXCommandTarget(rawEXE, hello: hello), "raw saved argv must not skip the document check")
        let item = try XCTUnwrap(FEXCommandTarget.parse(line, in: prefix))
        let saved = try JSONDecoder().decode(Program.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(FEXCommandTarget(saved, hello: hello), .guestDocument)
        XCTAssertEqual(saved.windowsPath, path)
        XCTAssertTrue(saved.arguments.isEmpty && saved.workingDirectory.isEmpty)
        let input = Data(saved.windowsPath.utf8)
        sandbox.write("other", to: drive.appendingPathComponent("Docs/Release Notes.txt"))
        XCTAssertThrowsError(try check(input), "do not rebuild a different filename from split argv")
        sandbox.write("fixture", to: drive.appendingPathComponent("Docs/Release  Notes.txt"))
        try check(input)
        let alias = drive.appendingPathComponent("windows/system32/NOTEPAD.exe.")
        sandbox.write("shadow", to: alias)
        XCTAssertThrowsError(try check(input))
        try fm.removeItem(at: alias)
        var forged = try Data(contentsOf: reference)
        forged[forged.count - 1] ^= 1
        try forged.write(to: editor)
        XCTAssertThrowsError(try check(input))
    }

    func testRawUTF8AndTheInheritedExclusiveLockAreRequired() throws {
        let other = try DarwinFEXLocalDirectory(state)
        let inherited = dup(lock)
        defer { close(inherited) }
        try check(fd: inherited)
        try check()
        XCTAssertThrowsError(try check(fd: other.fd))
        XCTAssertThrowsError(try check(fd: -1))
        XCTAssertNotEqual(flock(other.fd, LOCK_SH | LOCK_NB), 0, "checking must not release the supervisor's claim")
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        XCTAssertThrowsError(try check())
        XCTAssertEqual(flock(lock, LOCK_SH | LOCK_NB), 0)
        XCTAssertThrowsError(try check())
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        for invalid in [Data(), Data([0xff]), raw + Data([0]), raw + Data([10]), Data([0xef, 0xbb, 0xbf]) + raw,
                        Data(document.path.utf8), Data(#"C:\Docs\..\Docs\Notes & 测试.txt"#.utf8)] {
            XCTAssertThrowsError(try check(invalid), invalid.debugDescription)
        }
        let ini = drive.appendingPathComponent("Settings.ini")
        let path = Data(#"C:\settings.INI"#.utf8)
        XCTAssertThrowsError(try check(path))
        XCTAssertFalse(fm.fileExists(atPath: ini.path))
        sandbox.write("[options]", to: ini)
        try check(path)
        XCTAssertEqual(try Data(contentsOf: document), Data())
    }

    func testNeitherAliasesNorUntrustedGuestFilesAreAccepted() throws {
        let outside = sandbox.root.appendingPathComponent("Outside.txt")
        sandbox.write("private", to: outside)
        try fm.removeItem(at: document)
        try fm.createSymbolicLink(at: document, withDestinationURL: outside)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: document)
        try fm.linkItem(at: outside, to: document)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: document)
        XCTAssertEqual(mkfifo(document.path, 0o600), 0)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: document)
        try fm.createDirectory(at: document, withIntermediateDirectories: false)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: document)
        sandbox.write("data", to: document)
        for mode in [0o666, 0o4600, 0o200] {
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: document.path)
            XCTAssertThrowsError(try check())
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: document.path)
        try check()
        let folder = document.deletingLastPathComponent()
        let moved = sandbox.root.appendingPathComponent("elsewhere")
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
        XCTAssertThrowsError(try check())
        XCTAssertEqual(try Data(contentsOf: outside), Data("private".utf8))
    }

    func testRefusesAmbiguousWindowsNamesEvenWhenTheExactNameExists() throws {
        for alias in ["Docs/NOTES & 测试.TXT.", "DOCS ", "windows/system32/notepad.EXE.", "WINDOWS."] {
            let sibling = drive.appendingPathComponent(alias)
            sandbox.write("shadow", to: sibling)
            XCTAssertThrowsError(try check(), alias)
            try fm.removeItem(at: sibling)
        }
        // A case-sensitive test volume can also represent two plain spellings.
        let upper = drive.appendingPathComponent("Docs/NOTES & 测试.TXT")
        if !fm.fileExists(atPath: upper.path) {
            sandbox.write("shadow", to: upper)
            XCTAssertThrowsError(try check())
            try fm.removeItem(at: upper)
        }
        sandbox.write("not the requested file", to: drive.appendingPathComponent("Straße.txt"))
        XCTAssertThrowsError(try check(Data(#"C:\Strasse.txt"#.utf8)))
        try check()
    }

    func testHandlerMustBeTheUnmodifiedPackagedBuiltin() throws {
        var image = try Data(contentsOf: reference)
        image[image.count - 1] ^= 1 // DOS stub and PE headers still match.
        try image.write(to: editor)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: editor)
        XCTAssertThrowsError(try check())
        try fm.createSymbolicLink(at: editor, withDestinationURL: reference)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: editor)
        try fm.linkItem(at: reference, to: editor)
        XCTAssertThrowsError(try check())
        try fm.removeItem(at: editor)
        image[0x84] = 0
        for file in [editor, reference] { try image.write(to: file) }
        XCTAssertThrowsError(try check(), "matching invalid PE files do not make an AMD64 handler")
    }

    func testRefusesUnownedIncompleteOrRemappedDrive() throws {
        for file in [state.appendingPathComponent("runner.owner"), wine.appendingPathComponent(".finewine-ready")] {
            let saved = try Data(contentsOf: file)
            try fm.removeItem(at: file)
            XCTAssertThrowsError(try check())
            try DarwinFEXLocalDirectory(file.deletingLastPathComponent()).create(file.lastPathComponent, data: saved)
        }
        try check()
        let link = wine.appendingPathComponent("dosdevices/c:")
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: drive)
        XCTAssertThrowsError(try check(), "only the fixed relative c: mapping is valid")
    }
}
