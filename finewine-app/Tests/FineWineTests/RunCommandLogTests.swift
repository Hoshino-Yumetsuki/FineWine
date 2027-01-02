import FineWineCore
import XCTest
@testable import FineWine

/// Exercise the sheet's eligibility and submission without presenting a panel or writing a log.
final class RunCommandLogTests: XCTestCase {
    private let chosen = URL(fileURLWithPath: "/example/Chosen File.log")
    private let fallback = URL(fileURLWithPath: "/example/Default.log")

    private func prefix(runtime: String = RuntimeStore.fexRunnerID, target: String? = "x64") -> Prefix {
        var metadata = PrefixMetadata(name: "Example", runtimeID: runtime)
        metadata.runnerTarget = target
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/\(metadata.id)"))
    }

    private func mode(_ features: [String]) -> RunnerSettings {
        RunnerSettings(fexHello: RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features))
    }

    func testLaunchPolicyLogsGuestAndHostEXEsWithTheChosenFileAndChannels() throws {
        let x64 = prefix()
        let runner = mode(["fex.darwin.v1", "fex.launch-policy.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        for command in [#""C:\Program Files\Game.EXE" --open data.msi"#, #""/example/Local File.exe" --foo"#] {
            let program = try Program.command(command, in: x64, onRunner: true)
            XCTAssertTrue(runner.allowsCommandLog(for: program, in: x64.metadata, onRunner: true))
            target.logging = false
            XCTAssertNil(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
            target.logging = true
            target.logFile = chosen
            target.channels = "+tid, +seh"
            let log = try XCTUnwrap(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
            XCTAssertEqual(log.file, chosen)
            XCTAssertEqual(log.extraChannels, "+tid, +seh")
            XCTAssertTrue(program.environment.isEmpty)
        }
    }

    func testDocumentCommandsUseTheSamePickerParserAndLogAsTheExecutable() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.command-open.v1"])
        let runner = RunnerSettings(fexHello: hello)
        let exe = try Program.command(#"C:\sample.exe --old"#, in: x64, onRunner: true)
        let path = #"C:\My Files\配置 & 测试.ini"#
        let line = RunCommandTarget.pickedLine(path, replacing: exe, fex: true)
        var target = RunCommandTarget(prefixID: x64.id)
        target.logging = true
        let item = try XCTUnwrap(target.fexCommand(line, in: x64, hello: hello))
        XCTAssertEqual(item.program.windowsPath, path)
        XCTAssertTrue(item.program.arguments.isEmpty)
        XCTAssertTrue(item.allowsOptions)
        XCTAssertNil(target.commandLog(for: item.program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
        XCTAssertEqual(target.commandLog(for: item.program, in: x64, runner: runner, onRunner: true,
                                         hello: hello, defaultFile: fallback)?.file, fallback)
        XCTAssertNil(target.fexCommand(line + " --bad", in: x64, hello: hello))
        XCTAssertNil(target.fexCommand(line, in: x64, hello: nil))
    }

    func testToolNamesUseFixedRunnerRequestsNotCommandsOrTheirOptions() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.display.v1", "fex.launch-policy.v1"])
        var run = RunCommandTarget(prefixID: x64.id)
        run.variables = [.init(name: "Flag", value: "private")]
        run.logging = true
        run.logFile = chosen
        run.channels = "+pid"
        let names = ["notepad": "notepad", "regedit": "regedit", "control": "control", "taskmgr": "taskmgr",
                     "winecfg": "settings", "uninstaller": "appsfeatures"]
        XCTAssertEqual(Set(run.fexTools(in: x64, hello: hello).map(\.rawValue)), Set(names.keys))
        for (name, key) in names {
            for spelling in [name, " \(name.uppercased()).ExE\t"] {
                let tool = try XCTUnwrap(run.fexTool(spelling, in: x64, hello: hello), spelling)
                XCTAssertEqual(RunnerClient.toolArguments(prefix: x64.directory, target: "x64", tool: tool.runnerTool, result: nil),
                               ["tool", "--prefix", x64.directory.path, "--target", "x64", "--tool", key])
                XCTAssertNil(run.fexCommand(spelling, in: x64, hello: hello), "a tool isn't a saveable program")
            }
        }
        XCTAssertEqual(run.variables.first?.value, "private")
        XCTAssertEqual(run.logFile, chosen)
    }

    func testNoToolOnWrongPrefixHeadlessRunnerOrWithShellSyntax() {
        let x64 = prefix()
        let run = RunCommandTarget(prefixID: x64.id)
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.display.v1"])
        XCTAssertNil(run.fexTool("notepad", in: x64, hello: nil))
        XCTAssertNil(run.fexTool("notepad", in: prefix(), hello: hello))
        XCTAssertEqual(run.fexTool("notepad", in: x64, hello: hello), .notepad)
        XCTAssertNil(run.fexCommand(#"notepad C:\notes.txt"#, in: x64, hello: hello))
        var wrong = hello
        wrong.runner = "another-runner"
        XCTAssertTrue(run.fexTools(in: x64, hello: wrong).isEmpty)
        wrong = hello
        wrong.protocol = 2
        XCTAssertTrue(run.fexTools(in: x64, hello: wrong).isEmpty)
        for other in [prefix(target: "arm64"), prefix(runtime: "wine", target: nil), prefix(runtime: "vm")] {
            XCTAssertTrue(RunCommandTarget(prefixID: other.id).fexTools(in: other, hello: hello).isEmpty)
        }
        for features in [["fex.display.v1"], ["fex.darwin.v1"], ["fex.darwin.v1", "fex.display.v10"]] {
            var old = hello
            old.features = features
            XCTAssertTrue(run.fexTools(in: x64, hello: old).isEmpty)
        }
        for text in ["cmd", "cmd.exe /c ver", "start", "powershell", "explorer", "winefile", "rundll32", "msiexec",
                     "regedit /s C:\\evil.reg", "taskmgr /x", "control appwiz.cpl", "winecfg /v win7", "uninstaller /remove",
                     "notepad /p", "notepad.exe \"\"", "notepad\n", "regedit\0", "tasKmgr", "notepad & calc", "notepad|cmd", "./notepad.exe",
                     #"%SYSTEMROOT%\notepad.exe"#, "https://example.invalid/notepad.exe", "settings", "appsfeatures"] {
            XCTAssertNil(run.fexTool(text, in: x64, hello: hello), text.debugDescription)
            XCTAssertNil(run.fexCommand(text, in: x64, hello: hello), text.debugDescription)
        }
    }

    func testNotepadWithOneGuestDocumentUsesTheDocumentRouteAndReceipts() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.display.v1", "fex.command-open.v1", "fex.launch-policy.v1"])
        var run = RunCommandTarget(prefixID: x64.id)
        run.variables = [.init(name: "AppFlag", value: "guest")]
        run.logging = true
        for path in [#"C:\Notes.txt"#, #"c:\目录 A\设置 & B.InI"#] {
            let literal = ProgramScanner.quotedArgument(path)
            for line in [literal, "notepad " + literal, "NOTEPAD.ExE " + literal,
                         #"c:\WINDOWS\System32\Notepad "# + literal, #""C:\Windows\system32\notepad.exe" "# + literal] {
                XCTAssertNil(run.fexTool(line, in: x64, hello: hello))
                let candidate = try XCTUnwrap(run.fexCommand(line, in: x64, hello: hello), line)
                let doc = try candidate.validated()
                XCTAssertEqual(doc.windowsPath, path)
                XCTAssertEqual(doc.name, (WindowsPath.lastComponent(path) as NSString).deletingPathExtension)
                XCTAssertTrue(doc.arguments.isEmpty && doc.workingDirectory.isEmpty)
                XCTAssertEqual(doc.environment, run.variables)
                XCTAssertEqual(FEXCommandTarget(doc, hello: hello), .guestDocument)
                XCTAssertEqual(run.commandLog(for: doc, in: x64, runner: RunnerSettings(fexHello: hello), onRunner: true,
                                              hello: hello, defaultFile: fallback)?.file, fallback)
                for feature in ["fex.command-open.v1", "fex.launch-policy.v1"] {
                    var old = hello
                    old.features.removeAll { $0 == feature }
                    XCTAssertNil(run.fexCommand(line, in: x64, hello: old))
                    XCTAssertNil(FEXCommandTarget(doc, hello: old))
                }
            }
        }
        for line in [#"notepad /p C:\a.txt"#, #"notepad.exe C:\a.ini C:\b.txt"#, #"notepad C:\a.txt & cmd"#,
                     #"notepad C:\a.exe"#, #"notepad C:\a.reg"#, #"notepad C:\a.lnk"#, #"notepad C:\a.url"#, #"notepad C:\a.log"#,
                     #"notepad C:\a.txt:stream.ini"#, #"notepad C:\users\user\Downloads\a.txt"#, #"notepad Z:\tmp\a.txt"#,
                     #"notepad \\host\share\a.txt"#, #"notepad C:\..\a.txt"#, "notepad /tmp/a.txt", "notepad https://example.invalid/a.txt",
                     #"notepad "C:\a.txt"#, #"notepad "C:\a.txt" """#, #"regedit C:\a.txt"#, #"start C:\a.txt"#] {
            XCTAssertNil(run.fexCommand(line, in: x64, hello: hello), line)
            XCTAssertNil(run.fexTool(line, in: x64, hello: hello), line)
        }
        let old = try Program.command(#"notepad.exe "C:\private notes.txt""#, in: x64, onRunner: true)
        XCTAssertEqual(RunCommandTarget.pickedLine(#"C:\next.exe"#, replacing: old, fex: true), #"C:\next.exe"#)
        var shared = x64
        shared.metadata.settings.keepsFEXDownloadsPrivate = false
        XCTAssertTrue(run.fexTools(in: shared, hello: hello).isEmpty)
        XCTAssertNil(run.fexCommand(#"notepad C:\Notes.txt"#, in: shared, hello: hello))
        XCTAssertNil(run.fexCommand(#"C:\Notes.txt"#, in: shared, hello: hello))
        XCTAssertNotNil(run.fexCommand(#"C:\existing.exe"#, in: shared, hello: hello))
    }

    func testPastedPrivateDocumentKeepsSpacesAcrossRunSaveAndEdit() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.display.v1", "fex.command-open.v1", "fex.launch-policy.v1"])
        let run = RunCommandTarget(prefixID: x64.id)
        let path = #"C:\Program Files (x86)\My App\用户  设置.InI"#
        var shared = x64
        shared.metadata.settings.keepsFEXDownloadsPrivate = false
        for line in [path, "notepad " + path, "  NOTEPAD.exe\t" + path, #"C:\Windows\SYSTEM32\Notepad.ExE "# + path] {
            let candidate = try XCTUnwrap(run.fexCommand(line, in: x64, hello: hello), line)
            let doc = try candidate.validated()
            XCTAssertEqual(doc.windowsPath, path)
            XCTAssertEqual(doc.name, "用户  设置")
            XCTAssertEqual(FEXCommandTarget(doc, hello: hello), .guestDocument)
            XCTAssertNil(run.fexCommand(line, in: shared, hello: hello))
            let saved = try candidate.validated(as: "Preferences")
            let edit = ProgramEditTarget(prefix: x64, original: saved, revision: 0)
            XCTAssertEqual(edit.launchText, ProgramScanner.quotedArgument(path))
            let fields = edit.launchInput(saved, text: line)
            XCTAssertEqual(fields.arguments, "")
            XCTAssertEqual(try edit.validated(fields.program, arguments: fields.arguments, in: x64, hello: hello), saved)
        }
    }

    func testPastedDocumentDoesNotAbsorbSwitchesExtraFilesOrExecutableArguments() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.command-open.v1"])
        let run = RunCommandTarget(prefixID: x64.id)
        for first in ["", "notepad ", #"C:\windows\system32\notepad.exe "#] {
            for rest in [#"C:\first.txt second.ini"#, #"C:\first.txt C:\other.txt"#, #"C:\first --flag second.ini"#,
                         #"C:\My Files\x.txt /p"#, #"C:\x & calc.txt"#, #"C:\x | cmd.txt"#, #"C:\x "y.txt""#,
                         #"C:\My Files\..\x.ini"#, #"C:\Users\user\Downloads\a b.ini"#, #"C:\My Files\CON.txt"#,
                         #"%TEMP%\My Notes.txt"#, #"Z:\My Notes.txt"#, #"\\server\My Notes.txt"#, "https://example.invalid/a.txt"] {
                XCTAssertNil(run.fexCommand(first + rest, in: x64, hello: hello), first + rest)
            }
        }
        let line = #"C:\Tools\notepad.exe Read Me.txt"#
        let other = try XCTUnwrap(run.fexCommand(line, in: x64, hello: hello)).validated()
        XCTAssertEqual(FEXCommandTarget(other, hello: hello), .guestEXE)
        XCTAssertEqual(other.windowsPath, #"C:\Tools\notepad.exe"#)
        XCTAssertEqual(other.arguments, ["Read", "Me.txt"])
    }

    func testMSIAndNonEXECommandsNeverReceiveAnEnabledEXELog() throws {
        let x64 = prefix()
        let runner = mode(["fex.darwin.v1", "fex.display.v1", "fex.launch-policy.v1", "fex.msi.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        target.logging = true
        target.channels = "+file"
        target.logFile = chosen
        for command in [#""/example/Installer File.MSI" /quiet"#, #"C:\App.msi"#, #"C:\file.txt Game.exe"#,
                        #"Z:\invalid.exe"#, "relative.exe", "https://example.invalid/app.exe", "/example/file.zip"] {
            let program = try Program.command(command, in: x64, onRunner: true)
            XCTAssertFalse(runner.allowsCommandLog(for: program, in: x64.metadata, onRunner: true), command)
            XCTAssertNil(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback), command)
        }
        XCTAssertFalse(runner.allowsCommandLog(for: nil, in: x64.metadata, onRunner: true))
        var probe = try Program.command(#"C:\Probe.exe"#, in: x64, onRunner: true)
        probe.runnerKey = "d3d11"
        XCTAssertFalse(runner.allowsCommandLog(for: probe, in: x64.metadata, onRunner: true))
    }

    func testOldUnconfirmedAndOtherRunnersStayOffAndLocalWineKeepsShellLogging() throws {
        let x64 = prefix()
        let exe = try Program.command(#"C:\Game.exe"#, in: x64, onRunner: true)
        for runner in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([.shaderOverlay]),
                       mode(["fex.darwin.v1", "fex.launch-policy.v10"]), mode(["fex.launch-policy.v1"])] {
            XCTAssertFalse(runner.allowsCommandLog(for: exe, in: x64.metadata, onRunner: true))
        }
        let fex = mode(["fex.darwin.v1", "fex.launch-policy.v1"])
        XCTAssertFalse(fex.allowsCommandLog(for: exe, in: prefix(target: "wrong").metadata, onRunner: true))
        let vm = prefix(runtime: "vm", target: "Windows")
        XCTAssertFalse(RunnerSettings.standard.allowsCommandLog(for: exe, in: vm.metadata, onRunner: true))
        let wine = prefix(runtime: "wine", target: nil)
        XCTAssertTrue(RunnerSettings.standard.allowsCommandLog(for: nil, in: wine.metadata, onRunner: false))
        var target = RunCommandTarget(prefixID: wine.id)
        target.logging = true
        target.channels = "+pid"
        for command in ["notepad", #"C:\Installer.msi"#, #"C:\Notes.txt"#] {
            let program = try Program.command(command, in: wine)
            let log = try XCTUnwrap(target.commandLog(for: program, in: wine, runner: .standard, onRunner: false, defaultFile: fallback))
            XCTAssertEqual(log.file, fallback)
            XCTAssertEqual(log.extraChannels, "+pid")
        }
    }

    func testParsedTargetControlsEnvironmentAndLoggingTogether() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.msi.v1"])
        let runner = RunnerSettings(fexHello: hello)
        var target = RunCommandTarget(prefixID: x64.id)
        target.variables = [.init(name: "AppFlag", value: "two words")]
        target.logging = true
        target.logFile = chosen
        let installer = #""/example/Setup File.MSI" /QUIET"#
        let msi = try XCTUnwrap(target.fexCommand(installer, in: x64, hello: hello))
        XCTAssertFalse(msi.allowsOptions)
        XCTAssertTrue(msi.program.environment.isEmpty)
        XCTAssertEqual(msi.program.arguments, ["/QUIET"])
        XCTAssertNil(target.commandLog(for: msi.program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
        for line in [#""C:\Program Files\Tool.exe" "read me.msi""#, #""/example/Mac Tool.EXE" "read me.msi""#] {
            let exe = try XCTUnwrap(target.fexCommand(line, in: x64, hello: hello))
            XCTAssertTrue(exe.allowsOptions)
            XCTAssertTrue(exe.program.isCommand)
            XCTAssertEqual(exe.program.arguments, ["read me.msi"])
            XCTAssertEqual(exe.program.environment, target.variables)
            XCTAssertEqual(target.commandLog(for: exe.program, in: x64, runner: runner, onRunner: true, defaultFile: fallback)?.file, chosen)
        }
        for line in ["", "notepad", #"C:\a.txt"#, #"C:\Setup.msi"#, #""C:\broken.exe"#, installer + " /qn",
                     "https://example.invalid/a.exe", "relative.exe", "/example/setup.msi /bad"] {
            XCTAssertNil(target.fexCommand(line, in: x64, hello: hello), line)
        }
    }

    func testInvalidFEXOptionsRemainEditableButCannotBeRunOrSaved() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.msi.v1", "fex.file-memory-options.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        for (name, value) in [("WINEDEBUG", "invalid;private"), ("AppFlag", String(repeating: "x", count: 4097)),
                              ("WINE_DISABLE_SFN", "2")] {
            target.variables = [.init(name: name, value: value)]
            for exe in [#"C:\Game.exe"#, "/example/game.exe"] {
                let invalid = try XCTUnwrap(target.fexCommand(exe, in: x64, hello: hello))
                XCTAssertTrue(invalid.allowsOptions)
                XCTAssertNotNil(invalid.problem)
                XCTAssertThrowsError(try invalid.validated()) {
                    XCTAssertFalse($0.localizedDescription.contains("private"))
                }
            }
            let installer = try XCTUnwrap(target.fexCommand("/example/setup.msi /quiet", in: x64, hello: hello))
            XCTAssertFalse(installer.allowsOptions)
            XCTAssertTrue(try installer.validated().environment.isEmpty)
        }
    }

    func testFEXCommandValidatesWinningValuesWithoutChangingTheSavedRows() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.launch-policy.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        target.variables = [.init(name: "AppFlag", value: String(repeating: "x", count: 4097)),
                            .init(name: "WINEDEBUG", value: "invalid;shadowed"),
                            .init(name: "appflag", value: "ok"), .init(name: "WINEDEBUG", value: "+pid")]
        let saved = try XCTUnwrap(target.fexCommand(#"C:\Game.exe"#, in: x64, hello: hello))
        XCTAssertNil(saved.problem)
        XCTAssertEqual(try saved.validated().environment, target.variables)
        target.variables.reverse()
        let invalid = try XCTUnwrap(target.fexCommand(#"C:\Game.exe"#, in: x64, hello: hello))
        XCTAssertThrowsError(try invalid.validated())
    }

    func testPastedExistingMSIWithSpacesUsesTheParsedPathNotTheFirstWord() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()) Setup.msi")
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.msi.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        target.variables = [.init(name: "AppFlag", value: "private")]
        let candidate = try XCTUnwrap(target.fexCommand(file.path, in: x64, hello: hello))
        XCTAssertEqual(candidate.program.windowsPath, file.path)
        XCTAssertTrue(candidate.program.arguments.isEmpty)
        XCTAssertTrue(candidate.program.environment.isEmpty)
        XCTAssertFalse(candidate.allowsOptions)
    }

    func testPickingAnotherTargetDoesNotTransferInstallerSwitchesInEitherDirection() throws {
        let x64 = prefix()
        let exe = try Program.command(#"C:\one.exe --flag "two words" """#, in: x64, onRunner: true)
        let msi = try Program.command("/example/old.msi /quiet", in: x64, onRunner: true)
        let next = #"C:\Program Files\新.exe"#
        let package = "/example/Other Package.MSI"
        for (current, path, expected) in [(exe, next, exe.arguments), (exe, package, []), (msi, next, []), (msi, package, [])] {
            let text = RunCommandTarget.pickedLine(path, replacing: current, fex: true)
            let result = try Program.command(text, in: x64, onRunner: true)
            XCTAssertEqual(result.windowsPath, path)
            XCTAssertEqual(result.arguments, expected)
        }
        XCTAssertEqual(RunCommandTarget.pickedLine(next, replacing: msi, fex: false), ProgramScanner.quotedArgument(next) + " /quiet")
    }

    func testFEXSubmissionRejectsPrivateFilesAndMultilineCommands() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.msi.v1"])
        let run = RunCommandTarget(prefixID: x64.id)
        for file in ["Tool.exe", "Setup.msi"] {
            let path = "/example/Library/Application Support/FineWine-FEX-Darwin/unowned/\(file)"
            let candidate = try XCTUnwrap(run.fexCommand(ProgramScanner.quotedArgument(path), in: x64, hello: hello))
            XCTAssertThrowsError(try candidate.validated())
        }
        for line in ["\nC:\\Tool.exe", "C:\\Tool.exe\r\n", "C:\\Tool.exe --arg\u{2028}"] {
            XCTAssertNil(run.fexCommand(line, in: x64, hello: hello))
        }
    }

    func testNamingKeepsTheValidatedCommandButRechecksALocalAlias() throws {
        let x64 = prefix()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.launch-policy.v1"])
        var run = RunCommandTarget(prefixID: x64.id)
        run.variables = [.init(name: "AppFlag", value: "guest")]
        run.logging = true
        run.channels = "+tid"
        run.logFile = chosen
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let state = folder.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin/Tool.exe")
        let file = folder.appendingPathComponent("My Tool.exe")
        try fm.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try Data().write(to: file)
        try Data().write(to: state)
        let line = ProgramScanner.quotedArgument(file.path) + #" "" --result"#
        let candidate = try XCTUnwrap(run.fexCommand(line, in: x64, hello: hello))
        var expected = try candidate.validated()
        XCTAssertTrue(expected.isCommand)
        XCTAssertEqual(expected.environment, run.variables)
        XCTAssertEqual(expected.arguments, ["", "--result"])
        expected.name = "Renamed"
        XCTAssertEqual(try candidate.validated(as: "  Renamed  "), expected)
        for name in [" ", ".", "..", "a/b", #"a\b"#, "a\nb"] { XCTAssertThrowsError(try candidate.validated(as: name)) }
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: state)
        XCTAssertThrowsError(try candidate.validated(as: "Renamed"))
    }

    func testCommandNeedsCurrentFEXTargetAndIndependentReceipts() throws {
        let x64 = prefix()
        let exe = #"C:\windows\system32\notepad.exe"#
        let msi = "/example/setup.msi"
        var target = RunCommandTarget(prefixID: x64.id)
        target.variables = [.init(name: "AppFlag", value: "private")]
        var hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.msi.v1"])
        XCTAssertNil(target.fexCommand(exe, in: x64, hello: nil))
        XCTAssertNotNil(target.fexCommand(msi, in: x64, hello: hello))
        let legacy = try XCTUnwrap(target.fexCommand(exe, in: x64, hello: hello))
        XCTAssertFalse(legacy.allowsOptions)
        XCTAssertTrue(legacy.program.environment.isEmpty)
        hello.features = ["fex.darwin.v1", "fex.launch-policy.v1"]
        XCTAssertNil(target.fexCommand(msi, in: x64, hello: hello))
        XCTAssertEqual(target.fexCommand(exe, in: x64, hello: hello)?.program.environment, target.variables)
        for other in [prefix(target: nil), prefix(target: "wrong"), prefix(runtime: "vm"), prefix(runtime: "wine", target: nil)] {
            let selected = RunCommandTarget(prefixID: other.id)
            XCTAssertNil(selected.fexCommand(exe, in: other, hello: hello))
        }
    }

    func testSwitchingPrefixDiscardsOptInFileAndChannelsEvenWhenSwitchingBack() throws {
        let a = prefix(), b = prefix(), wine = prefix(runtime: "wine", target: nil)
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.launch-policy.v1"])
        let runner = RunnerSettings(fexHello: hello)
        let exe = try Program.command(#"C:\Game.exe"#, in: a, onRunner: true)
        var target = RunCommandTarget(prefixID: a.id)
        for next in [b, wine, a] {
            let variable = EnvironmentVariable(name: "AppFlag", value: "private")
            target.variables = [variable]
            target.logging = true
            target.logFile = chosen
            target.channels = "+loaddll"
            target.select(target.prefixID)
            XCTAssertEqual(target.variables, [variable])
            XCTAssertEqual(target.logFile, chosen)
            XCTAssertNil(target.fexCommand(exe.windowsPath, in: next, hello: hello))
            XCTAssertNil(target.commandLog(for: exe, in: next, runner: runner, onRunner: true, defaultFile: fallback))
            target.select(next.id)
            XCTAssertTrue(target.variables.isEmpty)
            if next.isFEXMetadataPrefix {
                XCTAssertEqual(target.fexCommand(exe.windowsPath, in: next, hello: hello)?.program.environment, [])
            }
            XCTAssertFalse(target.logging)
            XCTAssertNil(target.logFile)
            XCTAssertEqual(target.channels, "")
        }
        target.logging = true
        let log = try XCTUnwrap(target.commandLog(for: exe, in: a, runner: runner, onRunner: true, defaultFile: fallback))
        XCTAssertEqual(log.file, fallback)
        XCTAssertEqual(log.extraChannels, "")
    }
}
