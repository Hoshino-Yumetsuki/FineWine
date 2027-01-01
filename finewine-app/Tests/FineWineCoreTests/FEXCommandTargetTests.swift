// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class FEXCommandTargetTests: XCTestCase {
    private let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.msi.v1"])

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
        for argument in ["bad\0value", "bad\nvalue", String(repeating: "x", count: 32767)] {
            XCTAssertNil(FEXCommandTarget(command(#"C:\tool.exe"#, [argument]), hello: hello))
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
}
