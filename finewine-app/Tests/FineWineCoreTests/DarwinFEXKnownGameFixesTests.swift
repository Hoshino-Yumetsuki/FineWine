// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXKnownGameFixesTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private var prefix: Prefix!
    private var states: DarwinFEXShaderCaches!
    private var service: PrefixService!
    private var root: URL { sandbox.root.appendingPathComponent(DarwinFEXShaderCaches.statePath) }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var game: URL { drive.appendingPathComponent("Games/Demo") }
    private var marker: URL { game.appendingPathComponent("steam_appid.txt") }
    private let demo = Program(name: "Demo", windowsPath: #"C:\Games\Demo\Demo.exe"#)

    override func setUpWithError() throws {
        var saved = PrefixMetadata(name: "Demo", runtimeID: RuntimeStore.fexRunnerID, programs: [demo])
        saved.runnerTarget = RuntimeStore.fexTarget
        prefix = Prefix(metadata: saved, directory: sandbox.root.appendingPathComponent("Metadata", isDirectory: true))
        states = try DarwinFEXShaderCaches(environment: ["HOME": sandbox.root.path], isolated: false)
        let volumes = FakeVolumes()
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: nil, volumes: volumes)
        service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store, volumes: volumes)
        try fm.createDirectory(at: prefix.directory, withIntermediateDirectories: true)
        try service.prefixes.save(prefix)
        let owner = state.appendingPathComponent("runner.owner")
        sandbox.write(try DarwinFEXLocalDirectory.path(prefix.directory), to: owner)
        for dir in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        sandbox.write("MZ", to: game.appendingPathComponent("Demo.exe"))
        sandbox.write("11440\n", to: marker)
        try install()
    }

    private func install(features: String = #""fex.darwin.v1","fex.launch-policy.v1","fex.unreal-settings.v1""#,
                         target: String = "x64") throws {
        let fake = FakeRunner(in: sandbox)
        sandbox.write("""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":1,"runner":"fex-darwin-x64","features":[\(features)]}' ;;
          targets) echo '{"targets":[{"id":"\(target)","state":"stopped"}]}' ;;
          *) touch "\(fake.root.path)/unexpected"; exit 1 ;;
        esac
        """, to: fake.executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.executable.path)
        fake.install(in: sandbox, id: RuntimeStore.fexRunnerID)
        addTeardownBlock { XCTAssertFalse(FileManager.default.fileExists(atPath: fake.root.appendingPathComponent("unexpected").path)) }
    }

    private func fixes() -> [KnownGameFix] { service.knownFEXGameFixes(prefix, states: states) }

    func testOnlySavedProgramsAndSavedIDWinEvenWhenDisabled() throws {
        let item = Program(name: "Game", windowsPath: #"C:\Games\Demo\Endfield.exe"#)
        sandbox.write("MZ", to: game.appendingPathComponent("Endfield.exe"))
        prefix.metadata.programs = [item, item]
        prefix.metadata.steamAppID = "10150"
        prefix.metadata.settings.gameFixes = false
        XCTAssertEqual(fixes().map(\.detail), ["4"])
        try service.prefixes.save(prefix)
        let list = fixes()
        XCTAssertEqual(list.map(\.kind), [.launchArguments, .processorLimit])
        XCTAssertEqual(list.map(\.detail), ["-force-d3d11", "8"])
        XCTAssertEqual(list.last?.source, GameFixTable.bundled.sources["10150"])
    }

    func testBusyLinksCommandsAndProbesAreNotGames() throws {
        XCTAssertEqual(fixes().map(\.detail), ["4"])
        try states.withState(id: prefix.id, directory: prefix.directory, exclusive: true) { _, _, _, _ in
            XCTAssertTrue(self.fixes().isEmpty)
        }
        var command = demo, probe = demo
        command.isCommand = true
        probe.runnerKey = "architecture"
        prefix.metadata.programs = [command, probe, Program(name: "Missing", windowsPath: #"C:\Missing\Endfield.exe"#)]
        try service.prefixes.save(prefix)
        XCTAssertTrue(fixes().isEmpty)
        prefix.metadata.programs = [demo]
        try service.prefixes.save(prefix)
        let outside = sandbox.root.appendingPathComponent("outside")
        try fm.moveItem(at: marker, to: outside)
        try fm.createSymbolicLink(at: marker, withDestinationURL: outside)
        XCTAssertTrue(fixes().isEmpty)
        try fm.removeItem(at: marker)
        try fm.moveItem(at: outside, to: marker)
        try fm.moveItem(at: game, to: outside)
        try fm.createSymbolicLink(at: game, withDestinationURL: outside)
        XCTAssertTrue(fixes().isEmpty)
    }

    func testManifestAmbiguityAndUEPreviewNeverWritesIni() throws {
        let steam = drive.appendingPathComponent("Steam/steamapps")
        sandbox.write("MZ", to: steam.appendingPathComponent("common/Delta/bin/start.exe"))
        prefix.metadata.programs = [Program(name: "Delta", windowsPath: #"C:\Steam\steamapps\common\Delta\bin\start.exe"#)]
        try service.prefixes.save(prefix)
        let manifest = #""installdir" "DELTA""#
        sandbox.write(manifest, to: steam.appendingPathComponent("appmanifest_2417610.acf"))
        let user = drive.appendingPathComponent("users/user")
        try fm.createDirectory(at: user, withIntermediateDirectories: true)
        XCTAssertEqual(fixes().map(\.kind), [.unrealEngine])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: user.path), [])
        sandbox.write(manifest, to: steam.appendingPathComponent("appmanifest_11440.acf"))
        XCTAssertTrue(fixes().isEmpty)
    }

    func testOversizedSnapshotAndMarkerFailClosed() throws {
        prefix.metadata.programs = Array(repeating: demo, count: 257)
        try service.prefixes.save(prefix)
        XCTAssertTrue(fixes().isEmpty)
        prefix.metadata.programs = [demo]
        try service.prefixes.save(prefix)
        sandbox.write("11440" + String(repeating: " ", count: 256), to: marker)
        XCTAssertTrue(fixes().isEmpty)
    }

    func testRuntimeCapabilitiesAndUnrelatedRules() throws {
        sandbox.write("2620", to: marker)
        XCTAssertTrue(fixes().isEmpty)
        sandbox.write("3280350", to: marker)
        XCTAssertTrue(fixes().isEmpty)
        sandbox.write("500810", to: marker)
        XCTAssertEqual(fixes().map(\.detail), ["ddraw"])
        try install(features: #""fex.darwin.v1","fex.unreal-settings.v1""#)
        XCTAssertTrue(fixes().isEmpty)
        sandbox.write("2417610", to: marker)
        XCTAssertEqual(fixes().map(\.kind), [.unrealEngine])
        try install(target: "other")
        XCTAssertTrue(fixes().isEmpty)
        try install(features: #""fex.unreal-settings.v1""#)
        XCTAssertTrue(fixes().isEmpty)
    }
}
