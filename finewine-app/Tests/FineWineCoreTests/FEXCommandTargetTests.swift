// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class FEXCommandTargetTests: XCTestCase {
    private let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.msi.v1"])

    private var openHello: RunnerHello {
        var receipt = hello
        receipt.features += ["fex.launch-policy.v1", "fex.command-open.v1"]
        return receipt
    }

    private func command(_ path: String, _ arguments: [String] = []) -> Program {
        var program = Program(name: "Command", windowsPath: path, arguments: arguments)
        program.isCommand = true
        return program
    }

    func testAbsoluteExecutablesKeepArgumentsSeparateFromTheTarget() {
        let args = ["two words", "", "--result", "data.msi"]
        XCTAssertEqual(FEXCommandTarget(command(#"c:\Program Files\工具.EXE"#, args), hello: hello), .guestEXE)
        XCTAssertEqual(FEXCommandTarget(command("/example/工具 File.ExE", args), hello: hello), .localEXE)
        for path in ["", "notepad", "tool.exe", "~/tool.exe", "file:///example/tool.exe", "https://example.invalid/tool.exe",
                     #"\\host\share\tool.exe"#, #"Z:\tool.exe"#, "C:/tool.exe", #"C:tool.exe"#, #"C:\.exe"#,
                     #"C:\..\tool.exe"#, #"C:\path.\tool.exe"#, #"C:\folder\"#, #"C:\file.txt"#, #"C:\setup.msi"#,
                     "/example/file.bat", "/example/.exe", "/example/.msi", "//server/tool.exe", "/example/../tool.exe",
                     "/example/tool.exe/", "/example/tool\0.exe", "/example/tool\n.exe"] {
            XCTAssertNil(FEXCommandTarget(command(path, ["tool.exe"]), hello: hello), path.debugDescription)
        }
        for argument in ["bad\0value", "bad\nvalue", "bad\u{2028}value", "bad\u{2029}value", String(repeating: "x", count: 32767)] {
            XCTAssertNil(FEXCommandTarget(command(#"C:\tool.exe"#, [argument]), hello: hello))
            XCTAssertNil(FEXCommandTarget(command("/example/tool.exe", [argument]), hello: hello))
        }
    }

    func testEditableArgumentsKeepEmptyAndEscapedValuesButRejectOpenQuotes() {
        let arguments = ["", "two words", #"C:\A Folder\"#, #"before\"after"#]
        let line = arguments.map(ProgramScanner.quotedArgument).joined(separator: " ")
        XCTAssertEqual(FEXCommandTarget.parsedArguments(line), arguments)
        XCTAssertEqual(FEXCommandTarget.parsedArguments(""), [])
        XCTAssertNil(FEXCommandTarget.parsedArguments("two\0words"))
        XCTAssertNil(FEXCommandTarget.parsedArguments("two\u{2028}words"))
        XCTAssertNil(FEXCommandTarget.parsedArguments(#"--name "not closed"#))
        XCTAssertNil(FEXCommandTarget.parsedArguments(#""C:\A Folder\""#))
    }

    func testDocumentOpenRequiresBothReceiptsAndAnUnkeyedCommand() {
        for path in [#"C:\Notes.txt"#, #"c:\游戏 目录\设置.InI"#] {
            var item = command(path)
            XCTAssertEqual(FEXCommandTarget(item, hello: openHello), .guestDocument)
            for feature in ["fex.command-open.v1", "fex.launch-policy.v1", "fex.darwin.v1"] {
                var old = openHello
                old.features.removeAll { $0 == feature }
                old.features.append(feature + "0")
                XCTAssertNil(FEXCommandTarget(item, hello: old))
            }
            item.runnerKey = "architecture"
            XCTAssertNil(FEXCommandTarget(item, hello: openHello))
            item.runnerKey = nil
            item.isCommand = false
            XCTAssertNil(FEXCommandTarget(item, hello: openHello))
            var installed = FEXProgramDraft()
            installed.executable = path
            XCTAssertTrue(installed.suggestedName.isEmpty)
        }
    }

    func testDocumentIsOneLiteralGuestFileNotAShellOrAnInstaller() {
        for path in ["notepad", "readme.txt", "/tmp/info.txt", "file:///tmp/info.ini", "https://example.invalid/info.txt",
                     #"\\host\share\info.txt"#, #"\\?\C:\info.ini"#, #"Z:\info.txt"#, #"C:info.txt"#, "C:/info.ini",
                     #"C:\..\info.txt"#, #"C:\.\info.ini"#, #"C:\a.\info.txt"#, #"C:\a \info.txt"#, #"C:\a\\info.ini"#,
                     "C:\\..\\\u{301}info.txt", #"C:\.txt"#, #"C:\.ini"#, #"C:\info.txt "#, #""C:\info.txt""#,
                     #"C:\x.exe:stream.txt"#, #"C:\%TEMP%\info.txt"#, "C:\\a\u{2028}b.ini", "C:\\a\0b.txt",
                     #"C:\Users\USER\DownLoads\note.txt"#, #"C:\nul.txt"#, #"C:\Com1 .backup.ini"#, #"C:\conout$.txt"#,
                     #"C:\LPT1\file.ini"#, #"C:\LPT².txt"#, #"C:\CLOCK$.txt"#, #"C:\PROGRA~1\a.txt"#, #"C:\LONG~XYZ.ini"#,
                     #"C:\file?.txt"#, #"C:\folder\*.ini"#, #"C:\a|b.txt"#, #"C:\a"b.txt"#,
                     #"C:\a.bat"#, #"C:\a.cmd"#, #"C:\a.ps1"#, #"C:\a.vbs"#, #"C:\a.reg"#, #"C:\a.lnk"#, #"C:\a.url"#,
                     #"C:\a.html"#, #"C:\a.pdf"#, #"C:\a.msi"#, #"C:\a.txt.exe "#, #"C:\a.txt\"#] {
            XCTAssertNil(FEXCommandTarget(command(path), hello: openHello), path.debugDescription)
        }
        for args in [[""], ["/p"], ["/quiet"], ["&", "cmd.exe"], [#"C:\another.txt"#]] {
            XCTAssertNil(FEXCommandTarget(command(#"C:\note.txt"#, args), hello: openHello))
        }
        var item = command(#"C:\note.txt"#)
        item.workingDirectory = #"C:\Data"#
        XCTAssertNil(FEXCommandTarget(item, hello: openHello))
        XCTAssertEqual(FEXCommandTarget(command(#"C:\note.txt.exe"#, ["--flag"]), hello: openHello), .guestEXE)
        XCTAssertNil(FEXCommandTarget(command("/example/note.txt.msi", ["--flag"]), hello: openHello))
    }

    func testDocumentFitsWineNotepadAndTheRunnerDirectoryWalk() {
        let base = #"C:\Documents\📝"#
        let stem = base + String(repeating: "x", count: 259 - base.utf16.count - 4)
        XCTAssertEqual(FEXCommandTarget(command(stem + ".txt"), hello: openHello), .guestDocument)
        XCTAssertNil(FEXCommandTarget(command(stem + "x.txt"), hello: openHello))
        let deep = #"C:\"# + String(repeating: #"a\"#, count: 63)
        XCTAssertEqual(FEXCommandTarget(command(deep + "a.ini"), hello: openHello), .guestDocument)
        XCTAssertNil(FEXCommandTarget(command(deep + #"a\a.ini"#), hello: openHello))
        let wide = #"C:\"# + String(repeating: "文", count: 83) + "ab"
        XCTAssertEqual(FEXCommandTarget(command(wide + ".txt"), hello: openHello), .guestDocument)
        XCTAssertNil(FEXCommandTarget(command(wide + "x.txt"), hello: openHello))
    }

    func testCommandWorkingDirectoryIsASeparateGuestPathOnly() {
        var program = command(#"C:\Game.exe"#)
        for directory in ["", #"c:\"#, #"C:\Folder Name\"#] {
            program.workingDirectory = directory
            XCTAssertEqual(FEXCommandTarget(program, hello: hello), .guestEXE)
        }
        for directory in [#"Z:\"#, #"C:\folder\..\other"#, #"C:\GAME.EXE\"#, #"C:\folder "#,
                          #""C:\folder""#, "/tmp", #"C:\"# + String(repeating: "x", count: 32764)] {
            program.workingDirectory = directory
            XCTAssertNil(FEXCommandTarget(program, hello: hello))
        }
        for file in ["/example/game.exe", "/example/setup.msi"] {
            var local = command(file)
            local.workingDirectory = #"C:\folder"#
            XCTAssertNil(FEXCommandTarget(local, hello: hello))
        }
    }

    func testBudgetIncludesGuestExecutableNULRecordsAndEscapedCommandLine() {
        // Compute the limits by materializing the two formats the helper consumes.
        func check(_ path: String, stagedAs guest: String? = nil, arguments: [String] = []) {
            let words = [guest ?? path] + arguments
            let records = words.map { $0 + "\0" }.joined()
            let line = words.map(ProgramScanner.quotedArgument).joined(separator: " ")
            // One more unquoted argument requires a record NUL and a separating space.
            let room = 32766 - max(records.utf16.count, line.utf16.count) - 1
            let filler = String(repeating: "x", count: room)
            XCTAssertNotNil(FEXCommandTarget(command(path, arguments + [filler]), hello: hello))
            XCTAssertNil(FEXCommandTarget(command(path, arguments + [filler + "x"]), hello: hello))
        }
        check(#"C:\a.exe"#)
        check(#"C:\Program Files\工具🛠.exe"#, arguments: ["", "🛠", #"C:\Folder Name\\"#, #"three\\\"quotes"#])
        check("/a.exe", stagedAs: #"C:\FineWineInput\input.exe"#)
        check("/example/a very long Mac name not seen by CreateProcessW.exe", stagedAs: #"C:\FineWineInput\input.exe"#)
        let combining = String(repeating: "\"\u{301}", count: 11_000)
        XCTAssertNil(FEXCommandTarget(command(#"C:\game.exe"#, [combining]), hello: hello))
    }

    func testMSIRequiresItsOwnFeatureAndOnlyOneOptionalQuietSwitch() {
        let path = "/example/Installer File.MsI"
        for args in [[], ["/qn"], ["/quiet"], ["/QN"], ["/Quiet"]] {
            XCTAssertEqual(FEXCommandTarget(command(path, args), hello: hello), .localMSI)
        }
        for args in [[""], ["/i"], ["/passive"], ["/qn", "/quiet"], ["/qn /quiet"], ["/qn", "KEY=value"]] {
            XCTAssertNil(FEXCommandTarget(command(path, args), hello: hello))
        }
        var withEnvironment = command(path)
        withEnvironment.environment = [.init(name: "AppFlag", value: "private")]
        XCTAssertNil(FEXCommandTarget(withEnvironment, hello: hello))
        var old = hello
        old.features = ["fex.darwin.v1", "fex.launch-policy.v1", "fex.msi.v10"]
        XCTAssertNil(FEXCommandTarget(command(path), hello: old))
        XCTAssertEqual(FEXCommandTarget(command("/example/tool.exe"), hello: old), .localEXE)
    }

    func testOnlyVerifiedFEXCommandsNotProbesOrInstalledPrograms() {
        var program = command(#"C:\Tool.exe"#)
        XCTAssertNil(FEXCommandTarget(program, hello: nil))
        for other in [RunnerHello(protocol: 2, runner: hello.runner, features: hello.features),
                      RunnerHello(protocol: 1, runner: "vm", features: hello.features),
                      RunnerHello(protocol: 1, runner: hello.runner, features: ["fex.msi.v1"])] {
            XCTAssertNil(FEXCommandTarget(program, hello: other))
        }
        program.runnerKey = "architecture"
        XCTAssertNil(FEXCommandTarget(program, hello: hello))
        program.runnerKey = nil
        program.isCommand = false
        XCTAssertNil(FEXCommandTarget(program, hello: hello))
    }

    func testSavedDocumentRechecksFolderPolicyBeforeStartingTheRunner() throws {
        let sandbox = Sandbox()
        let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(openHello), as: UTF8.self))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: hello.runner).utf8))
        let runtime = WineRuntime(manifest: manifest, root: fake.root, kind: .external)
        let setup = (runtime: runtime, client: try XCTUnwrap(runtime.runnerClient), target: RuntimeStore.fexTarget)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner())
        var metadata = PrefixMetadata(name: "Commands", runtimeID: runtime.id)
        metadata.runnerTarget = setup.target
        let item = command(#"C:\Docs\settings.ini"#)
        metadata.programs = [item]
        XCTAssertEqual(FEXCommandTarget(item, hello: runtime.runnerHello, settings: metadata.settings), .guestDocument)
        metadata.settings.keepsFEXDownloadsPrivate = false
        let prefix = Prefix(metadata: metadata, directory: sandbox.root)
        XCTAssertThrowsError(try service.launchOnRunner(item, in: prefix, setup: setup, events: nil, onExit: { _ in })) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("command.fex_invalid")))
        }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertEqual(FEXCommandTarget(command(#"C:\Tool.exe"#), hello: openHello, settings: metadata.settings), .guestEXE)
        metadata.settings.foldersKeptInPrefix.append(.downloads)
        XCTAssertEqual(FEXCommandTarget(item, hello: openHello, settings: metadata.settings), .guestDocument)
    }

    func testSavedCommandsAreCheckedBeforeEitherRunnerVerb() throws {
        let sandbox = Sandbox()
        let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: hello.runner).utf8))
        let runtime = WineRuntime(manifest: manifest, root: fake.root, kind: .external)
        XCTAssertEqual(runtime.runnerHello, hello)
        let setup = (runtime: runtime, client: try XCTUnwrap(runtime.runnerClient), target: RuntimeStore.fexTarget)
        var metadata = PrefixMetadata(name: "Commands", runtimeID: runtime.id)
        metadata.runnerTarget = setup.target
        metadata.programs = [command("notepad"), command(#"C:\file.txt"#), command(#"C:\Setup.msi"#),
                             command("/example/Setup.msi", ["/bad"]), command("/example/.exe"),
                             command(#"C:\tool.exe"#, [String(repeating: "x", count: 32766)]),
                             command("/example/game.exe", [String(repeating: "x", count: 32766)])]
        let prefix = Prefix(metadata: metadata, directory: sandbox.root)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner())
        for program in metadata.programs {
            XCTAssertThrowsError(try service.launchOnRunner(program, in: prefix, setup: setup, events: nil, onExit: { _ in })) {
                XCTAssertEqual($0 as? FineWineError, FineWineError(tr("command.fex_invalid")))
            }
        }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertTrue(fake.calls("run-file").isEmpty)
    }

    func testSavedCommandIsNotTheSteamGameEvenAtTheSameGuestPath() throws {
        let sandbox = Sandbox()
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), volumes: FakeVolumes())
        var metadata = PrefixMetadata(name: "Commands", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = RuntimeStore.fexTarget
        metadata.steamAppID = "12345"
        let path = SteamVM.guestGameFolder(appID: "12345") + #"\game.exe"#
        let installed = Program(name: "Game", windowsPath: path)
        let saved = command(path, ["--diagnostics"])
        metadata.programs = [installed, saved]
        let prefix = Prefix(metadata: metadata, directory: sandbox.root)
        XCTAssertNotNil(service.steamLaunchURL(for: installed, in: prefix))
        XCTAssertNil(service.steamLaunchURL(for: saved, in: prefix))
    }

    func testImmediateAndReloadedCommandsUseTheSameRunnerRequestWithoutMergingByPath() throws {
        let sandbox = Sandbox()
        let receipt = openHello
        let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self))
        let capture = #"--launch-policy) /bin/cp "$2" "$DIR/request.json" || exit 126; shift 2;;"#
        sandbox.write(FakeRunner.script.replacingOccurrences(of: "--prefix)", with: capture + "\n--prefix)"), to: fake.executable)
        fake.install(in: sandbox, id: receipt.runner)
        let volumes = FakeVolumes()
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: nil, volumes: volumes)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store, volumes: volumes)
        let runtime = try XCTUnwrap(store.runtime(id: receipt.runner))
        var prefix = try service.createPrefix(name: "Commands", runtime: runtime, runnerTarget: RuntimeStore.fexTarget)
        let guest = #"C:\Games\测试 工具\Endfield.exe"#
        let document = #"c:\Games\测试 工具\Notes & Tips.TXT"#
        let installed = Program(name: "Game", windowsPath: guest, shortcutPath: "/example/Game.app")
        prefix = try service.addProgram(installed, to: prefix)
        let local = sandbox.root.appendingPathComponent("Local Tool.exe")
        let package = sandbox.root.appendingPathComponent("Local Setup.msi")
        for file in [local, package] { sandbox.write("fixture", to: file) }
        let arguments = ["--result", "two words", "", #"C:\End With\"#, #"a\"b"#]
        let environment = [EnvironmentVariable(name: "GameFlag", value: "guest-only")]
        var commands = [Program]()
        for (path, argv) in [(guest, arguments), (guest, ["--other"]), (document, []),
                             (local.path, arguments), (package.path, ["/quiet"])] {
            let msi = path == package.path
            let line = ([path] + argv).map(ProgramScanner.quotedArgument).joined(separator: " ")
            let item = try Program.command(line, in: prefix, onRunner: true, environment: msi ? [] : environment)
            let verb = path.hasPrefix("/") ? "run-file" : "launch"
            for saved in [false, true] {
                let status = LockedBox<Int32?>(nil)
                let before = fake.calls(verb).count
                if saved {
                    try service.addProgram(item, to: prefix)
                    prefix = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
                    commands.append(item)
                    XCTAssertEqual(prefix.metadata.programs, [installed] + commands)
                    try service.launch(programID: item.id, in: prefix, onExit: { status.set($0) })
                } else {
                    try service.launch(item, in: prefix, onExit: { status.set($0) })
                }
                XCTAssertTrue(waitUntil { status.get() != nil })
                XCTAssertEqual(status.get(), 0)
                XCTAssertEqual(fake.calls(verb).count, before + 1)
                let call = try XCTUnwrap(fake.calls(verb).last)
                let selector = try XCTUnwrap(call.firstIndex(of: verb == "launch" ? "--path" : "--file"))
                XCTAssertEqual(call[selector + 1], path)
                XCTAssertFalse(call.contains("--cwd"))
                XCTAssertNil(fake.environment(of: verb)["GameFlag"])
                XCTAssertEqual(service.prefixes.load(directory: prefix.directory)?.metadata.programs, [installed] + commands)
                if msi {
                    XCTAssertFalse(call.contains("--launch-policy"))
                    let arg = try XCTUnwrap(call.firstIndex(of: "--arg"))
                    XCTAssertEqual(call[arg + 1], "/quiet")
                } else {
                    XCTAssertTrue(call.contains("--launch-policy"))
                    XCTAssertFalse(call.contains("--arg"))
                    XCTAssertEqual(call.filter { $0 == "--result" }.count, 1)
                    XCTAssertFalse(call.contains("guest-only"))
                    let data = try Data(contentsOf: fake.root.appendingPathComponent("request.json"))
                    let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    XCTAssertEqual(request["isCommand"] as? Bool, true)
                    XCTAssertEqual(request["arguments"] as? [String], argv)
                    XCTAssertEqual(request["environment"] as? [[String: String]], [["name": "GameFlag", "value": "guest-only"]])
                }
            }
        }
    }
}
