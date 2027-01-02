// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

/// No Discord connection, catalog download, defaults, prefix directory or process enumeration.
final class FEXDiscordIdentityTests: XCTestCase {
    private let title = "My shortcut"
    private let presence = "FINEWINE_GAME_PRESENCE"
    private var prefix: PrefixMetadata {
        var prefix = PrefixMetadata(name: "Fixture", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        prefix.programs = [Program(name: title, windowsPath: #"C:\Folder With Spaces\TidalBird.EXE"#),
                           Program(name: "Other", windowsPath: #"C:\Apps\Other.exe"#)]
        return prefix
    }

    func testPresenceOptOutAgreesWithWinesExplicitLaunchEnvironment() {
        let root = URL(fileURLWithPath: "/dev/null/fixture", isDirectory: true)
        let manifest = RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "1")
        let wine = WineRuntime(manifest: manifest, root: root, kind: .managed)
        let cases: [(prefix: [String], program: [String], hidden: Bool)] = [
            ([], [], false), (["1", "0"], [], true), (["0", "1"], [], false),
            (["0"], ["1"], false), (["1"], ["1", "0"], true), (["0"], ["0", ""], false),
            ([], ["0suffix"], true), ([], [" 0"], false), ([], ["false"], false)
        ]
        for item in cases {
            var prefix = prefix
            prefix.settings.environment = item.prefix.map { EnvironmentVariable(name: presence, value: $0) }
            var launch = prefix.programs[0]
            launch.environment = item.program.map { EnvironmentVariable(name: presence, value: $0) }
            launch.environment.append(EnvironmentVariable(name: presence.lowercased(), value: "0"))

            let planner = LaunchPlanner(runtime: wine, prefix: Prefix(metadata: prefix, directory: root),
                                        baseEnvironment: [presence: "0"], macOSMajorVersion: 26)
            let value = planner.environment(extra: LaunchPlanner.programVariables(launch).kept)[presence]
            XCTAssertEqual(value?.utf8.first == UInt8(ascii: "0"), item.hidden, "\(item)")
            XCTAssertEqual(FEXDiscordIdentity.requestsWineHelperOptOut(for: launch, in: prefix), item.hidden, "\(item)")
        }
    }

    func testOptOutIsPerLaunchNotPerLabelOrOtherRuntime() {
        var prefix = prefix
        prefix.programs[1].name = title
        prefix.programs[1].environment = [EnvironmentVariable(name: presence, value: "0")]
        let launch = prefix.programs[1]
        XCTAssertTrue(FEXDiscordIdentity.requestsWineHelperOptOut(for: launch, in: prefix))
        XCTAssertFalse(FEXDiscordIdentity.requestsWineHelperOptOut(for: prefix.programs[0], in: prefix))
        prefix.runnerTarget = nil
        XCTAssertFalse(FEXDiscordIdentity.requestsWineHelperOptOut(for: launch, in: prefix))
        prefix.runnerTarget = RuntimeStore.fexTarget
        for id in [nil, "finewine-arm", "vm"] as [String?] {
            prefix.runtimeID = id
            XCTAssertFalse(FEXDiscordIdentity.requestsWineHelperOptOut(for: launch, in: prefix))
        }
    }

    func testAnOlderSessionCanSelectANewLaunchEvenWithoutExecutableHints() throws {
        var prefix = prefix
        prefix.programs[1].environment = [EnvironmentVariable(name: presence, value: "0")]
        let other = prefix.programs[1]
        XCTAssertTrue(FEXDiscordIdentity.requestsWineHelperOptOut(for: other, in: prefix))

        // The previous launch has exited since refreshDiscord took its session snapshot.
        let running = [other.name]
        XCTAssertEqual(FEXDiscordIdentity.executableNames(in: prefix, running: running), ["other.exe"])
        let game = try XCTUnwrap(DiscordPresence.game(started: title, running: running, listed: prefix.programs.map(\.name)))
        XCTAssertEqual(game, other.name)
        // Even suppressing the EXE hint would not keep the title out of the activity.
        let catalog = [DiscordApplication(id: "other", name: other.name)]
        XCTAssertEqual(DiscordApplicationCatalog.match(in: catalog, game: game, executableNames: [])?.id, "other")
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
