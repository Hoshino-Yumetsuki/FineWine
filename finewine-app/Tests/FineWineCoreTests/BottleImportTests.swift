import XCTest
@testable import FineWineCore

final class BottleImportTests: XCTestCase {
    /// A folder laid out like a CrossOver bottle, with one program's files and registry.
    private func makeBottle(_ sandbox: Sandbox, name: String = "Game Bottle", arch: String = "win64") -> URL {
        let bottle = sandbox.root.appendingPathComponent("Bottles/\(name)", isDirectory: true)
        sandbox.write("WINE REGISTRY Version 2\n;; All keys relative to REGISTRY\\\\Machine\n\n#arch=\(arch)\n\n"
            + "[Software\\\\Vendor\\\\Game] 1700000000\n\"Path\"=\"C:\\\\users\\\\crossover\\\\AppData\\\\Local\\\\Game\"\n",
                      to: bottle.appendingPathComponent("system.reg"))
        sandbox.write("WINE REGISTRY Version 2\n;; All keys relative to REGISTRY\\\\User\\\\S-1-5-21-0-0-0-1000\n\n#arch=\(arch)\n\n"
            + "[Environment] 1700000000\n\"TEMP\"=\"C:\\\\users\\\\crossover\\\\AppData\\\\Local\\\\Temp\"\n\n"
            + "[Software\\\\Wine] 1700000000\n\"Version\"=\"win10\"\n",
                      to: bottle.appendingPathComponent("user.reg"))
        sandbox.write("[Bottle]\n\"Template\" = \"win10_64\"\n", to: bottle.appendingPathComponent("cxbottle.conf"))
        sandbox.write("game", to: bottle.appendingPathComponent("drive_c/Program Files/Game/game.exe"))
        sandbox.write("save", to: bottle.appendingPathComponent("drive_c/users/crossover/AppData/Local/Game/save.dat"))
        sandbox.write("", to: bottle.appendingPathComponent("drive_c/users/Public/Desktop/.keep"))
        sandbox.write("", to: bottle.appendingPathComponent("drive_c/windows/system32/kernel32.dll"))
        let devices = bottle.appendingPathComponent("dosdevices")
        try! FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try! FileManager.default.createSymbolicLink(atPath: devices.appendingPathComponent("y:").path, withDestinationPath: NSHomeDirectory())
        return bottle
    }

    private func makeService(_ sandbox: Sandbox) -> (PrefixService, RecordingRunner, WineRuntime) {
        let runner = RecordingRunner()
        var service = PrefixService(paths: sandbox.paths, runner: runner, runtimes: RuntimeStore(paths: sandbox.paths, bundledRoot: nil))
        service.findProcesses = { _ in [] }
        let root = sandbox.makeRuntime(manifest: RuntimeManifest(id: "fw", name: "FW", version: "1", wineVersion: "11.21"))
        let runtime = try! service.runtimes.installManaged(from: root)
        return (service, runner, runtime)
    }

    /// Every file under a folder with its contents, to see that nothing in it changed.
    private func contents(of folder: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        let base = folder.standardizedFileURL.path
        for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)! {
            let key = String(url.standardizedFileURL.path.dropFirst(base.count))
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) { out[key] = Data(("-> " + link).utf8) }
            else if let data = try? Data(contentsOf: url) { out[key] = data }
        }
        return out
    }

    func testReadsABottleAndListsAFolderOfThem() throws {
        let sandbox = Sandbox()
        let folder = makeBottle(sandbox)
        _ = makeBottle(sandbox, name: "Old", arch: "win32")
        sandbox.write("x", to: sandbox.root.appendingPathComponent("Bottles/not a bottle/readme.txt"))
        let bottle = try XCTUnwrap(CrossOverBottle.read(folder))
        XCTAssertEqual(bottle.name, "Game Bottle")
        XCTAssertTrue(bottle.is64Bit)
        XCTAssertTrue(bottle.isCrossOver)
        XCTAssertEqual(bottle.windowsUser, "crossover")
        let all = CrossOverBottle.list(in: [sandbox.root.appendingPathComponent("Bottles")])
        XCTAssertEqual(all.map(\.name), ["Game Bottle", "Old"])
        XCTAssertEqual(all.map(\.is64Bit), [true, false])
    }

    func testImportCopiesTheBottleAndLeavesItAlone() throws {
        let sandbox = Sandbox()
        let (service, runner, runtime) = makeService(sandbox)
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        let before = contents(of: bottle.directory)

        let prefix = try service.importBottle(bottle, name: "Game", runtime: runtime, userName: "tester")
        XCTAssertEqual(contents(of: bottle.directory), before)

        let fm = FileManager.default
        let dir = prefix.directory
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("drive_c/Program Files/Game/game.exe"), encoding: .utf8), "game")
        // the user folder under this Wine's name, and still reachable under the old one
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("drive_c/users/tester/AppData/Local/Game/save.dat"), encoding: .utf8), "save")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("drive_c/users/crossover").path), "tester")
        let system = try String(contentsOf: dir.appendingPathComponent("system.reg"), encoding: .utf8)
        XCTAssertTrue(system.contains(#""Path"="C:\\users\\tester\\AppData\\Local\\Game""#))
        XCTAssertFalse(try String(contentsOf: dir.appendingPathComponent("user.reg"), encoding: .utf8).contains("crossover"))
        // only C: and Z:, and none of CrossOver's own files
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("dosdevices").path).sorted(), ["c:", "z:"])
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("cxbottle.conf").path))
        // the bottle's Windows version is kept; the runtime updated the prefix, then the settings went in
        XCTAssertEqual(prefix.metadata.settings.windowsVersion, .win10)
        XCTAssertEqual(prefix.metadata.runtimeID, runtime.id)
        XCTAssertEqual(runner.ran.first?.arguments, ["wineboot", "--update"])
        XCTAssertEqual(runner.ran.first?.environment["WINEPREFIX"], dir.path)
        XCTAssertEqual(runner.ran.dropFirst().first?.arguments.first, "regedit")
        XCTAssertNotNil(prefix.metadata.appliedSettings)
        XCTAssertEqual(service.prefixes.list().map(\.name), ["Game"])
    }

    private func makeSteamBottle(_ sandbox: Sandbox) throws -> CrossOverBottle {
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        let steam = bottle.directory.appendingPathComponent(SteamRun.steamFolderInPrefix)
        sandbox.write("MZ", to: steam.appendingPathComponent("steam.exe"))
        for (id, title) in [("420001", "Deep Sea"), ("420002", "High Tide")] {
            sandbox.write("""
            "AppState"
            {
                "appid" "\(id)"
                "name" "\(title)"
                "StateFlags" "4"
                "installdir" "\(title)"
            }
            """, to: steam.appendingPathComponent("steamapps/appmanifest_\(id).acf"))
            sandbox.write("MZ", to: steam.appendingPathComponent("steamapps/common/\(title)/Game.exe"))
        }
        return bottle
    }

    func testImportedSteamGamesKeepEditsAndOnlyAnExplicitSearchRestoresARemovedGame() throws {
        let sandbox = Sandbox()
        let (service, _, runtime) = makeService(sandbox)
        let bottle = try makeSteamBottle(sandbox)
        var prefix = try service.importBottle(bottle, name: "Games", runtime: runtime, userName: "tester")
        XCTAssertEqual(prefix.metadata.programs.map(\.name), ["Deep Sea", "High Tide"])
        let first = try XCTUnwrap(prefix.metadata.programs.first)
        XCTAssertEqual(first.windowsPath, SteamRun.helperWindowsPath)
        XCTAssertEqual(first.arguments, ["-applaunch", "420001"])
        XCTAssertNil(prefix.metadata.steamAppID)

        prefix.metadata.programs[0].name = "My Game"
        prefix.metadata.programs[0].arguments.append("-windowed")
        try service.prefixes.save(prefix)
        let steam = Program(name: "Steam", windowsPath: SteamRun.helperWindowsPath)
        prefix = try service.addProgram(steam, to: prefix)
        let scan = try service.importDiscoveredPrograms(into: prefix)
        XCTAssertEqual(scan.added, 0)
        XCTAssertEqual(scan.prefix.program(id: first.id)?.arguments, ["-applaunch", "420001", "-windowed"])
        XCTAssertEqual(scan.prefix.program(id: first.id)?.name, "My Game")
        XCTAssertEqual(scan.prefix.program(id: steam.id), steam)

        prefix = try service.removeProgram(id: first.id, from: scan.prefix)
        let menu = prefix.driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs")
        sandbox.write(LinkBuilder.make(target: #"C:\Program Files\Game\game.exe"#), to: menu.appendingPathComponent("Game.lnk"))
        let afterExit = try service.importDiscoveredPrograms(into: prefix, includeSteamManifests: false)
        XCTAssertEqual(afterExit.prefix.metadata.programs.map(\.name), ["High Tide", "Steam", "Game"])

        let command = try Program.command(#""C:\Program Files (x86)\Steam\steam.exe" -applaunch 420001"#, in: afterExit.prefix)
        prefix = try service.addProgram(command, to: afterExit.prefix)
        XCTAssertEqual(try service.importDiscoveredPrograms(into: prefix).added, 1)
        let saved = try XCTUnwrap(service.prefixes.load(directory: prefix.directory))
        XCTAssertEqual(saved.program(id: command.id), command)
        let restored = try XCTUnwrap(saved.metadata.programs.first { $0.name == "Deep Sea" })
        XCTAssertFalse(restored.isCommand)
        XCTAssertEqual(restored.arguments, first.arguments)
    }

    func testAutomaticDiscoveryExpandsSteamShortcutAndKeepsEditsOnRescan() throws {
        let sandbox = Sandbox()
        let (service, runner, runtime) = makeService(sandbox)
        let bottle = try makeSteamBottle(sandbox)
        let menu = bottle.driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs")
        let link = LinkBuilder.make(target: #"%ProgramFiles(x86)%/Steam/STEAM.EXE"#,
                                    workingDirectory: #"%ProgramFiles(x86)%/Steam"#,
                                    arguments: "-applaunch 420001", icon: #"C:\Game\sea.ico"#)
        sandbox.write(link, to: menu.appendingPathComponent("Sea.lnk"))
        let prefix = Prefix(metadata: PrefixMetadata(name: "Games", runtimeID: runtime.id), directory: bottle.directory)
        let scan = try service.importDiscoveredPrograms(into: prefix, includeSteamManifests: false)
        XCTAssertEqual(scan.added, 1)
        let game = try XCTUnwrap(scan.prefix.metadata.programs.first)
        XCTAssertEqual(game.windowsPath, SteamRun.helperWindowsPath)
        XCTAssertEqual(game.iconPath, #"C:\Game\sea.ico"#)
        try service.launch(programID: game.id, in: scan.prefix)
        XCTAssertEqual(runner.started.last?.plan.arguments, [SteamRun.helperWindowsPath, "-applaunch", "420001"])
        XCTAssertEqual(runner.started.last?.plan.workingDirectory?.path,
                       bottle.directory.appendingPathComponent(SteamRun.steamFolderInPrefix).path)

        var edited = scan.prefix
        edited.metadata.programs[0].name = "My Sea"
        edited.metadata.programs[0].arguments.append("-windowed")
        try service.prefixes.save(edited)
        let rescan = try service.importDiscoveredPrograms(into: edited)
        XCTAssertEqual(rescan.added, 1, "only the other manifest is new")
        XCTAssertEqual(rescan.prefix.program(id: game.id), edited.metadata.programs[0])
    }

    func testImportKeepsDistinctSteamShortcutsInsteadOfAddingAManifestDuplicate() throws {
        let sandbox = Sandbox()
        let (service, _, runtime) = makeService(sandbox)
        let bottle = try makeSteamBottle(sandbox)
        let menu = bottle.driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs")
        let steam = SteamRun.helperWindowsPath
        sandbox.write(LinkBuilder.make(target: steam), to: menu.appendingPathComponent("Steam.lnk"))
        sandbox.write(LinkBuilder.make(target: steam, arguments: #"-APPLAUNCH "420001" -vr"#, icon: #"C:\Game\vr.ico"#),
                      to: menu.appendingPathComponent("Sea VR.lnk"))
        sandbox.write(LinkBuilder.make(target: steam, arguments: "-applaunch 420001 -windowed"),
                      to: menu.appendingPathComponent("Sea Window.lnk"))
        sandbox.write(LinkBuilder.make(target: #"C:\Tools\Launcher.exe"#, arguments: "-applaunch 420002"),
                      to: menu.appendingPathComponent("Other.lnk"))
        let prefix = try service.importBottle(bottle, name: "Games", runtime: runtime, userName: "tester")
        let programs = prefix.metadata.programs
        XCTAssertEqual(programs.map(\.name), ["High Tide", "Other", "Sea VR", "Sea Window", "Steam"])
        let vr = try XCTUnwrap(programs.first { $0.name == "Sea VR" })
        XCTAssertEqual(vr.arguments, ["-APPLAUNCH", "420001", "-vr"])
        XCTAssertEqual(vr.iconPath, #"C:\Game\vr.ico"#)
        XCTAssertEqual(try service.importDiscoveredPrograms(into: prefix).added, 0)
    }

    func testSearchIgnoresWindowsSteamManifestsInASteamPlayPrefix() throws {
        let sandbox = Sandbox()
        let (service, _, runtime) = makeService(sandbox)
        let bottle = try makeSteamBottle(sandbox)
        var prefix = Prefix(metadata: PrefixMetadata(name: "Steam Play", runtimeID: runtime.id), directory: bottle.directory)
        prefix.metadata.steamAppID = "420001"
        XCTAssertEqual(try service.importDiscoveredPrograms(into: prefix).added, 0)
    }

    func testRefusals() throws {
        let sandbox = Sandbox()
        var (service, runner, runtime) = makeService(sandbox)
        let old = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox, name: "Old", arch: "win32")))
        XCTAssertThrowsError(try service.importBottle(old, name: "Old", runtime: runtime)) {
            XCTAssertEqual($0.localizedDescription, tr("bottle.err_32bit", "Old"))
        }
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        service.findProcesses = { $0 == bottle.directory ? [4242] : [] }
        XCTAssertThrowsError(try service.importBottle(bottle, name: "Game", runtime: runtime)) {
            XCTAssertEqual($0.localizedDescription, tr("bottle.err_running", "Game Bottle"))
        }
        XCTAssertTrue(runner.ran.isEmpty)
        XCTAssertTrue(service.prefixes.list().isEmpty)
    }

    func testAFailedUpdateLeavesNoPrefixBehind() throws {
        let sandbox = Sandbox()
        let (service, runner, runtime) = makeService(sandbox)
        runner.status = { _ in 1 }
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        let before = contents(of: bottle.directory)
        XCTAssertThrowsError(try service.importBottle(bottle, name: "Game", runtime: runtime, userName: "tester"))
        XCTAssertTrue(service.prefixes.list().isEmpty)
        XCTAssertEqual(contents(of: bottle.directory), before)
    }

    func testACancelledCopyLeavesNoPrefixBehind() throws {
        let sandbox = Sandbox()
        let (service, _, runtime) = makeService(sandbox)
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        let progress = CopyProgress()
        progress.cancel()
        XCTAssertThrowsError(try service.importBottle(bottle, name: "Game", runtime: runtime, progress: progress)) {
            XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage)
        }
        XCTAssertTrue(service.prefixes.list().isEmpty)
    }

    /// With a real bottle and a real runtime: FINEWINE_TEST_BOTTLE and FINEWINE_TEST_RUNTIME
    /// name them. The bottle is only read; the prefix is made in a temporary folder.
    func testRealBottleWithRealRuntime() throws {
        let env = ProcessInfo.processInfo.environment
        guard let bottlePath = env["FINEWINE_TEST_BOTTLE"], let runtimePath = env["FINEWINE_TEST_RUNTIME"] else {
            throw XCTSkip("set FINEWINE_TEST_BOTTLE and FINEWINE_TEST_RUNTIME to run this")
        }
        let sandbox = Sandbox()
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: URL(fileURLWithPath: runtimePath, isDirectory: true))
        let service = PrefixService(paths: sandbox.paths, runtimes: store)
        let runtime = try XCTUnwrap(store.bundled)
        let bottle = try XCTUnwrap(CrossOverBottle.read(URL(fileURLWithPath: bottlePath, isDirectory: true)))
        let prefix = try service.importBottle(bottle, name: "Imported", runtime: runtime)
        defer { _ = try? service.runner.run(try service.planner(for: prefix).killPlan()) }

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: prefix.directory.appendingPathComponent("drive_c/windows/system32/xtajit64.dll").path))
        XCTAssertTrue(fm.fileExists(atPath: prefix.directory.appendingPathComponent("drive_c/users/\(NSUserName())/AppData").path))
        print("imported programs:", prefix.metadata.programs.map(\.name))
        // a 64-bit program runs in it
        let plan = try service.planner(for: prefix).plan(for: .cmd)
        var echo = plan
        echo.arguments = ["cmd", "/c", "echo", "imported-ok"]
        let result = try service.runner.run(echo)
        XCTAssertTrue(result.output.contains("imported-ok"), result.output)
    }

    /// An imported bottle is not a new prefix: on macOS 26, with a runtime that has
    /// KosmicKrisp, it keeps MoltenVK and Wine's vkd3d.
    func testAnImportedBottleKeepsMoltenVKOnMacOS26() throws {
        let sandbox = Sandbox()
        let runner = RecordingRunner()
        var service = PrefixService(paths: sandbox.paths, runner: runner, runtimes: RuntimeStore(paths: sandbox.paths, bundledRoot: nil))
        service.findProcesses = { _ in [] }
        service.macOSMajorVersion = 26
        let root = sandbox.makeRuntime(manifest: RuntimeManifest(
            id: "kk", name: "KK", version: "1", wineVersion: "11.21",
            graphics: [WineRuntime.kosmicKrispKey: GraphicsBackendSpec(dllPath: "lib/kosmickrisp", overrides: [:]),
                       WineRuntime.vkd3dProtonKey: GraphicsBackendSpec(dllPath: "lib/vkd3d-proton", overrides: [:])]))
        sandbox.write("dylib", to: root.appendingPathComponent("lib/kosmickrisp/libvulkan_kosmickrisp.dylib"))
        for dll in WineRuntime.vkd3dProtonFiles { sandbox.write("MZ", to: root.appendingPathComponent("lib/vkd3d-proton/\(dll)")) }
        let runtime = try service.runtimes.installManaged(from: root)
        XCTAssertTrue(runtime.offers(.kosmickrisp, macOSMajorVersion: 26))
        let bottle = try XCTUnwrap(CrossOverBottle.read(makeBottle(sandbox)))
        let prefix = try service.importBottle(bottle, name: "Game", runtime: runtime, userName: "tester")
        let stored = try XCTUnwrap(service.prefixes.load(directory: prefix.directory)).metadata.settings
        XCTAssertEqual(stored.vulkanDriver, .moltenvk)
        XCTAssertEqual(stored.direct3D12Backend, .vkd3d)
    }
}
