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
