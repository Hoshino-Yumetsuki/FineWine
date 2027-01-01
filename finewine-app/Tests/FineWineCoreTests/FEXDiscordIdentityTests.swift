// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

/// No Discord connection, catalog download, defaults, prefix directory or process enumeration.
final class FEXDiscordIdentityTests: XCTestCase {
    private let title = "My shortcut"
    private var prefix: PrefixMetadata {
        var prefix = PrefixMetadata(name: "Fixture", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        prefix.programs = [Program(name: title, windowsPath: #"C:\Folder With Spaces\TidalBird.EXE"#),
                           Program(name: "Other", windowsPath: #"C:\Apps\Other.exe"#)]
        return prefix
    }

    func testNonFEXDelegatesAndWrongTargetDoesNotFallThrough() {
        var other = prefix
        for id in [nil, "finewine-arm", "vm"] as [String?] {
            other.runtimeID = id
            XCTAssertNil(FEXDiscordIdentity.executableNames(in: other, running: [title]))
        }
        other = prefix
        for target in [nil, "other"] as [String?] {
            other.runnerTarget = target
            XCTAssertEqual(FEXDiscordIdentity.executableNames(in: other, running: [title]), [])
        }
    }

    func testOnlyTheRunningProgramsBasenameParticipatesInMatching() throws {
        var prefix = prefix
        prefix.programs[0].arguments = ["Other.exe"]
        prefix.programs[0].environment = [EnvironmentVariable(name: "DEMO", value: "Other.exe")]
        let files = try XCTUnwrap(FEXDiscordIdentity.executableNames(in: prefix, running: [title]))
        XCTAssertEqual(files, ["tidalbird.exe"])
        let catalog = [DiscordApplication(id: "a", name: "Other", executables: ["other.exe"]),
                       DiscordApplication(id: "b", name: "Tidal Bird", executables: ["tidalbird.exe"])]
        XCTAssertEqual(DiscordApplicationCatalog.match(in: catalog, game: title, executableNames: files)?.id, "b")
    }

    func testExistingSteamNameAliasAndGenericRulesStillWin() throws {
        var prefix = prefix
        let catalog = [DiscordApplication(id: "a", name: "Other", aliases: ["Another"], steamAppIDs: ["101"]),
                       DiscordApplication(id: "b", name: "Tidal Bird", executables: ["tidalbird.exe", "launcher.exe"])]
        let files = try XCTUnwrap(FEXDiscordIdentity.executableNames(in: prefix, running: [title]))
        for label in ["Other", "Another"] {
            XCTAssertEqual(DiscordApplicationCatalog.match(in: catalog, game: label, executableNames: files)?.id, "a")
        }
        XCTAssertEqual(DiscordApplicationCatalog.match(in: catalog, game: title, executableNames: files,
                                                       steamAppID: "101")?.id, "a")
        prefix.programs[0].windowsPath = #"C:\Apps\launcher.exe"#
        let generic = try XCTUnwrap(FEXDiscordIdentity.executableNames(in: prefix, running: [title]))
        XCTAssertNil(DiscordApplicationCatalog.match(in: catalog, game: title, executableNames: generic))
    }

    func testUnknownAmbiguousOrStoppedNamesAreNotEvidence() {
        var prefix = prefix
        for running in [[], [""], ["Unknown"], [title, "Other"], [title, title]] as [[String]] {
            XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: running), [])
        }
        prefix.programs[1].name = title
        XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: [title]), [])
        prefix.programs[1].isCommand = true
        XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: [title]), [])
    }

    func testProbesCommandsHelpersAndNonGuestPathsAreExcluded() {
        var prefix = prefix
        prefix.programs[0].runnerKey = "probe"
        XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: [title]), [])
        prefix.programs[0].runnerKey = nil
        prefix.programs[0].isCommand = true
        XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: [title]), [])
        prefix.programs[0].isCommand = false
        for path in [#"C:\Windows\system32\control.exe"#, #"C:\Apps\CrashHandler.exe"#,
                     #"C:\Apps\msedgewebview2.exe"#, #"C:\Apps\x.exe\Other.exe"#, #"C:\..\Other.exe"#,
                     #"C:\Apps\Other.exe --arg"#, #"D:\Apps\Other.exe"#, "/tmp/Other.exe", "Other.exe", ""] {
            prefix.programs[0].windowsPath = path
            XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: [title]), [])
        }
    }
}
