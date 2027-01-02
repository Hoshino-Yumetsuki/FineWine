import XCTest
@testable import FineWineCore

final class FEXProgramDraftTests: XCTestCase {
    private var metadata: PrefixMetadata {
        var metadata = PrefixMetadata(name: "Guest", runtimeID: "fex-darwin-x64")
        metadata.runnerTarget = "x64"
        return metadata
    }

    private func draft(_ executable: String = #"C:\Tools\Example.exe"#) -> FEXProgramDraft {
        var draft = FEXProgramDraft()
        draft.executable = executable
        return draft
    }

    func testOnlyFEXWithTheX64TargetQualifies() {
        XCTAssertTrue(FEXProgramDraft.supports(metadata))
        for (id, target) in [(nil, nil), ("finewine-arm", "x64"), ("other-runner", "x64"),
                             ("fex-darwin-x64", nil), ("fex-darwin-x64", "Windows 11")] as [(String?, String?)] {
            var other = metadata
            other.runtimeID = id
            other.runnerTarget = target
            XCTAssertFalse(FEXProgramDraft.supports(other))
            XCTAssertEqual(draft().program(in: other), .failure(.unsupportedPrefix))
        }
    }

    func testPastedGuestPathSuppliesNameAndWorkingDirectory() throws {
        var form = draft(#""c:\Program Files\春夏 秋冬\示例.v2.EXE""#)
        let program = try form.program(in: metadata).get()
        XCTAssertEqual(program.windowsPath, #"C:\Program Files\春夏 秋冬\示例.v2.EXE"#)
        XCTAssertEqual(program.name, "示例.v2")
        XCTAssertEqual(program.workingDirectory, #"C:\Program Files\春夏 秋冬"#)
        XCTAssertEqual(form.suggestedName, program.name)
        XCTAssertEqual(form.suggestedDirectory, program.workingDirectory)
        form.executable = #"C:\New.exe"#
        let moved = try form.program(in: metadata).get()
        XCTAssertEqual(moved.name, "New")
        XCTAssertEqual(moved.workingDirectory, #"C:\"#)
    }

    func testRejectsHostPathsTraversalOtherDrivesAndCommandLines() {
        for path in ["", "relative.exe", "C:file.exe", "/tmp/file.exe", "file:///tmp/file.exe", "C:/a.exe",
                     #"\\host\share\a.exe"#, #"\\?\C:\a.exe"#, #"Z:\a.exe"#, #"C:\..\a.exe"#, #"C:\.\a.exe"#,
                     #"C:\.. \a.exe"#, #"C:\a\\b.exe"#, #"C:\a/b.exe"#, #"C:\a.exe\"#, #"C:\.exe"#,
                     #"C:\a.msi"#, #"C:\a.exe --flag"#, #""C:\a.exe" --arg "b.exe""#, #"C:\a.exe:stream.exe"#,
                     #"C:\*.exe"#, #"C:\a?.exe"#, #"C:\a|b.exe"#, #"C:\<a>.exe"#,
                     "C:\\a\0b.exe", "C:\\a\nb.exe", "C:\\a.exe\r"] {
            XCTAssertEqual(draft(path).program(in: metadata), .failure(.executable), path.debugDescription)
        }
    }

    func testValidatesCustomNameAndDirectoryIndependently() throws {
        var form = draft()
        for name in ["   ", ".", "..", "a/b", #"a\b"#, "a\nb", "a\0b"] {
            form.name = name
            XCTAssertEqual(form.program(in: metadata), .failure(.name), name.debugDescription)
        }
        form.name = "  测试 工具  "
        for cwd in [" ", ".", "/tmp", "C:", #"D:\Tools"#, #"\\host\share"#, #"C:\..\bin"#,
                    #"C:\Tools\*"#, #"C:\tools\example.exe"#, "C:\\dir\t", #"C:\"# + String(repeating: "a", count: 32_764)] {
            form.workingDirectory = cwd
            XCTAssertEqual(form.program(in: metadata), .failure(.workingDirectory), cwd.debugDescription)
        }
        form.workingDirectory = #"c:\工作 目录\"#
        let program = try form.program(in: metadata).get()
        XCTAssertEqual(program.name, "测试 工具")
        XCTAssertEqual(program.workingDirectory, #"C:\工作 目录"#)
    }

    func testPathCollisionNeverReplacesAKeyedOrCustomProgram() throws {
        var prefix = metadata
        let form = draft()
        for key in ["preset", nil] as [String?] {
            let existing = Program(name: "Existing", windowsPath: #"c:\TOOLS\Example.EXE"#, arguments: ["--option"], runnerKey: key)
            prefix.programs = [existing]
            XCTAssertEqual(form.program(in: prefix), .failure(.alreadyAdded(existing.name)))
        }
        prefix.programs = [try Program.command(form.executable, in: Prefix(metadata: prefix, directory: URL(fileURLWithPath: "/")),
                                               onRunner: true)]
        XCTAssertFalse(try form.program(in: prefix).get().isCommand, "saved commands are independent entries")
    }

    func testLegacyInstalledEntryAndSamePathCommandCannotTradeIdentities() throws {
        var prefix = metadata
        var form = draft()
        form.name = "Updated"
        let saved = try Program.command(form.executable, in: Prefix(metadata: prefix, directory: URL(fileURLWithPath: "/example")),
                                        onRunner: true)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        fields.removeValue(forKey: "isCommand")
        let legacy = try JSONDecoder().decode(Program.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertFalse(legacy.isCommand)
        prefix.programs = [saved]
        XCTAssertEqual(form.program(in: prefix, replacing: legacy), .failure(.unsupportedPrefix))
        prefix.programs = [legacy]
        XCTAssertEqual(form.program(in: prefix, replacing: saved), .failure(.unsupportedPrefix))
        XCTAssertFalse(try form.program(in: prefix, replacing: legacy).get().isCommand)
    }

    func testEditingValidatesAgainstOtherProgramsAndPreservesIdentity() throws {
        var prefix = metadata
        let original = Program(name: "Tool", windowsPath: #"C:\Tools\Example.exe"#, arguments: ["--option", ""],
                               environment: [.init(name: "GAME_FLAG", value: "1")], shortcutPath: "/shortcuts/tool.app",
                               iconPath: "custom.png")
        let other = Program(name: "Preset", windowsPath: #"C:\Other.exe"#, runnerKey: "preset")
        prefix.programs = [original, other]
        var form = draft()
        XCTAssertEqual(form.program(in: prefix, replacing: original), .failure(.name))
        form.name = "  新名称  "
        var expected = original
        expected.name = "新名称"
        expected.workingDirectory = #"C:\Tools"#
        XCTAssertEqual(try form.program(in: prefix, replacing: original).get(), expected)
        XCTAssertEqual(form.program(in: prefix, replacing: other), .failure(.unsupportedPrefix))
        form.executable = #"c:\OTHER.exe"#
        XCTAssertEqual(form.program(in: prefix, replacing: original), .failure(.alreadyAdded(other.name)))
        form.executable = #""c:\测试 工具\Run.exe""#
        form.workingDirectory = #"C:\..\Host"#
        XCTAssertEqual(form.program(in: prefix, replacing: original), .failure(.workingDirectory))
        form.workingDirectory = ""
        expected.windowsPath = #"C:\测试 工具\Run.exe"#
        expected.workingDirectory = #"C:\测试 工具"#
        XCTAssertEqual(try form.program(in: prefix, replacing: original).get(), expected)
        prefix.programs.removeFirst()
        XCTAssertEqual(form.program(in: prefix, replacing: original), .failure(.unsupportedPrefix))
    }

    func testAddingFromAStalePickerCannotReplaceSettingsOrRecreateAMissingListing() throws {
        let sandbox = Sandbox()
        let service = PrefixService(paths: sandbox.paths, volumes: FakeVolumes())
        var opened = try service.prefixes.create(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        opened.metadata.runnerTarget = RuntimeStore.fexTarget
        try service.prefixes.save(opened)
        let program = try draft().program(in: opened.metadata).get()

        var changed = opened
        changed.metadata.settings.metalHUD.toggle()
        changed.metadata.tagIDs = [UUID()]
        try service.prefixes.save(changed)
        XCTAssertThrowsError(try service.addProgram(program, to: opened))
        XCTAssertEqual(service.prefixes.load(directory: opened.directory)?.metadata, changed.metadata)
        let saved = try service.addProgram(program, to: changed)
        XCTAssertEqual(saved.metadata.programs, [program])
        XCTAssertEqual(saved.metadata.settings, changed.metadata.settings)

        let file = opened.directory.appendingPathComponent(PrefixStore.metadataName)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try service.addProgram(program, to: saved))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSaveReloadAndLaunchByPathThroughExistingRunner() throws {
        let sandbox = Sandbox()
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1"]}"#)
        fake.install(in: sandbox, id: RuntimeStore.fexRunnerID)
        let volumes = FakeVolumes()
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: nil, volumes: volumes)
        let recorder = RecordingRunner()
        let service = PrefixService(paths: sandbox.paths, runner: recorder, runtimes: store, volumes: volumes)
        let runtime = try XCTUnwrap(store.runtime(id: RuntimeStore.fexRunnerID))
        let prefix = try service.createPrefix(name: "Guest", runtime: runtime, runnerTarget: "x64")
        let preset = RunnerProgram(key: "preset", name: "Preset", path: #"C:\Tools\Preset.exe"#)
        let listed = try service.addRunnerPrograms([preset], to: prefix).prefix
        var form = draft(#"C:\Program Files\工具 & 示例\Test App.exe"#)
        form.workingDirectory = #"C:\示例 目录"#
        let program = try form.program(in: listed.metadata).get()
        try service.addProgram(program, to: listed)
        let saved = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
        XCTAssertEqual(saved.metadata.programs.count, 2)
        XCTAssertEqual(saved.metadata.programs.first?.runnerKey, preset.key)
        XCTAssertEqual(saved.program(id: program.id), program)
        XCTAssertNil(program.runnerKey)
        XCTAssertFalse(program.isCommand)
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.driveC.path))

        let status = LockedBox<Int32?>(nil)
        try service.launch(programID: program.id, in: saved, onExit: { status.set($0) })
        XCTAssertTrue(waitUntil { status.get() != nil })
        XCTAssertEqual(status.get(), 0)
        let call = try XCTUnwrap(fake.calls("launch").first)
        XCTAssertEqual(Array(call.dropLast()), ["launch", "--prefix", prefix.directory.path, "--target", "x64",
                                             "--path", form.executable, "--cwd", form.workingDirectory, "--wait", "tree", "--result"])
        XCTAssertTrue(fake.calls("run-file").isEmpty)
        XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
    }
}
