// SPDX-License-Identifier: LGPL-2.1-or-later
import FineWineCore
import XCTest
@testable import FineWine

final class ProgramEditTargetTests: XCTestCase {
    private let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                    features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.file-memory-options.v1", "fex.msi.v1"])

    private func target(key: String? = nil, command: Bool = false, wine: Bool = false) -> ProgramEditTarget {
        var metadata = PrefixMetadata(name: "Guest", runtimeID: wine ? "wine" : RuntimeStore.fexRunnerID)
        metadata.runnerTarget = wine ? nil : "x64"
        var program = Program(name: "Tool", windowsPath: #"C:\工具\Example.exe"#, arguments: ["one", "two words"],
                              workingDirectory: #"C:\工具"#, shortcutPath: "/example/Tool.app", iconPath: "token", runnerKey: key)
        program.isCommand = command
        metadata.programs = [program]
        return ProgramEditTarget(prefix: Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/Guest")),
                                 original: program, revision: 3)
    }

    func testNoStaleEditorCommitOrRevealAfterModalOrRestore() {
        let edit = target()
        var current = edit.prefix
        current.metadata.name = "New prefix name"
        current.metadata.settings.metalHUD.toggle()
        XCTAssertEqual(edit.current(current, revision: 3, busy: false), current)
        XCTAssertNil(edit.current(current, revision: 4, busy: false))
        XCTAssertNil(edit.current(current, revision: 3, busy: true))
        XCTAssertNil(edit.current(nil, revision: 3, busy: false))
        current.metadata.programs[0].name = "Changed by another editor"
        XCTAssertNil(edit.current(current, revision: 3, busy: false))
        current.metadata.programs = [edit.original, edit.original]
        XCTAssertNil(edit.current(current, revision: 3, busy: false))
        current.metadata.programs = [edit.original]
        current.metadata.runnerTarget = "other"
        XCTAssertNil(edit.current(current, revision: 3, busy: false))
        current = edit.prefix
        current.directory = URL(fileURLWithPath: "/moved")
        XCTAssertNil(edit.current(current, revision: 3, busy: false))
    }

    func testInstalledPickerFollowsDefaultFolderButPreservesCustomFolderAndUserSettings() throws {
        let edit = target()
        var input = edit.original
        ProgramEditTarget.replaceExecutable(#"C:\游戏 路径\New.exe"#, in: &input)
        XCTAssertEqual(input.workingDirectory, #"C:\游戏 路径"#)
        input.environment = [.init(name: "APP_SETTING", value: "enabled")]
        let saved = try edit.validated(input, arguments: #"--test "two words" """#, in: edit.prefix, hello: hello)
        XCTAssertEqual(saved.id, edit.original.id)
        XCTAssertEqual(saved.environment, input.environment)
        XCTAssertEqual(saved.shortcutPath, edit.original.shortcutPath)
        XCTAssertEqual(saved.arguments, ["--test", "two words", ""])
        XCTAssertNil(saved.iconPath)
        input.workingDirectory = #"C:\Work"#
        ProgramEditTarget.replaceExecutable(#"C:\More\Next.exe"#, in: &input)
        XCTAssertEqual(input.workingDirectory, #"C:\Work"#)
        var current = edit.prefix
        current.metadata.programs.append(Program(name: "Already added", windowsPath: #"C:\MORE\next.EXE"#))
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: current, hello: hello))
    }

    func testExplicitGameLinkUsesTheSameEditorAndPreservesTheLaunchCommand() throws {
        let supported = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                    features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.unreal-settings.v1", "fex.unreal-launcher.v1"])
        XCTAssertFalse(target().canLinkGame(hello: hello))
        XCTAssertFalse(target(command: true).canLinkGame(hello: supported))
        XCTAssertFalse(target(key: "probe").canLinkGame(hello: supported))
        for wine in [false, true] {
            let edit = target(wine: wine), receipt = wine ? nil : supported
            XCTAssertTrue(edit.canLinkGame(hello: receipt))
            var entry = edit.original
            entry.unrealGamePath = #"C:\工具\Installed\Project\Binaries\Win64\Project-Win64-Shipping.exe"#
            let saved = try edit.validated(entry, arguments: #"one "two words""#, in: edit.prefix, hello: receipt)
            XCTAssertEqual(saved.unrealGamePath, entry.unrealGamePath)
            XCTAssertEqual(saved.windowsPath, edit.original.windowsPath)
            XCTAssertEqual(saved.arguments, edit.original.arguments)
            entry.unrealGamePath = #"C:\工具\Other.exe"#
            XCTAssertThrowsError(try edit.validated(entry, arguments: "", in: edit.prefix, hello: receipt))
        }
    }

    func testInvalidArgumentsEnvironmentAndMissingReceiptAreRefused() {
        let edit = target()
        var input = edit.original
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: nil))
        for args in ["\"unclosed", "a\nb", String(repeating: "🙂", count: 16384)] {
            XCTAssertThrowsError(try edit.validated(input, arguments: args, in: edit.prefix, hello: hello))
        }
        for (name, value) in [("WINE_DISABLE_SFN", "2"), ("wine_disable_sfn", "1"), ("WINEDEBUG", "bad value"),
                              ("WINEPREFIX", "other"), ("WINE_CPU_TOPOLOGY", "not a number"), ("LANG", "invalid language"),
                              ("APP_SETTING", String(repeating: "x", count: 4097)), ("APP_SETTING", "bad\nline")] {
            input.environment = [.init(name: name, value: value)]
            XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello), name)
        }
    }

    func testHiddenLegacyVariablesAreKeptButCannotBeChangedWhenEditingAnInstalledProgram() throws {
        let initial = target()
        var original = initial.original, prefix = initial.prefix
        original.environment = [.init(name: "WINEPREFIX", value: "legacy")]
        prefix.metadata.programs = [original]
        let edit = ProgramEditTarget(prefix: prefix, original: original, revision: 0)
        var input = original
        input.environment.append(.init(name: "CUSTOM_FLAG", value: "yes"))
        XCTAssertEqual(try edit.validated(input, arguments: "", in: prefix, hello: hello).environment, input.environment)
        input.environment[0].value = "new"
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: prefix, hello: hello))
    }

    func testKeyedEntryIsNameOnlyAndDoesNotLoseDefaults() throws {
        let edit = target(key: "sample-key")
        var input = edit.original
        input.name = "Renamed"
        XCTAssertEqual(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello), input)
        input.windowsPath = #"C:\Other.exe"#
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello))
        input.runnerKey = nil
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello))
    }

    func testFEXCommandsRevalidateMSIAndDoNotKeepHiddenHostOptions() throws {
        let edit = target(command: true)
        var input = edit.original
        input.windowsPath = "/example/Setup.msi"
        input.environment = [.init(name: "FLAG", value: "1")]
        let checked = try edit.validated(input, arguments: "/quiet", in: edit.prefix, hello: hello)
        XCTAssertTrue(checked.environment.isEmpty)
        XCTAssertTrue(checked.workingDirectory.isEmpty)
        XCTAssertThrowsError(try edit.validated(input, arguments: "/bad", in: edit.prefix, hello: hello))
        input.windowsPath = #"Z:\host.exe"#
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello))
        input.windowsPath = "/example/Library/Application Support/FineWine-FEX-Darwin/unowned/home/prefix/drive_c/Tool.exe"
        XCTAssertThrowsError(try edit.validated(input, arguments: "", in: edit.prefix, hello: hello))
    }

    func testSavedCommandEditsOneLineWithoutLosingIdentityOrAppendingOldArguments() throws {
        let edit = target(command: true)
        XCTAssertTrue(edit.editsCommandLine)
        let opened = edit.launchInput(edit.original, text: edit.launchText)
        XCTAssertEqual(try edit.validated(opened.program, arguments: opened.arguments, in: edit.prefix, hello: hello), edit.original)

        var run = RunCommandTarget(prefixID: edit.prefix.id)
        run.variables = [.init(name: "GameFlag", value: "per-command")]
        var input = edit.original
        input.name = "Renamed"
        input.environment = run.variables
        for line in [#""C:\Program Files\新工具.exe" --result "" "a b" "C:\ends with\\" "a\"b""#,
                     #""/example/Local Tool.exe" --prefix "data.msi""#, #""/example/Setup File.msi" /quiet"#] {
            let immediate = try XCTUnwrap(run.fexCommand(line, in: edit.prefix, hello: hello)).validated()
            let fields = edit.launchInput(input, text: line)
            let saved = try edit.validated(fields.program, arguments: fields.arguments, in: edit.prefix, hello: hello)
            XCTAssertEqual(saved.windowsPath, immediate.windowsPath)
            XCTAssertEqual(saved.arguments, immediate.arguments)
            XCTAssertEqual(saved.environment, immediate.environment)
            XCTAssertEqual(saved.workingDirectory, saved.windowsPath.hasPrefix("/") ? "" : input.workingDirectory)
            XCTAssertTrue(saved.isCommand)
            XCTAssertEqual(saved.name, input.name)
            XCTAssertEqual(saved.id, edit.id)
            XCTAssertEqual(saved.shortcutPath, edit.original.shortcutPath)
            XCTAssertNil(saved.iconPath)
            let reopened = ProgramEditTarget(prefix: edit.prefix, original: saved, revision: edit.revision)
            let roundTrip = reopened.launchInput(saved, text: reopened.launchText)
            XCTAssertEqual(roundTrip.program, saved)
        }
    }

    func testSwitchFromEXEToNotepadDocumentClearsOldArgumentsAndWorkingDirectoryOnly() throws {
        let edit = target(command: true)
        var receipt = hello
        receipt.features += ["fex.display.v1", "fex.command-open.v1"]
        var input = edit.original
        input.environment = [.init(name: "AppFlag", value: "keep")]
        let path = #"C:\设置 文件\游戏 & 工具.InI"#
        let literal = ProgramScanner.quotedArgument(path)
        for line in [literal, "notepad " + literal, "Notepad.EXE " + literal] {
            let fields = edit.launchInput(input, text: line)
            XCTAssertEqual(fields.arguments, "")
            XCTAssertTrue(fields.program.workingDirectory.isEmpty)
            let saved = try edit.validated(fields.program, arguments: fields.arguments, in: edit.prefix, hello: receipt)
            XCTAssertEqual(FEXCommandTarget(saved, hello: receipt), .guestDocument)
            XCTAssertEqual(saved.windowsPath, path)
            XCTAssertEqual(saved.id, input.id)
            XCTAssertEqual(saved.name, input.name)
            XCTAssertEqual(saved.shortcutPath, input.shortcutPath)
            XCTAssertEqual(saved.environment, input.environment)
            XCTAssertTrue(saved.arguments.isEmpty && saved.workingDirectory.isEmpty)
            let reopened = ProgramEditTarget(prefix: edit.prefix, original: saved, revision: edit.revision)
            XCTAssertEqual(reopened.launchText, literal)
            XCTAssertEqual(reopened.launchInput(saved, text: reopened.launchText).program, saved)
            XCTAssertThrowsError(try edit.validated(fields.program, arguments: "", in: edit.prefix, hello: hello))
            XCTAssertThrowsError(try edit.validated(fields.program, arguments: "/p", in: edit.prefix, hello: receipt))
            var shared = edit.prefix
            shared.metadata.settings.keepsFEXDownloadsPrivate = false
            XCTAssertThrowsError(try edit.validated(fields.program, arguments: "", in: shared, hello: receipt))
            var withCWD = fields.program
            withCWD.workingDirectory = #"C:\custom"#
            XCTAssertThrowsError(try edit.validated(withCWD, arguments: "", in: edit.prefix, hello: receipt))
        }
        input.workingDirectory = #"C:\custom"#
        ProgramEditTarget.replaceExecutable(path, in: &input)
        XCTAssertTrue(input.workingDirectory.isEmpty)
        for line in ["notepad.exe", "taskmgr", #"notepad C:\x.txt /p"#, #"notepad C:\x.txt C:\y.ini"#,
                     #"notepad Z:\notes.txt"#, #"notepad C:\x.exe"#, #"notepad C:\x.reg"#, #"start C:\notes.txt"#] {
            let fields = edit.launchInput(edit.original, text: line)
            XCTAssertThrowsError(try edit.validated(fields.program, arguments: fields.arguments, in: edit.prefix, hello: receipt), line)
        }
    }

    func testMalformedCommandLineCannotFallBackToOriginalOrChangeEntryKind() {
        let edit = target(command: true)
        for text in ["", #""" C:\Good.exe"#, #"C:\good.exe "unterminated"#, "notepad", "relative.exe", #"C:\folder\..\tool.exe"#,
                     #"C:\Notes.txt Tool.exe"#, "https://example.invalid/a.exe", #"C:\Setup.msi"#, "/tmp/setup.msi /quiet /qn",
                     "C:\\tool.exe\n", "C:\\tool.exe bad\u{2029}arg", #""/example/Library/Application Support/FineWine-FEX-Darwin/a.exe""#] {
            let fields = edit.launchInput(edit.original, text: text)
            XCTAssertThrowsError(try edit.validated(fields.program, arguments: fields.arguments, in: edit.prefix, hello: hello), text)
        }
        for other in [target(), target(key: "probe"), target(command: true, wine: true)] {
            XCTAssertFalse(other.editsCommandLine)
            let input = other.launchInput(other.original, text: "--test")
            XCTAssertEqual(input.program, other.original)
            XCTAssertEqual(input.arguments, "--test")
        }
        for item in [edit, target(), target(key: "probe")] {
            var input = item.original
            input.isCommand.toggle()
            XCTAssertThrowsError(try item.validated(input, arguments: "", in: item.prefix, hello: hello))
        }
    }

    func testPastedLocalFileWithSpacesUsesTheSameTargetInRunAndEdit() throws {
        let edit = target(command: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).exe Other Tool.exe")
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let run = RunCommandTarget(prefixID: edit.prefix.id)
        let immediate = try XCTUnwrap(run.fexCommand(file.path, in: edit.prefix, hello: hello)).validated()
        let fields = edit.launchInput(edit.original, text: file.path)
        let saved = try edit.validated(fields.program, arguments: fields.arguments, in: edit.prefix, hello: hello)
        XCTAssertEqual(saved.windowsPath, file.path)
        XCTAssertEqual(saved.windowsPath, immediate.windowsPath)
        XCTAssertTrue(saved.arguments.isEmpty)
        XCTAssertTrue(saved.workingDirectory.isEmpty)

        // The opposite case: a picked EXE and its two arguments happen to
        // spell the name of that existing file. They must stay separate.
        let path = String(file.path.dropLast(" Other Tool.exe".count))
        var selected = saved
        selected.windowsPath = path
        selected.arguments = ["Other", "Tool.exe"]
        let reopened = ProgramEditTarget(prefix: edit.prefix, original: selected, revision: edit.revision)
        let picked = RunCommandTarget.pickedLine(path, replacing: selected, fex: true)
        XCTAssertEqual(reopened.launchText, picked)
        XCTAssertEqual(reopened.launchInput(selected, text: picked).program, selected)
    }

    func testLocalWineKeepsItsDriveMappingsAndLegacyArgumentHandling() throws {
        let edit = target(wine: true)
        var input = edit.original
        input.windowsPath = #"Z:\Applications\Tool.exe"#
        let text = "--one \"unclosed"
        let checked = try edit.validated(input, arguments: text, in: edit.prefix, hello: nil)
        XCTAssertEqual(checked.windowsPath, input.windowsPath)
        XCTAssertEqual(checked.arguments, ProgramScanner.splitArguments(text))
    }
}
