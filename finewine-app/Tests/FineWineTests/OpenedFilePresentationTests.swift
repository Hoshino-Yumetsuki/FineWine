import FineWineCore
import XCTest
@testable import FineWine

final class OpenedFilePresentationTests: XCTestCase {
    func testGlobalSearchIncludesTheActualFinderPolicyChoices() {
        for policy in OpenedFilePolicy.allCases {
            XCTAssertTrue(SettingsCategory.general.matches(policy.displayName))
        }
    }

    func testFinderRevalidatesTheActualPrefixNotItsDisplayName() {
        var metadata = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = "x64"
        let original = Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/original"))
        var renamed = original
        renamed.metadata.name = "Renamed"
        XCTAssertTrue(OpenedFilePresenter.sameTarget(original, renamed))
        var replaced = original
        replaced.metadata.id = UUID()
        XCTAssertFalse(OpenedFilePresenter.sameTarget(original, replaced))
        var moved = original
        moved.directory = URL(fileURLWithPath: "/example/moved")
        XCTAssertFalse(OpenedFilePresenter.sameTarget(original, moved))
        var switched = original
        switched.metadata.runtimeID = "local-wine"
        XCTAssertFalse(OpenedFilePresenter.sameTarget(original, switched))
        switched = original
        switched.metadata.runnerTarget = nil
        XCTAssertFalse(OpenedFilePresenter.sameTarget(original, switched))
    }

    func testPrivateStateNeverBecomesAnExternalInstallerOnFailedRevalidation() {
        let root = URL(fileURLWithPath: "/example/Library/Application Support/FineWine-FEX-Darwin")
        let metadata = PrefixMetadata(name: "Game", runtimeID: "wine")
        let prefix = Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/Wine"))
        let file = root.appendingPathComponent("unowned/home/prefix/drive_c/App.exe")
        XCTAssertNil(OpenedFilePresenter.launchChoice(for: file, in: prefix, runtimes: []))
        let installer = root.deletingLastPathComponent().appendingPathComponent("Setup.exe")
        XCTAssertEqual(OpenedFilePresenter.launchChoice(for: installer, in: prefix, runtimes: []), .external)
    }

    func testProgramEditorOnlyStoresGuestPathsForInstalledPrograms() {
        let file = URL(fileURLWithPath: "/example/Guest/drive_c/示例/Test App.exe")
        let installed = Program(name: "Tool", windowsPath: #"C:\示例\Test App.exe"#)
        for installedOnly in [true, false] {
            XCTAssertEqual(OpenedFilePresenter.editorPath(for: file, choice: .installed(installed), installedOnly: installedOnly),
                           installed.windowsPath)
            XCTAssertNil(OpenedFilePresenter.editorPath(for: file, choice: nil, installedOnly: installedOnly))
        }
        let external = URL(fileURLWithPath: "/example/Setup.exe")
        XCTAssertNil(OpenedFilePresenter.editorPath(for: external, choice: .external, installedOnly: true))
        XCTAssertEqual(OpenedFilePresenter.editorPath(for: external, choice: .external, installedOnly: false), external.path)
    }

    func testOnlyDedicatedFEXProgramsCanChooseHostArtwork() {
        var prefix = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        var program = Program(name: "App", windowsPath: #"C:\Apps\Game.exe"#)
        XCTAssertTrue(ProgramIconEditor.canImport(program, in: prefix, runner: .fex))
        XCTAssertTrue(ProgramIconEditor.canImport(program, in: prefix, runner: .fexDisplay([])))
        XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .unconfirmedFEX))
        XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .standard))
        program.runnerKey = "probe"
        XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .fex))
        program.runnerKey = nil
        program.isCommand = true
        XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .fex))
        program.isCommand = false
        prefix.runnerTarget = "other"
        XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .fex))
        prefix.runnerTarget = "x64"
        for path in ["/tmp/picture.exe", #"C:\..\Game.exe"#, #"Z:\User\Game.exe"#, #"C:\Game.msi"#] {
            program.windowsPath = path
            XCTAssertFalse(ProgramIconEditor.canImport(program, in: prefix, runner: .fex), path)
        }
    }

    func testIconResetAndExecutableChangeForgetOnlyTheOriginalToken() {
        let token = "fex-icon:" + String(repeating: "a", count: 64) + ".png"
        let original = Program(name: "A", windowsPath: #"C:\Apps\A.exe"#, iconPath: token)
        var draft = original
        draft.name = "Renamed"
        XCTAssertEqual(ProgramIconEditor.edited(draft, original: original).iconPath, token)
        draft.windowsPath = #"C:\Apps\B.exe"#
        XCTAssertNil(ProgramIconEditor.edited(draft, original: original).iconPath)
        draft.iconPath = "fex-icon:" + String(repeating: "b", count: 64) + ".png"
        XCTAssertEqual(ProgramIconEditor.edited(draft, original: original).iconPath, draft.iconPath)
        draft.iconPath = nil
        XCTAssertNil(ProgramIconEditor.edited(draft, original: original).iconPath)
    }
}
