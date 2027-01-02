// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXSteamTests: XCTestCase {
    // Use an existing entry with an observable DLL fix. No Steam client, guest or game is started.
    private let appID = "500810"

    private func plan(_ input: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input)
        let policy = try DarwinFEXLaunchPolicy(input: data, displayScale: 1)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
    }

    private func launch(lookup: String?, program: String?, command: Bool = false, exe: String = "Arcanum.exe",
                        settings: [String: Any] = [:], environment: [[String: String]] = []) throws -> [String: Any] {
        var context: [String: Any] = ["executable": exe, "isCommand": command, "environment": environment]
        context["steamAppID"] = lookup
        context["steamProgramAppID"] = program
        return try plan(["settings": settings, "launch": context])
    }

    func testSavedIdentityIsSeparateFromFixesAndDoesNotEnableNativeSyscalls() throws {
        XCTAssertNotNil(GameFixTable.bundled.games[appID])
        for fixes in [false, true] {
            let result = try launch(lookup: appID, program: appID, settings: ["gameFixes": fixes])
            XCTAssertEqual(result["steamAppID"] as? String, appID)
            XCTAssertNil(result["steamProgramAppID"])
            XCTAssertEqual(result["dllOverrides"] as? [String: String], fixes ? ["ddraw": "n,b"] : [:])
            XCTAssertEqual(result["nativeSyscalls"] as? Bool, false)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
    }

    func testLegacyOrDetectedIDIsLookupOnlyAndCannotOverrideTheSavedID() throws {
        let lookup = try launch(lookup: appID, program: nil)
        XCTAssertEqual(lookup["dllOverrides"] as? [String: String], ["ddraw": "n,b"])
        XCTAssertNil(lookup["steamAppID"])
        XCTAssertNil(try launch(lookup: nil, program: appID)["steamAppID"])
        XCTAssertNil(try launch(lookup: "553850", program: appID)["steamAppID"])
        XCTAssertNil(try launch(lookup: nil, program: nil)["steamAppID"])
    }

    func testNativeChildRelayDoesNotGrantAnIdentityOrPutItInTheBootstrapEnvironment() throws {
        let row = ["id": UUID().uuidString, "name": "WINE_HACK_NATIVE_SYSCALLS", "value": "1"]
        for id in [nil, appID] {
            let result = try launch(lookup: appID, program: id, settings: ["environment": [row]])
            XCTAssertEqual(result["nativeSyscalls"] as? Bool, true)
            XCTAssertEqual(result["steamAppID"] as? String, id)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
    }

    func testNoIdentityForCommandsToolsOrHelpers() throws {
        XCTAssertNil(try launch(lookup: appID, program: appID, command: true)["steamAppID"])
        for exe in ["Steam.EXE", "fwsteam.exe", "IScriptEvaluator.exe", "cmd.exe", "reg.exe", "msiexec.exe",
                    "fex-x64-driver.exe", "unins000.exe", #"C:\FineWineInput\input.exe"#, "/tmp/Arcanum.exe"] {
            XCTAssertNil(try launch(lookup: appID, program: appID, exe: exe)["steamAppID"], exe)
        }
    }

    func testOnlyCanonicalPositiveGameAppIDsFitTheWindowsAppField() throws {
        for invalid in ["", "0", "0" + appID, "+" + appID, "-" + appID, " " + appID, appID + "\n", appID + "\0",
                        "５００８１０", "4294967296", "18446744073709551615", "228980", "zenlesszonezero"] {
            XCTAssertNil(try launch(lookup: invalid, program: invalid)["steamAppID"], invalid.debugDescription)
        }
    }

    func testSettingsAndEnvironmentCannotSupplyOrReplaceAnIdentity() throws {
        let names = ["SteamAppId", "sTEAmgaMEID", "STEAM_COMPAT_APP_ID", "SteamOverlayGameId"]
        let rows = names.map { ["name": $0, "value": "553850"] }
        let prefixRows = names.map { ["id": UUID().uuidString, "name": $0, "value": "553850"] }
        let settings: [String: Any] = ["steamAppID": appID, "steamProgramAppID": appID, "environment": prefixRows]
        XCTAssertNil(try plan(settings)["steamAppID"])
        XCTAssertNil(try plan(["settings": settings, "steamProgramAppID": appID])["steamAppID"])
        for id in [nil, appID] {
            let result = try launch(lookup: appID, program: id, settings: settings, environment: rows)
            XCTAssertEqual(result["steamAppID"] as? String, id)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
        let features = Set(RunnerHello.FEXSettingsFeature.allCases)
        for name in names { XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name, features: features)) }
    }

    func testLocalSteamLibraryUsesTheSavedFEXProgramNotAMacSteamURL() throws {
        let box = Sandbox(), volumes = FakeVolumes()
        let fake = FakeRunner(in: box, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.launch-policy.v1","fex.steam-app-id.v1"]}"#)
        let capture = #"--launch-policy) /bin/cp "$2" "$DIR/request.json" || exit 126; shift 2;;"#
        box.write(FakeRunner.script.replacingOccurrences(of: "--prefix)", with: capture + "\n--prefix)"), to: fake.executable)
        fake.install(in: box, id: RuntimeStore.fexRunnerID)
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: volumes)
        let service = PrefixService(paths: box.paths, runner: RecordingRunner(), runtimes: store, volumes: volumes)
        let game = Program(name: "Game", windowsPath: #"C:\Games\SteamApps\common\Game\Game.exe"#,
                           arguments: ["-windowed"], environment: [.init(name: "GameFlag", value: "guest-only")])
        var saved = PrefixMetadata(name: "Local", runtimeID: RuntimeStore.fexRunnerID, programs: [game])
        saved.runnerTarget = RuntimeStore.fexTarget
        saved.steamAppID = appID
        saved.settings.fullScreenMode = .borderless
        saved.settings.rawMouse = true
        saved.settings.metalHUD = true
        saved.settings.renderSizeEnabled = true
        saved.settings.renderScale = 67
        let file = box.paths.prefixes.appendingPathComponent("Local/\(PrefixStore.metadataName)")
        let original = try PrefixStore.encoder.encode(saved)
        box.write(original, to: file)
        let prefix = try XCTUnwrap(service.steamPrefix(appID: appID))
        XCTAssertNil(service.steamLaunchURL(for: game, in: prefix))

        // AppModel continues to the normal program launch only when the URL is nil.
        let status = LockedBox<Int32?>(nil)
        try service.launch(programID: game.id, in: prefix, onExit: { status.set($0) })
        XCTAssertTrue(waitUntil { status.get() != nil })
        XCTAssertEqual(status.get(), 0)
        let call = try XCTUnwrap(fake.calls("launch").first)
        XCTAssertEqual(call.drop(while: { $0 != "--path" }).dropFirst().first, game.windowsPath)
        XCTAssertTrue(call.contains("--launch-policy"))
        XCTAssertFalse(call.contains("-windowed"))
        XCTAssertNil(fake.environment(of: "launch")["GameFlag"])
        XCTAssertTrue(fake.calls("play").isEmpty && fake.calls("channel").isEmpty && fake.calls("run-file").isEmpty)
        let data = try Data(contentsOf: fake.root.appendingPathComponent("request.json"))
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(request["arguments"] as? [String], game.arguments)
        XCTAssertNil(request["steamAppID"])
        let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(prefix.metadata.settings))
        let output = try plan(["settings": settings, "launch": ["executable": "Game.exe", "isCommand": false] as [String: Any]])
        XCTAssertEqual(output["fullScreenMode"] as? String, "borderless")
        XCTAssertEqual(output["metalHUD"] as? Bool, true)
        XCTAssertEqual(output["renderPercent"] as? Int, 67)
        XCTAssertEqual((output["input"] as? [String: Any])?["rawMouse"] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testMacSteamRequestCannotRepurposeAFEXBindingOrFallBackToWine() throws {
        let box = Sandbox(), volumes = FakeVolumes(), wine = RecordingRunner()
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: volumes)
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store, volumes: volumes)
        let client = SteamClient(root: box.root.appendingPathComponent("Steam"), applicationSupport: box.root)
        let page = NotProtonSettingsPage(client: client)
        box.write("1.2.9", to: page.support.appendingPathComponent("dylib.version"))
        let run = try XCTUnwrap(SteamRun.parse(arguments: ["run", client.root.appendingPathComponent("Game.exe").path,
                                                           "FINEWINE_HUD=1", "FINEWINE_RENDER_SCALE=67"],
                                               environment: ["SteamAppId": appID, "FINEWINE_RAW_MOUSE": "1"]))
        var local = PrefixMetadata(name: "Z Local", runtimeID: RuntimeStore.fexRunnerID)
        local.steamAppID = appID
        local.runnerTarget = RuntimeStore.fexTarget
        let file = box.paths.prefixes.appendingPathComponent("Z Local/\(PrefixStore.metadataName)")
        let original = try PrefixStore.encoder.encode(local)
        box.write(original, to: file)
        for duplicate in [false, true] {
            if duplicate {
                // A second mapping earlier in the sort order must not silently select Wine.
                var other = PrefixMetadata(name: "A Other")
                other.steamAppID = appID
                box.write(try PrefixStore.encoder.encode(other), to: box.paths.prefixes.appendingPathComponent("A Other/\(PrefixStore.metadataName)"))
            }
            XCTAssertThrowsError(try service.runForSteam(run, client: client)) { error in
                XCTAssertEqual(error as? FineWineError, FineWineError(tr("runner.err_wine_only", local.name, RuntimeStore.fexRunnerID)))
            }
            XCTAssertThrowsError(try service.prepareSteamPrefix(for: run, client: client))
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertFalse(page.isInstalled)
            XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty)
        }
    }

    func testBridgeFilesCannotTurnTheFEXRuntimeOrMetadataFolderIntoAWineTarget() throws {
        let box = Sandbox(), volumes = FakeVolumes()
        let fake = FakeRunner(in: box)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: RuntimeStore.fexRunnerID).utf8))
        let fex = WineRuntime(manifest: manifest, root: fake.root, kind: .external)
        let wine = WineRuntime(manifest: RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "11"),
                               root: fake.root, kind: .managed)
        for relative in ["wine/lsteamclient.dll", "wine/lsteamclient.so", "steam/steam.exe"] {
            box.write("bridge", to: fake.root.appendingPathComponent("lib/steam-bridge/\(relative)"))
        }
        XCTAssertNotNil(wine.steamBridge)
        XCTAssertNil(fex.steamBridge)
        let service = PrefixService(paths: box.paths, runner: RecordingRunner(), volumes: volumes)
        let folder = box.paths.prefixes.appendingPathComponent("Local")
        var local = PrefixMetadata(name: "Local", runtimeID: RuntimeStore.fexRunnerID)
        local.steamAppID = appID
        box.write(try PrefixStore.encoder.encode(local), to: folder.appendingPathComponent(PrefixStore.metadataName))
        let stale = Prefix(metadata: PrefixMetadata(name: "Local", runtimeID: wine.id), directory: folder)
        let files = ValveClientFiles(directory: box.paths.valveClientFiles)
        XCTAssertThrowsError(try service.stageSteamBridge(from: wine, valve: files, in: stale))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("drive_c").path))
    }
}

/// Only a disposable state directory and header bytes. No client, Wine, launch or host library.
final class DarwinFEXSteamInstallationTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private let id = "500810"
    private let path = #"C:\Games\steamapps\common\Arcanum\Bin\Arcanum.exe"#
    private let uuid = UUID()
    private var root: URL { box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath) }
    private var state: URL { root.appendingPathComponent(uuid.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var apps: URL { drive.appendingPathComponent("Games/steamapps") }
    private var manifest: URL { apps.appendingPathComponent("appmanifest_\(id).acf") }
    private var exe: URL { apps.appendingPathComponent("common/Arcanum/Bin/Arcanum.exe") }
    private var fd: Int32 = -1

    private func acf(app: String = "500810", flags: String = "4", folder: String = "Arcanum", extra: String = "") -> String {
        """
        "AppState" {
            "appid" "\(app)" "name" "Arcanum" "StateFlags" "\(flags)" "installdir" "\(folder)"
            "InstalledDepots" { "shared" { "appid" "553850" "StateFlags" "2" "installdir" "Other" } }
            \(extra)
        }
        """
    }

    private func image(machine: Int = 0x8664) -> Data {
        var data = PEBuilder.make(images: [])
        data.replaceSubrange(0x84..<0x86, with: Bytes.le16(machine))
        data.replaceSubrange(0x96..<0x98, with: Bytes.le16(2))
        data.replaceSubrange(0xd4..<0xd8, with: Bytes.le32(0x400))
        return data
    }

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        box.write(box.root.appendingPathComponent("Metadata").path, to: owner)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        box.write(image(), to: exe)
        box.write(acf(), to: manifest)
        fd = open(state.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 3)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    }

    override func tearDownWithError() throws {
        if fd >= 0 { close(fd) }
    }

    private func check(_ target: String? = nil, app: String? = nil, descriptor: Int32? = nil) throws -> String? {
        let request = ["windowsPath": target ?? path, "steamAppID": app ?? id]
        return try DarwinFEXSteam.verifiedAppID(input: JSONEncoder().encode(request), stateFD: descriptor ?? fd)
    }

    private func save(_ game: Program) throws -> Prefix {
        var saved = PrefixMetadata(id: uuid, name: "Metadata", runtimeID: RuntimeStore.fexRunnerID, programs: [game])
        saved.runnerTarget = RuntimeStore.fexTarget
        saved.steamAppID = id
        saved.settings.gameFixes = false
        saved.settings.metalHUD = false
        saved.settings.rawMouse = false
        saved.settings.fullScreenMode = .space
        saved.settings.renderSizeEnabled = false
        saved.settings.metalFXUpscaling = true
        let prefix = Prefix(metadata: saved, directory: box.root.appendingPathComponent("Metadata"))
        box.write(try PrefixStore.encoder.encode(saved), to: prefix.directory.appendingPathComponent(PrefixStore.metadataName))
        return prefix
    }

    func testSavedSteamOptionsRoundTripThroughPrivateInvocationAndRunnerContext() throws {
        let flags = ["fex.darwin.v1", "fex.launch-policy.v1", "fex.steam-app-id.v1", "fex.steam-options.v1", "fex.display.v1",
                     "fex.metal-hud.v1", "fex.fullscreen.v1", "fex.input.v1", "fex.metalfx.v1", "fex.sync-mode.v1",
                     "fex.game-mode.v1", "fex.mesa-graphics.v1"]
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: flags)
        let fake = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let runtime = WineRuntime(manifest: try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: RuntimeStore.fexRunnerID).utf8)),
                                  root: fake.root, kind: .external)
        let ordinary = ["", "-arg", "two words", "FINEWINE_UNKNOWN=1", "FINEWINE_HUD=maybe", "FINEWINE_RENDER_SCALE=+67",
                        "FINEWINE_SYNC=bad", "SteamAppId=1", "-arg", "FINEWINE_GRAPHICS=dxvk", "--", "FINEWINE_HUD=0"]
        let options = ["FINEWINE_HUD=0", "FINEWINE_RAW_MOUSE=yes", "FINEWINE_FULLSCREEN=borderless",
                       "FINEWINE_METALFX=off", "FINEWINE_RENDER_SCALE=73%", "FINEWINE_HUD=ON",
                       "FINEWINE_SYNC=off", "FINEWINE_GAME_MODE=off", "FINEWINE_GRAPHICS=wined3d"]
        let game = Program(name: "Game", windowsPath: path, arguments: options + ordinary,
                           environment: [.init(name: "GameFlag", value: "child"), .init(name: "FINEWINE_HUD", value: "0")])
        let prefix = try save(game)
        let file = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let original = try Data(contentsOf: file)
        func request(_ arguments: [String], command: Bool = false) throws -> [String: Any] {
            let invocation = try XCTUnwrap(DarwinFEXLaunchPolicy.Invocation(runtime: runtime, isCommand: command,
                arguments: arguments, environment: game.environment, installed: (game, prefix)))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(invocation)) as? [String: Any])
        }
        // No re-opening the guest drive in the UI, and no filtering before the runner's claim.
        let record = try request(game.arguments)
        XCTAssertEqual(record["arguments"] as? [String], game.arguments)
        XCTAssertEqual(record["steamLaunchOptions"] as? String, id)
        XCTAssertNil(try request(game.arguments + ["-extra"])["steamLaunchOptions"])
        XCTAssertNil(try request(game.arguments, command: true)["steamLaunchOptions"])
        let rows = try XCTUnwrap(record["environment"] as? [[String: String]])
        XCTAssertEqual(rows, [["name": "GameFlag", "value": "child"]])
        var stored = prefix.metadata.settings
        stored.gameMode = true
        stored.syncMode = .msync
        stored.graphicsBackend = .dxmt
        let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stored))
        func project(_ programID: String?, command: Bool = false, existing: Bool = true,
                     features: [String]? = nil, words: [String]? = nil, withOptions: Bool = true) throws -> [String: Any] {
            var context: [String: Any] = ["executable": "Arcanum.exe", "steamAppID": id, "isCommand": command,
                                          "environment": rows + [["name": "FINEWINE_HUD", "value": "1"]]]
            context["steamProgramAppID"] = programID
            if withOptions {
                context["steamLaunchOptions"] = ["arguments": words ?? game.arguments, "features": features ?? flags]
            }
            let data = try JSONSerialization.data(withJSONObject: ["settings": settings, "launch": context,
                                                                  "previousRegistry": NSNull(), "existingPrefix": existing])
            let policy = try DarwinFEXLaunchPolicy(input: data, displayScale: 1)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
        }
        let result = try project(id)
        XCTAssertEqual(result["steamAppID"] as? String, id)
        XCTAssertEqual(result["steamOptionIndices"] as? [Int], Array(options.indices))
        XCTAssertEqual(result["fullScreenMode"] as? String, "borderless")
        XCTAssertEqual(result["metalHUD"] as? Bool, true)
        XCTAssertEqual(result["metalFXUpscaling"] as? Bool, false)
        XCTAssertEqual(result["renderPercent"] as? Int, 73)
        XCTAssertEqual((result["input"] as? [String: Any])?["rawMouse"] as? Bool, true)
        XCTAssertEqual(result["windowsEnvironment"] as? [String: String], ["GameFlag": "child"])
        XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        XCTAssertEqual(result["gameMode"] as? Bool, false)
        XCTAssertEqual(result["ntSync"] as? Bool, false)
        XCTAssertEqual((result["dxmt"] as? [String: Any])?["wineD3D"] as? Bool, true)
        let noExtra = flags.filter { !["fex.game-mode.v1", "fex.sync-mode.v1", "fex.mesa-graphics.v1"].contains($0) }
        let restricted = try project(id, features: noExtra)
        XCTAssertEqual(restricted["steamOptionIndices"] as? [Int], Array(0..<6))
        XCTAssertEqual(restricted["ntSync"] as? Bool, true)
        XCTAssertEqual(restricted["gameMode"] as? Bool, true)
        XCTAssertNil((restricted["dxmt"] as? [String: Any])?["wineD3D"])
        let dxmt = try project(id, features: noExtra, words: ["FINEWINE_GRAPHICS=dxmt", "FINEWINE_GRAPHICS=dxvk"])
        XCTAssertEqual(dxmt["steamOptionIndices"] as? [Int], [0])
        let repeated = try project(id, words: ["FINEWINE_SYNC=0", "FINEWINE_SYNC=1", "FINEWINE_RENDER_SCALE=75",
                                                "FINEWINE_RENDER_SCALE=0", "--", "FINEWINE_SYNC=off"])
        XCTAssertEqual(repeated["steamOptionIndices"] as? [Int], [0, 1, 2, 3])
        XCTAssertEqual(repeated["ntSync"] as? Bool, true)
        XCTAssertEqual(repeated["metalFXUpscaling"] as? Bool, true)
        for other in [try project(nil), try project("553850"), try project(id, command: true),
                      try project(id, existing: false), try project(id, withOptions: false),
                      try project(id, features: flags.filter { $0 != "fex.steam-options.v1" })] {
            XCTAssertTrue((other["steamOptionIndices"] as? [Int] ?? []).isEmpty)
            XCTAssertEqual(other["metalHUD"] as? Bool, false)
            XCTAssertEqual(other["fullScreenMode"] as? String, "space")
            XCTAssertEqual(other["renderPercent"] as? Int, 100)
            XCTAssertEqual(other["metalFXUpscaling"] as? Bool, true)
            XCTAssertEqual((other["input"] as? [String: Any])?["rawMouse"] as? Bool, false)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSteamWordsRequireUniqueSavedProgramAndNegotiatedConsumer() throws {
        let game = Program(name: "Game", windowsPath: path, arguments: ["FINEWINE_HUD=1", "FINEWINE_RAW_MOUSE=on", "-x"])
        var prefix = try save(game)
        let base = ["fex.darwin.v1", "fex.launch-policy.v1", "fex.display.v1"]
        func request(_ program: Program, _ flags: [String]) -> String? {
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: base + flags)
            return DarwinFEXSteam.optionRequest(for: program, in: prefix, hello: hello)
        }
        let options = ["fex.steam-app-id.v1", "fex.steam-options.v1"]
        XCTAssertEqual(request(game, options), id)
        XCTAssertNil(request(game, ["fex.steam-app-id.v1", "fex.metal-hud.v1"]))
        XCTAssertNil(request(game, ["fex.steam-options.v1"]))
        var other = game
        other.id = UUID()
        XCTAssertNil(request(other, options))
        other.windowsPath = path.uppercased()
        prefix.metadata.programs.append(other)
        XCTAssertNil(request(game, options))
        prefix.metadata.programs = [game]
        prefix.metadata.steamAppID = nil
        XCTAssertNil(request(game, options))
    }

    func testOnlyNamedManifestInTheSameLibraryConfirmsTheExecutable() throws {
        XCTAssertEqual(try check(), id)
        box.write("\u{feff}" + acf(flags: "6"), to: manifest) // FullyInstalled with update pending.
        XCTAssertEqual(try check(path.uppercased()), id)
        XCTAssertNil(try check(app: "553850"))
        try fm.moveItem(at: manifest, to: exe.deletingLastPathComponent().appendingPathComponent(manifest.lastPathComponent))
        box.write(acf(), to: drive.appendingPathComponent("Other/steamapps/" + manifest.lastPathComponent))
        for relative in ["common/Arcanum/Bin", "common/Arcanum", "common"] {
            box.write(id, to: apps.appendingPathComponent(relative + "/steam_appid.txt"))
        }
        XCTAssertNil(try check())
    }

    func testIncompleteMalformedMismatchedOrAmbiguousManifestDoesNotAuthorize() throws {
        for text in [acf(app: "553850"), acf(app: "0" + id), acf(flags: "2"), acf(flags: "+4"), acf(flags: "4294967300"),
                     acf(folder: "Other"), acf(folder: "Arcanum."), acf(folder: "Arcanum/Bin"), acf(folder: ".."),
                     acf(extra: #""AppID" "500810""#), acf(extra: #""InstallDir" { "other" "value" }"#),
                     acf().replacingOccurrences(of: #""StateFlags" "4""#, with: #""Config" { "StateFlags" "4" }"#),
                     String(acf().dropLast()), acf() + acf()] {
            box.write(text, to: manifest)
            XCTAssertNil(try check(), text)
        }
        box.write(acf() + String(repeating: " ", count: WindowsSteam.manifestLimit), to: manifest)
        XCTAssertNil(try check())
        box.write(Data([0xff, 0xfe]), to: manifest)
        XCTAssertNil(try check())
    }

    func testMustBorrowTheExclusiveRunnerClaimAndLeaveItIntact() throws {
        let other = open(state.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(other, 3)
        defer { close(other) }
        for invalid in [Int32(-1), AT_FDCWD, 0, 1, 2, other] { XCTAssertNil(try check(descriptor: invalid)) }
        XCTAssertEqual(try check(), id)
        XCTAssertNotEqual(flock(other, LOCK_SH | LOCK_NB), 0)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertNil(try check())
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0, "the helper did not adopt the idle state")
        XCTAssertEqual(flock(other, LOCK_UN), 0)
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        XCTAssertNil(try check())
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        try fm.removeItem(at: owner)
        XCTAssertNil(try check())
    }

    func testNoLinksAtAnyDepthEvenWhenTheTargetIsTheOriginalFile() throws {
        let outside = box.root.appendingPathComponent("outside")
        for url in [owner, state.appendingPathComponent("home"), state.appendingPathComponent("home/prefix"), drive,
                    drive.appendingPathComponent("Games"), apps, manifest, apps.appendingPathComponent("common"),
                    apps.appendingPathComponent("common/Arcanum"), exe.deletingLastPathComponent(), exe] {
            try fm.moveItem(at: url, to: outside)
            try fm.createSymbolicLink(at: url, withDestinationURL: outside)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.removeItem(at: url)
            try fm.moveItem(at: outside, to: url)
        }
        for url in [owner, manifest, exe] {
            try fm.linkItem(at: url, to: outside)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.removeItem(at: outside)
        }
        XCTAssertEqual(try check(), id)
    }

    func testWindowsAliasesAndUnsafeFilesAreAmbiguous() throws {
        for url in [manifest, exe, exe.deletingLastPathComponent(), apps] {
            let alias = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent.uppercased() + ".")
            box.write("alias", to: alias)
            XCTAssertNil(try check(), alias.lastPathComponent)
            try fm.removeItem(at: alias)
            try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: url.path)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        for data in [Data(), Data("MZ".utf8), image(machine: 0xaa64), LinkBuilder.make(target: path)] {
            box.write(data, to: exe)
            XCTAssertNil(try check())
        }
        try fm.removeItem(at: exe)
        XCTAssertNil(try check())
        XCTAssertEqual(mkfifo(exe.path, 0o600), 0)
        XCTAssertNil(try check())
    }

    func testNoCommandProbeHelperShortcutOrStagedProgramEvenWithMatchingFiles() throws {
        for name in ["Steam.exe", "cmd.exe", "fex-x64-window.exe", "regedit.exe", "iscriptevaluator.exe", "Setup.exe",
                     "input.exe", "Game.lnk", "Game.url", "Downloads/Arcanum.exe", "FineWineInput/Arcanum.exe",
                     "_CommonRedist/Arcanum.exe", "Windows/Arcanum.exe", "steamapps/common/Arcanum/Arcanum.exe"] {
            box.write(image(), to: exe.deletingLastPathComponent().appendingPathComponent(name))
            let target = WindowsPath.directory(path) + "\\" + name.replacingOccurrences(of: "/", with: "\\")
            XCTAssertNil(try check(target), name)
        }
        for bad in ["D:" + path.dropFirst(2), path + " -arg", "\"" + path + "\"", path + ":stream", path + "\0",
                    path.replacingOccurrences(of: "Games", with: #"Games\..\Games"#), path.replacingOccurrences(of: "\\", with: "/")] {
            XCTAssertNil(try check(bad), bad)
        }
        let extra: [String: Any] = ["windowsPath": path, "steamAppID": id, "isCommand": true]
        for data in [Data(), Data("{}".utf8), try JSONSerialization.data(withJSONObject: extra), Data(count: 32_769)] {
            XCTAssertNil(try DarwinFEXSteam.verifiedAppID(input: data, stateFD: fd))
        }
    }
}
