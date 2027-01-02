// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXBottleImportTests: XCTestCase {
    let box = Sandbox()
    private let fm = FileManager.default
    private var donor: URL { box.root.appendingPathComponent("Bottles/Original", isDirectory: true) }
    private var source: URL { donor.appendingPathComponent("drive_c/Program Files/示例 App", isDirectory: true) }
    private var app: URL { source.appendingPathComponent("Bin/Run Me.exe") }
    private var states: URL { box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath) }
    private var config: URL { donor.appendingPathComponent("cxbottle.conf") }
    private var saves: URL { donor.appendingPathComponent("drive_c/users/crossover/Saved Games/Example", isDirectory: true) }

    private func hello(_ features: [String] = []) -> RunnerHello {
        RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1", "fex.registry.v1"] + features)
    }

    private var basic: BottleImportSettings.Support { BottleImportSettings.Support(fex: hello())! }
    private var supported: BottleImportSettings.Support {
        BottleImportSettings.Support(fex: hello(["fex.sync-mode.v1", "fex.display.v1", "fex.metal-hud.v1",
                                                "fex.metalfx.v1", "fex.mesa-graphics.v1"]))!
    }

    private func makeService(runner: RecordingRunner = RecordingRunner()) -> PrefixService {
        let volumes = FakeVolumes()
        let runtimes = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: volumes)
        var service = PrefixService(paths: box.paths, runner: runner, runtimes: runtimes, volumes: volumes)
        service.findProcesses = { _ in [] }
        return service
    }

    private func driveC(_ prefix: Prefix) -> URL {
        states.appendingPathComponent(prefix.id.uuidString.lowercased()).appendingPathComponent("home/prefix/drive_c")
    }

    private func image(machine: Int = 0x8664) -> Data {
        var data = Data(count: 1024)
        func put(_ offset: Int, _ value: Int) { data.replaceSubrange(offset..<(offset + 2), with: Bytes.le16(value)) }
        put(0, 0x5a4d); put(60, 64); put(64, 0x4550)
        put(68, machine); put(70, 1); put(84, 240); put(86, 2)
        put(88, 0x20b); put(148, 512); put(340, 4096); put(344, 512); put(348, 512)
        return data
    }

    private func fixture() throws -> FEXBottleProgram {
        box.write(image(), to: app)
        box.write("portable", to: source.appendingPathComponent("Data/file.txt"))
        box.write("other app", to: donor.appendingPathComponent("drive_c/Program Files/Other/game.exe"))
        box.write("private", to: donor.appendingPathComponent("drive_c/users/crossover/Documents/private.txt"))
        box.write("wrong system files", to: donor.appendingPathComponent("drive_c/windows/system32/kernel32.dll"))
        box.write("WINE REGISTRY Version 2\n\n#arch=win64\n", to: donor.appendingPathComponent("system.reg"))
        box.write("WINE REGISTRY Version 2\n#arch=win64\n[Software\\\\Wine] 0\n\"Version\"=\"win10\"\n"
                  + "[Environment] 0\n\"USERDATA\"=\"private\"\n", to: donor.appendingPathComponent("user.reg"))
        box.write("[EnvironmentVariables]\n\"WINEDEBUG\"=\"+all\"\n", to: donor.appendingPathComponent("cxbottle.conf"))
        let bottle = try XCTUnwrap(CrossOverBottle.read(donor))
        return try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: app))
    }

    private func store(free: Int64 = 1 << 35) throws -> PrefixStore {
        var store = PrefixStore(paths: box.paths, volumes: FakeVolumes())
        store.fexSnapshotStates = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false) { _ in free }
        return store
    }

    private func assertNoCopy(file: StaticString = #filePath, line: UInt = #line) throws {
        for url in [box.paths.prefixes, states] where fm.fileExists(atPath: url.path) {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: url.path), [], file: file, line: line)
        }
    }

    func testBottleDiscoveryOffersManualEquivalentChoicesNotWholeLibraries() throws {
        let first = try fixture(), bottle = first.bottle
        let title = bottle.driveC.appendingPathComponent("Program Files (x86)/Steam/steamapps/common/Example")
        let game = title.appendingPathComponent("Example/Binaries/Win64/Play.EXE")
        let editor = bottle.driveC.appendingPathComponent("Games/Vendor/Tools/bin64/Edit.exe")
        let custom = bottle.driveC.appendingPathComponent("Custom/Portable/Tool.exe")
        for file in [game, editor, custom] { box.write(image(), to: file) }
        let found = DarwinFEXPrograms.scan(in: bottle)
        XCTAssertEqual(found.count, 3)
        XCTAssertTrue(found.contains(first))
        XCTAssertTrue(found.contains(try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: editor))))
        let manual = try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: game))
        let selected = try XCTUnwrap(found.first { $0 == manual })
        XCTAssertEqual(selected.folder.path, title.path)
        XCTAssertEqual(selected.windowsPath, #"C:\Program Files (x86)\Steam\steamapps\common\Example\Example\Binaries\Win64\Play.EXE"#)
        XCTAssertNotNil(FEXBottleProgram(bottle: bottle, executable: custom), "Other roots remain manual-only")
        XCTAssertEqual(DarwinFEXPrograms.scan(in: bottle), found)
        try assertNoCopy()
    }

    func testBottleDiscoveryDeduplicatesDarwinAliasesButNotReplacedFiles() throws {
        let first = try fixture(), bottle = first.bottle, store = try store()
        let path = try DarwinFEXLocalDirectory.path(app)
        let physical = URL(fileURLWithPath: path, isDirectory: false)
        let selected = try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: physical))
        let scanned = try XCTUnwrap(DarwinFEXPrograms.scan(in: bottle).first)
        XCTAssertEqual(selected, scanned)
        XCTAssertEqual(selected.executable, scanned.executable)
        XCTAssertTrue(selected.hasSameDestination(as: scanned))
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            let alias = URL(fileURLWithPath: String(path.dropFirst("/private".count)), isDirectory: false)
            XCTAssertNotEqual(physical, alias)
            let choice = try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: alias))
            XCTAssertEqual(choice, selected)
            XCTAssertEqual(choice.executable, selected.executable)
        }
        XCTAssertThrowsError(try store.importFEXBottlePrograms([selected, scanned], name: "Twice", support: basic,
                                                               progress: CopyProgress()) {})
        try fm.moveItem(at: app, to: box.root.appendingPathComponent("Previous.exe"))
        box.write(image(), to: app)
        let replacement = try XCTUnwrap(DarwinFEXPrograms.scan(in: bottle).first)
        XCTAssertTrue(selected.hasSameDestination(as: replacement))
        XCTAssertNotEqual(selected, replacement)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([selected], name: "Stale", support: basic,
                                                               progress: CopyProgress()) {})
        try assertNoCopy()
    }

    func testBottleDiscoveryDoesNotOfferProfilesSystemHelpersLinksOrUnusableImages() throws {
        let first = try fixture(), bottle = first.bottle
        for path in ["windows/Tools/Run.exe", "users/crossover/Desktop/App/Run.exe", "ProgramData/Other/Run.exe",
                     "Program Files/Common Files/Shared/Run.exe", "Program Files/Studio/System32/App.exe",
                     "Program Files/Steam/steamapps/downloading/Title/Run.exe", "Program Files/Steam/userdata/App/Run.exe",
                     "Games/Direct.exe", "Games/.Hidden/Run.exe", "Games/Tools/Redist/Extras/Run.exe",
                     "Games/App/Setup.exe", "Games/App/unins000.exe", "Games/App/REGEDIT.exe", "Games/App/ClientService.exe",
                     "Games/App/User Data/Helper.exe", "Games/Mac.app/Contents/Tool.exe", "Games/App/UnityCrashHandler64.exe",
                     "Games/App/Uninstall Me.exe", "Games/App/One/Two/Three/Four/Five/Six/Seven/Deep.exe"] {
            box.write(image(), to: bottle.driveC.appendingPathComponent(path))
        }
        let tools = bottle.driveC.appendingPathComponent("Games/Tools")
        for machine in [0xaa64, 0x14c] { box.write(image(machine: machine), to: tools.appendingPathComponent("\(machine).exe")) }
        let writable = tools.appendingPathComponent("Writable.exe")
        box.write(image(), to: writable)
        XCTAssertEqual(chmod(writable.path, 0o666), 0)
        let outside = box.root.appendingPathComponent("Outside/Other.exe")
        box.write(image(), to: outside)
        try fm.createSymbolicLink(at: tools.appendingPathComponent("File.exe"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: tools.appendingPathComponent("Folder"), withDestinationURL: outside.deletingLastPathComponent())
        try fm.linkItem(at: outside, to: tools.appendingPathComponent("Hard.exe"))
        XCTAssertEqual(mkfifo(tools.appendingPathComponent("Pipe.exe").path, 0o600), 0)
        XCTAssertEqual(DarwinFEXPrograms.scan(in: bottle), [first])
        box.write("WINE REGISTRY Version 2\n#arch=win32\n", to: donor.appendingPathComponent("system.reg"))
        XCTAssertTrue(DarwinFEXPrograms.scan(in: bottle).isEmpty)
        try assertNoCopy()
    }

    func testDiscoveredSelectionReloadsAsAnIndependentGuestEntryWithoutImplicitData() throws {
        let first = try fixture(), bottle = first.bottle, store = try store()
        box.write(image(), to: bottle.driveC.appendingPathComponent("Games/Other/Not Selected.exe"))
        box.write("private", to: saves.appendingPathComponent("slot.sav"))
        box.write(LinkBuilder.make(target: first.windowsPath, workingDirectory: #"Z:\Host"#, arguments: "--ignored",
                                   unicodeLinkInfo: true), to: bottle.driveC.appendingPathComponent("users/crossover/Desktop/Link.lnk"))
        let offers = DarwinFEXPrograms.scan(in: bottle)
        XCTAssertEqual(offers.count, 2)
        let chosen = try XCTUnwrap(offers.first { $0 == first })
        XCTAssertEqual(try DarwinFEXLocalDirectory.path(chosen.executable), try DarwinFEXLocalDirectory.path(app))
        let copy = try store.importFEXBottlePrograms([chosen], name: "Selected", support: basic, progress: CopyProgress()) {}
        try fm.removeItem(at: donor)
        let reloaded = try XCTUnwrap(store.load(directory: copy.directory))
        XCTAssertEqual(reloaded.metadata.programs.map(\.windowsPath), [first.windowsPath])
        let program = try XCTUnwrap(reloaded.metadata.programs.first)
        XCTAssertEqual(program.workingDirectory, #"C:\Program Files\示例 App\Bin"#)
        XCTAssertEqual(program.arguments, [])
        XCTAssertNil(program.runnerKey)
        XCTAssertNil(program.shortcutPath)
        let drive = DarwinFEXDrive(environment: [:], home: box.root, isolated: false)
        let file = try XCTUnwrap(drive.executableURL(for: program, in: reloaded))
        XCTAssertEqual(drive.windowsPath(for: file, in: reloaded), first.windowsPath)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: driveC(reloaded).path), ["Program Files"])
    }

    func testBottleDiscoveryIsBoundedAndDoesNotBypassImportRevalidation() throws {
        let bottle = try fixture().bottle, store = try store()
        for index in 0...FEXBottleProgram.selectionLimit {
            box.write(image(), to: bottle.driveC.appendingPathComponent("Games/Title/Play\(index).exe"))
        }
        let found = DarwinFEXPrograms.scan(in: bottle)
        XCTAssertEqual(found.count, FEXBottleProgram.selectionLimit)
        XCTAssertEqual(DarwinFEXPrograms.scan(in: bottle), found)
        let chosen = try XCTUnwrap(found.first)
        try fm.moveItem(at: chosen.executable, to: box.root.appendingPathComponent("Old.exe"))
        box.write(image(), to: chosen.executable)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([chosen], name: "Stale", support: basic, progress: CopyProgress()) {})
        try assertNoCopy()
    }

    func testOnlyExplicitPortableProgramAndVersionAreCopiedToFreshGuest() throws {
        let program = try fixture(), store = try store(), progress = CopyProgress()
        let original = try Data(contentsOf: donor.appendingPathComponent("user.reg"))
        let devices = donor.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: devices.appendingPathComponent("z:"), withDestinationURL: box.root)
        XCTAssertEqual(try DarwinFEXLocalDirectory.path(program.folder), try DarwinFEXLocalDirectory.path(source))
        let copy = try store.importFEXBottlePrograms([program], name: " 新容器 ", support: basic, progress: progress) {}
        XCTAssertEqual(copy.name, "新容器")
        XCTAssertEqual(copy.place, .thisMac)
        XCTAssertEqual(copy.metadata, store.load(directory: copy.directory)?.metadata)
        XCTAssertTrue(FEXProgramDraft.supports(copy.metadata))
        XCTAssertEqual(copy.metadata.settings.windowsVersion, .win10)
        XCTAssertEqual(copy.metadata.settings.environment, [])
        XCTAssertTrue(copy.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertNil(copy.metadata.appliedSettings)
        let selected = try XCTUnwrap(copy.metadata.programs.first)
        XCTAssertEqual(selected.windowsPath, #"C:\Program Files\示例 App\Bin\Run Me.exe"#)
        XCTAssertEqual(selected.workingDirectory, #"C:\Program Files\示例 App\Bin"#)
        XCTAssertNil(selected.runnerKey)
        XCTAssertNil(selected.shortcutPath)
        XCTAssertEqual(progress.copiedBytes, 1024 + 8)
        XCTAssertEqual(progress.totalBytes, progress.copiedBytes)
        let uuid = states.appendingPathComponent(copy.id.uuidString.lowercased()), guest = uuid.appendingPathComponent("home/prefix")
        XCTAssertEqual(try Data(contentsOf: uuid.appendingPathComponent("runner.owner")), Data(try DarwinFEXLocalDirectory.path(copy.directory).utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copy.directory.path), [PrefixStore.metadataName])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.path), ["drive_c"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.appendingPathComponent("drive_c").path), ["Program Files"])
        let apps = guest.appendingPathComponent("drive_c/Program Files")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: apps.path), ["示例 App"])
        let copied = apps.appendingPathComponent("示例 App/Data/file.txt")
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), "portable")
        try Data("changed".utf8).write(to: copied)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("Data/file.txt"), encoding: .utf8), "portable")
        XCTAssertEqual(try Data(contentsOf: donor.appendingPathComponent("user.reg")), original)
        let drive = DarwinFEXDrive(environment: [:], home: box.root, isolated: false)
        XCTAssertEqual(drive.executableURL(for: selected, in: copy)?.lastPathComponent, "Run Me.exe")
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: copy.name, support: basic, progress: CopyProgress()) {})
        XCTAssertEqual(store.list().map(\.id), [copy.id])
    }

    func testNoOtherPrefixOrUserOrSystemFolderCanBecomeAPortableProgram() throws {
        let program = try fixture()
        for name in ["windows/Setup.exe", "Users/Example/tool.exe", "ProgramData/App/tool.exe", "root.exe", "Games/test.exe",
                     "Program Files/App.exe", "Program Files/Common Files/helper.exe", "FineWineInput/Tool.exe"] {
            let file = program.bottle.driveC.appendingPathComponent(name)
            box.write(image(), to: file)
            XCTAssertNil(FEXBottleProgram(bottle: program.bottle, executable: file), name)
        }
        let outside = box.root.appendingPathComponent("other/Run.exe")
        box.write(image(), to: outside)
        XCTAssertNil(FEXBottleProgram(bottle: program.bottle, executable: outside))
        for machine in [0xaa64, 0x014c] {
            box.write(image(machine: machine), to: app)
            XCTAssertNil(FEXBottleProgram(bottle: program.bottle, executable: app))
        }
        box.write(image(), to: app)
        box.write("{}", to: donor.appendingPathComponent(PrefixStore.metadataName))
        XCTAssertNil(FEXBottleProgram(bottle: program.bottle, executable: app))
        try assertNoCopy()
    }

    func testVendorDirectoryAndSiblingProgramsStayOutsideTheSelection() throws {
        let program = try fixture(), store = try store()
        let exe = source.appendingPathComponent("Titles/One/Binaries/Win64/Title.exe")
        box.write(image(), to: exe)
        box.write("not selected", to: source.appendingPathComponent("Titles/Two/other"))
        let choice = try XCTUnwrap(FEXBottleProgram(bottle: program.bottle, executable: exe))
        XCTAssertEqual(choice.folder.lastPathComponent, "One")
        let copy = try store.importFEXBottlePrograms([choice], name: "Title", support: basic, progress: CopyProgress()) {}
        let apps = states.appendingPathComponent(copy.id.uuidString.lowercased())
            .appendingPathComponent("home/prefix/drive_c/Program Files/示例 App")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: apps.path), ["Titles"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: apps.appendingPathComponent("Titles").path), ["One"])
    }

    func testADeepExecutableInACommonLibraryGetsItsTitleNotTheClientOrOtherTitles() throws {
        let bottle = try fixture().bottle, store = try store()
        let library = bottle.driveC.appendingPathComponent("Program Files (x86)/Library")
        let title = library.appendingPathComponent("steamapps/common/Test Title")
        let exe = title.appendingPathComponent("Release/Binaries/Win64/Title.exe")
        box.write(image(), to: exe)
        box.write("content", to: title.appendingPathComponent("Content/asset.dat"))
        box.write("sibling", to: library.appendingPathComponent("steamapps/common/Other/notes.txt"))
        box.write("private", to: library.appendingPathComponent("userdata/one.txt"))
        let choice = try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: exe))
        XCTAssertEqual(choice.folder.path, title.path)
        for path in ["steamapps/common/Game.exe", "steamapps/downloads/ID/Copy.exe", "steamapps/common/Steamworks Shared/Setup.exe"] {
            let file = library.appendingPathComponent(path)
            box.write(image(), to: file)
            XCTAssertNil(FEXBottleProgram(bottle: bottle, executable: file), path)
        }
        let launcher = library.appendingPathComponent("Client.exe")
        box.write(image(), to: launcher)
        let client = try XCTUnwrap(FEXBottleProgram(bottle: bottle, executable: launcher))
        XCTAssertThrowsError(try store.importFEXBottlePrograms([client], name: "Client", support: basic, progress: CopyProgress()) {})
        try assertNoCopy()
        let copy = try store.importFEXBottlePrograms([choice], name: "One", support: basic, progress: CopyProgress()) {}
        let copied = driveC(copy).appendingPathComponent("Program Files (x86)/Library")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copied.path), ["steamapps"])
        let common = copied.appendingPathComponent("steamapps/common")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: common.path), ["Test Title"])
        XCTAssertEqual(try Data(contentsOf: common.appendingPathComponent("Test Title/Content/asset.dat")), Data("content".utf8))
    }

    func testMultipleProgramsShareOverlappingTreesWithoutCopyingTheLibrary() throws {
        let first = try fixture(), store = try store(), progress = CopyProgress()
        let other = first.bottle.driveC.appendingPathComponent("Games/Studio/Second/Binaries/Win64/Play.exe")
        let files = [source.appendingPathComponent("Bin/Editor.exe"), source.appendingPathComponent("Tools/View.exe"), other]
        let programs = try [first] + files.map { file in
            box.write(image(), to: file)
            return try XCTUnwrap(FEXBottleProgram(bottle: first.bottle, executable: file))
        }
        box.write("asset", to: first.bottle.driveC.appendingPathComponent("Games/Studio/Second/Content/map.bin"))
        box.write("private", to: first.bottle.driveC.appendingPathComponent("Games/Studio/Unselected/file"))
        box.write(image(), to: source.appendingPathComponent("Bin/Unlisted.exe"))
        let size: Int64 = 5 * 1024 + 8 + 5
        let full = try self.store(free: PrefixStore.minimumFreeBytes + size - 1)
        XCTAssertThrowsError(try full.importFEXBottlePrograms(programs, name: "All", support: basic, progress: progress) {})
        try assertNoCopy()
        let copy = try store.importFEXBottlePrograms(programs, name: "All", support: basic, progress: progress) {}
        XCTAssertEqual(store.list().map(\.id), [copy.id])
        XCTAssertEqual(progress.copiedBytes, size)
        XCTAssertEqual(progress.totalBytes, size)
        XCTAssertEqual(copy.metadata.programs.map(\.windowsPath), [
            #"C:\Program Files\示例 App\Bin\Run Me.exe"#, #"C:\Program Files\示例 App\Bin\Editor.exe"#,
            #"C:\Program Files\示例 App\Tools\View.exe"#, #"C:\Games\Studio\Second\Binaries\Win64\Play.exe"#
        ])
        let drive = DarwinFEXDrive(environment: [:], home: box.root, isolated: false)
        for program in copy.metadata.programs {
            XCTAssertNotNil(drive.executableURL(for: program, in: copy))
            XCTAssertEqual(program.arguments, [])
            XCTAssertEqual(program.environment, [])
            XCTAssertNil(program.runnerKey)
            XCTAssertNil(program.shortcutPath)
        }
        let studio = driveC(copy).appendingPathComponent("Games/Studio")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: studio.path), ["Second"])
        XCTAssertEqual(try Data(contentsOf: studio.appendingPathComponent("Second/Content/map.bin")), Data("asset".utf8))
    }

    func testOnlyExplicitDataFoldersAreRebasedToThePrivateGuestUser() throws {
        let program = try fixture(), store = try store(), progress = CopyProgress()
        let user = program.bottle.driveC.appendingPathComponent("users/crossover")
        let paths = ["Saved Games/Example", "Documents/My Games/Title", "AppData/Local/Studio/Title",
                     "AppData/LocalLow/Studio", "AppData/Roaming/Example"]
        let folders = try paths.map { path in
            let source = user.appendingPathComponent(path, isDirectory: true)
            box.write("save", to: source.appendingPathComponent("Slots/1.sav"))
            return try XCTUnwrap(FEXBottleDataFolder(bottle: program.bottle, folder: source))
        }
        box.write("not selected", to: user.appendingPathComponent("Saved Games/Other/2.sav"))
        box.write("not selected", to: user.appendingPathComponent("AppData/Local/Studio/Other/settings.ini"))
        let nested = try XCTUnwrap(FEXBottleDataFolder(bottle: program.bottle, folder: saves.appendingPathComponent("Slots")))
        let copy = try store.importFEXBottlePrograms([program], dataFolders: [nested] + folders, name: "Saves",
                                                     support: basic, progress: progress) {}
        let guest = driveC(copy).appendingPathComponent("users/user")
        XCTAssertTrue(copy.metadata.settings.keepsFEXDownloadsPrivate)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.deletingLastPathComponent().path), ["user"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.appendingPathComponent("Documents").path), ["My Games"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.appendingPathComponent("Saved Games").path), ["Example"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: guest.appendingPathComponent("AppData/Local/Studio").path), ["Title"])
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: guest.appendingPathComponent(path + "/Slots/1.sav")), Data("save".utf8))
        }
        XCTAssertEqual(progress.copiedBytes, 1024 + 8 + 4 * Int64(paths.count))
        XCTAssertEqual(copy.metadata.programs.count, 1)
        XCTAssertFalse(String(decoding: try PrefixStore.encoder.encode(copy.metadata), as: UTF8.self).contains("crossover"))
    }

    func testNoProfileRootsSystemDataScriptsOrLinks() throws {
        let program = try fixture(), store = try store(), c = program.bottle.driveC
        for path in ["users", "users/crossover", "users/crossover/Documents", "users/crossover/Documents/My Games",
                     "users/crossover/Saved Games", "users/crossover/Downloads/Example", "users/crossover/Desktop/Game",
                     "users/other/Saved Games/Title", "users/crossover/AppData/Local", "users/crossover/AppData/Local/Temp",
                     "users/crossover/AppData/Roaming/Microsoft/Windows/Start Menu/Programs/Startup",
                     "ProgramData/Title", "windows/system32", "Games", "users/crossover/AppData/Local/Bad. "] {
            let url = c.appendingPathComponent(path, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            XCTAssertNil(FEXBottleDataFolder(bottle: program.bottle, folder: url), path)
        }
        try fm.createDirectory(at: saves, withIntermediateDirectories: true)
        let alias = saves.deletingLastPathComponent().appendingPathComponent("Other")
        try fm.createSymbolicLink(at: alias, withDestinationURL: saves)
        XCTAssertNil(FEXBottleDataFolder(bottle: program.bottle, folder: alias))
        for name in ["Run.EXE", "Game.dll", "Start.CMD", "service.reg", "Start.lnk", "file:stream.dat", "sub/External.sav"] {
            let url = saves.appendingPathComponent(name)
            if name.contains("External") {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: url, withDestinationURL: donor.appendingPathComponent("user.reg"))
            } else { box.write("dummy", to: url) }
            let data = try XCTUnwrap(FEXBottleDataFolder(bottle: program.bottle, folder: saves))
            XCTAssertThrowsError(try store.importFEXBottlePrograms([program], dataFolders: [data], name: "No",
                                                                   support: supported, progress: CopyProgress()) {}, name)
            try fm.removeItem(at: url)
        }
        for name in ["Install.bat", "Run.PS1", "Service.reg", "External.url", "Start.lnk", "Other.command", "dosdevices/z"] {
            let url = source.appendingPathComponent(name)
            box.write("dummy", to: url)
            XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "No", support: basic, progress: CopyProgress()) {}, name)
            try fm.removeItem(at: url)
        }
        try assertNoCopy()
    }

    func testStagedDataRejectsRenamedScriptsAndPEsAndNeverCarriesHostExecuteBits() throws {
        let program = try fixture(), store = try store(), slot = saves.appendingPathComponent("state.dat")
        for bad in [image(), Data("#!/bin/sh\nexit 1\n".utf8)] {
            box.write(bad, to: slot)
            let folder = try XCTUnwrap(FEXBottleDataFolder(bottle: program.bottle, folder: saves))
            XCTAssertThrowsError(try store.importFEXBottlePrograms([program], dataFolders: [folder], name: "No",
                                                                   support: basic, progress: CopyProgress()) {})
            try assertNoCopy()
        }
        let plain = source.appendingPathComponent("Data/asset.bin")
        box.write("#!/bin/bash", to: plain)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "No", support: basic, progress: CopyProgress()) {})
        try assertNoCopy()
        box.write("asset", to: plain)
        XCTAssertEqual(chmod(plain.path, 0o755), 0)
        let copy = try store.importFEXBottlePrograms([program], name: "Private", support: basic, progress: CopyProgress()) {}
        let copied = driveC(copy).appendingPathComponent("Program Files/示例 App/Data/asset.bin")
        XCTAssertEqual(try fm.attributesOfItem(atPath: copied.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try fm.attributesOfItem(atPath: plain.path)[.posixPermissions] as? Int, 0o755)
    }

    func testMixedOrChangedSelectionsAbortBothRoots() throws {
        let first = try fixture(), store = try store()
        let other = donor.deletingLastPathComponent().appendingPathComponent("Other")
        try fm.copyItem(at: donor, to: other)
        let otherBottle = try XCTUnwrap(CrossOverBottle.read(other))
        let foreign = try XCTUnwrap(FEXBottleProgram(bottle: otherBottle, executable:
            otherBottle.driveC.appendingPathComponent("Program Files/示例 App/Bin/Run Me.exe")))
        for list in [[], [first, foreign], [first, first]] {
            XCTAssertThrowsError(try store.importFEXBottlePrograms(list, name: "New", support: basic, progress: CopyProgress()) {})
        }
        let second = first.bottle.driveC.appendingPathComponent("Games/Other/Second.exe")
        box.write(image(), to: second)
        let programs = try [first, XCTUnwrap(FEXBottleProgram(bottle: first.bottle, executable: second))]
        let slot = saves.appendingPathComponent("one.sav")
        box.write("old", to: slot)
        let data = try XCTUnwrap(FEXBottleDataFolder(bottle: first.bottle, folder: saves))
        XCTAssertThrowsError(try store.importFEXBottlePrograms(programs, dataFolders: [data], name: "New",
                                                               support: basic, progress: CopyProgress()) {
            self.box.write("new", to: slot)
        })
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottlePrograms(programs, name: "New", support: basic, progress: CopyProgress()) {
            try self.fm.removeItem(at: second)
            self.box.write(self.image(), to: second)
        })
        try assertNoCopy()
        try fm.moveItem(at: saves, to: saves.deletingLastPathComponent().appendingPathComponent("Previous"))
        box.write("new", to: slot)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([first], dataFolders: [data], name: "New",
                                                               support: basic, progress: CopyProgress()) {})
        try assertNoCopy()
    }

    func testRefuseReplacedSourceAndUnverifiedBottleArchitecture() throws {
        let store = try store(), program = try fixture()
        try fm.removeItem(at: app)
        box.write(image(), to: app)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "New", support: basic, progress: CopyProgress()) {})
        let replacement = try XCTUnwrap(FEXBottleProgram(bottle: program.bottle, executable: app))
        for header in ["WINE REGISTRY Version 2\n#arch=win32\n", "#unknown\n",
                       "WINE REGISTRY Version 2\n#arch=win32\n#arch=win64\n"] {
            box.write(header, to: donor.appendingPathComponent("system.reg"))
            XCTAssertThrowsError(try store.importFEXBottlePrograms([replacement], name: "New", support: basic, progress: CopyProgress()) {})
        }
        try assertNoCopy()
    }

    func testNoLinksOrSpecialFilesAreFollowed() throws {
        let program = try fixture(), store = try store(), file = source.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: file, withDestinationURL: box.root)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: CopyProgress()) {})
        try fm.removeItem(at: file)
        try fm.linkItem(at: donor.appendingPathComponent("user.reg"), to: file)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: CopyProgress()) {})
        try fm.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: CopyProgress()) {})
        let registry = donor.appendingPathComponent("system.reg")
        try fm.removeItem(at: registry)
        try fm.createSymbolicLink(at: registry, withDestinationURL: app)
        XCTAssertNil(CrossOverBottle.read(donor))
        try assertNoCopy()
    }

    func testCancellationSpaceAndStaleCheckNeverPublishEitherRoot() throws {
        let program = try fixture(), store = try store(), progress = CopyProgress()
        let full = try self.store(free: PrefixStore.minimumFreeBytes + 1000)
        XCTAssertThrowsError(try full.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: progress) {})
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: progress) {
            progress.cancel()
        }) { XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage) }
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: CopyProgress()) {
            self.box.write("changed", to: self.source.appendingPathComponent("Data/file.txt"))
        })
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "Copy", support: basic, progress: CopyProgress()) {
            throw FineWineError("removed")
        })
        try assertNoCopy()
    }

    func testSharedWineAndFEXPreferencesProjectIntoTheLaunchPlanNotTheEnvironment() throws {
        let program = try fixture(), store = try store()
        box.write(#"""
        [Bottle]
        "WINEMSYNC" = "1"
        [EnvironmentVariables]
        "WINEMSYNC" = "0"
        "MTL_HUD_ENABLED" = "1"
        "CX_GRAPHICS_BACKEND" = "dxvk"
        "CX_ACTIVE_GRAPHICS_BACKEND" = "wined3d"
        "FINEWINE_RENDER_SCALE" = "67"
        "D3DM_MAX_FPS" = "120"
        "WINEDEBUG" = "+all"
        "FINEWINE_FEX_DOWNLOADS" = "/private/host"
        "DYLD_INSERT_LIBRARIES" = "/private/host"
        [Launch]
        "Command" = "untrusted"
        """#, to: config)
        box.write(#"""
        WINE REGISTRY Version 2
        #arch=win64
        [Software\\Wine] 0
        "Version"="win10"
        [Software\\Wine\\Mac Driver] 0
        "RetinaMode"="n"
        [Control Panel\\Desktop] 0
        "LogPixels"=dword:00000090
        [Software\\Wine\\DllOverrides] 0
        "untrusted"="native"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Run] 0
        "hook"="untrusted"
        """#, to: donor.appendingPathComponent("user.reg"))
        let copy = try store.importFEXBottlePrograms([program], name: "FEX", support: supported, progress: CopyProgress()) {}
        let settings = copy.metadata.settings
        XCTAssertEqual(settings.windowsVersion, .win10)
        XCTAssertEqual(settings.graphicsBackend, .wined3d)
        XCTAssertEqual(settings.syncMode, .standard)
        XCTAssertTrue(settings.metalHUD)
        XCTAssertFalse(settings.automaticDPI)
        XCTAssertEqual(settings.environment, [])
        XCTAssertEqual(settings.dllOverrides, [])
        let plan = try DarwinFEXPlan(settings: settings, displayScale: 2)
        XCTAssertTrue(plan.keepDownloads)
        XCTAssertFalse(plan.ntSync)
        XCTAssertTrue(plan.metalHUD)
        XCTAssertEqual(plan.dxmt.wineD3D, true)
        XCTAssertFalse(plan.metalFXUpscaling)
        XCTAssertEqual(plan.renderPercent, 67)
        XCTAssertEqual(plan.dpi, 144)
        XCTAssertFalse(plan.retinaMode)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: driveC(copy).deletingLastPathComponent().path), ["drive_c"])
        let text = String(decoding: try PrefixStore.encoder.encode(copy.metadata), as: UTF8.self)
        for field in ["untrusted", "/private/host", "D3DM_MAX_FPS", "WINEDEBUG", "WINEMSYNC"] {
            XCTAssertFalse(text.contains(field), field)
        }

        // The ordinary route uses the same mapping, but retains its existing update flow.
        let runner = RecordingRunner(), service = makeService(runner: runner)
        let wine = box.makeRuntime(manifest: RuntimeManifest(id: "native", name: "Wine", version: "1", wineVersion: "11"))
        let runtime = try service.runtimes.installManaged(from: wine)
        let ordinary = try service.importBottle(program.bottle, name: "Wine", runtime: runtime, userName: "tester")
        XCTAssertEqual(ordinary.metadata.settings, settings)
        XCTAssertNotNil(ordinary.metadata.appliedSettings)
        XCTAssertEqual(runner.ran.first?.arguments, ["wineboot", "--update"])
        XCTAssertNil(copy.metadata.appliedSettings)
    }

    func testEveryOptionalPreferenceRequiresItsOwnRunnerFeature() throws {
        let program = try fixture(), store = try store()
        for invalid in [RunnerHello(protocol: 2, runner: RuntimeStore.fexRunnerID, features: hello().features),
                        RunnerHello(protocol: 1, runner: "other", features: hello().features),
                        RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: ["fex.darwin.v1"])] {
            XCTAssertNil(BottleImportSettings.Support(fex: invalid))
        }
        box.write(#"""
        [EnvironmentVariables]
        "MTL_HUD_ENABLED"="1"
        "WINEMSYNC"="0"
        "CX_GRAPHICS_BACKEND"="wined3d"
        "FINEWINE_METALFX_AUTO"="0"
        """#, to: config)
        let incomplete = try XCTUnwrap(BottleImportSettings.Support(fex: hello(["fex.metal-hud.v1", "fex.metalfx.v1"])))
        let noScreen = try store.importFEXBottlePrograms([program], name: "NoDisplay", support: incomplete, progress: CopyProgress()) {}
        var expected = PrefixSettings()
        expected.windowsVersion = .win10
        XCTAssertEqual(noScreen.metadata.settings, expected)
        let screen = try XCTUnwrap(BottleImportSettings.Support(fex: hello(["fex.display.v1", "fex.sync-mode.v1"])))
        let syncOnly = try store.importFEXBottlePrograms([program], name: "Sync", support: screen, progress: CopyProgress()) {}
        expected.syncMode = .standard
        XCTAssertEqual(syncOnly.metadata.settings, expected)
        let all = try store.importFEXBottlePrograms([program], name: "All", support: supported, progress: CopyProgress()) {}
        expected.metalHUD = true
        expected.graphicsBackend = .wined3d
        expected.metalFXUpscaling = false
        XCTAssertEqual(all.metadata.settings, expected)
    }

    func testUnsupportedBackendsAndUntrustedValuesDoNotBecomeSettings() throws {
        func mapped(_ config: String, support: BottleImportSettings.Support) -> PrefixSettings {
            let input = BottleImportSettings(registry: .init(), configuration: "[EnvironmentVariables]\r\n" + config)
            var settings = PrefixSettings()
            input.applyPreferences(to: &settings, support: support)
            return settings
        }
        let bad = #"""
        "CX_GRAPHICS_BACKEND"="dxvk"
        "MTL_HUD_ENABLED"="1;launch"
        "WINEMSYNC"="false"
        "FINEWINE_RENDER_SCALE"="49"
        "D3DM_ENABLE_METALFX"="0"
        "DXMT_ENABLE_NVEXT"="0"
        [Other]
        "MTL_HUD_ENABLED"="1"
        """#
        XCTAssertEqual(mapped(bad, support: supported), PrefixSettings())
        let d3d = "\"CX_GRAPHICS_BACKEND\"=\"d3dmetal\"\n\"D3DM_ENABLE_METALFX\"=\"0\""
        XCTAssertFalse(mapped(d3d, support: supported).metalFXUpscaling)
        XCTAssertTrue(mapped(d3d, support: basic).metalFXUpscaling)
        XCTAssertEqual(mapped(d3d, support: supported).graphicsBackend, .dxmt)
        let dxmt = "\"CX_GRAPHICS_BACKEND\"=\"dxmt\"\n\"DXMT_ENABLE_NVEXT\"=\"0\""
        XCTAssertEqual(mapped(dxmt, support: supported), PrefixSettings())
        let wine = RuntimeManifest(id: "native", name: "Wine", version: "1", wineVersion: "11",
                                   graphics: ["dxmt": GraphicsBackendSpec(dllPath: "lib/dxmt", overrides: [:]),
                                              "dxvk": GraphicsBackendSpec(dllPath: "lib/dxvk", overrides: [:])])
        let native = BottleImportSettings.Support(wine: WineRuntime(manifest: wine, root: box.root, kind: .managed))
        XCTAssertFalse(mapped(dxmt, support: native).dlssThroughMetalFX)
        XCTAssertEqual(mapped(bad, support: native).graphicsBackend, .dxvk)
    }

    func testUnsafeOrChangedConfigurationNeverPublishes() throws {
        let program = try fixture(), store = try store()
        XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "No", support: supported, progress: CopyProgress()) {
            self.box.write("[EnvironmentVariables]\n\"WINEMSYNC\"=\"0\"", to: self.config)
        })
        for file in [config, donor.appendingPathComponent("user.reg")] {
            let original = try Data(contentsOf: file)
            try fm.removeItem(at: file)
            try fm.createSymbolicLink(at: file, withDestinationURL: donor.appendingPathComponent("system.reg"))
            XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "No", support: supported, progress: CopyProgress()) {})
            try fm.removeItem(at: file)
            try original.write(to: file)
        }
        for bad in [Data([0]), Data([0xff]), Data(repeating: 0x41, count: (1 << 20) + 1)] {
            box.write(bad, to: config)
            XCTAssertThrowsError(try store.importFEXBottlePrograms([program], name: "No", support: supported, progress: CopyProgress()) {})
        }
        try assertNoCopy()
    }

    func testLiveHelloAndStoppedDonorAreRequiredEvenAfterACachedSuccess() throws {
        let program = try fixture(), helloData = try JSONEncoder().encode(hello())
        let fake = FakeRunner(in: box, hello: String(decoding: helloData, as: UTF8.self))
        let registration = fake.install(in: box, id: RuntimeStore.fexRunnerID)
        var service = makeService()
        let runtime = try XCTUnwrap(service.runtimes.runtime(id: RuntimeStore.fexRunnerID))
        XCTAssertTrue(runtime.isUsable)
        let helloFile = fake.root.appendingPathComponent("hello.json")
        box.write(#"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1"]}"#, to: helloFile)
        XCTAssertThrowsError(try service.importFEXBottlePrograms([program], name: "No", runtime: runtime))
        XCTAssertTrue(fake.calls("targets").isEmpty)
        box.write(helloData, to: helloFile)
        service.findProcesses = { _ in [123] }
        XCTAssertThrowsError(try service.importFEXBottlePrograms([program], name: "No", runtime: runtime)) {
            XCTAssertEqual($0.localizedDescription, tr("bottle.err_running", program.bottle.name))
        }
        XCTAssertEqual(fake.calls("targets").count, 1)
        XCTAssertTrue(fake.calls().allSatisfy { ["hello", "targets"].contains($0.first) })
        let calls = fake.calls()
        try fm.removeItem(at: registration)
        XCTAssertThrowsError(try service.importFEXBottlePrograms([program], name: "No", runtime: runtime))
        XCTAssertEqual(fake.calls(), calls)
        try assertNoCopy()
    }

    func testRegistrationCannotRunADonorScriptAsTheImporter() throws {
        let program = try fixture(), fake = FakeRunner(in: box)
        let nested = source.appendingPathComponent("runner", isDirectory: true)
        try fm.moveItem(at: fake.root, to: nested)
        let manifest = fake.manifestJSON(id: RuntimeStore.fexRunnerID).replacingOccurrences(of: fake.root.path, with: nested.path)
        fake.install(in: box, json: manifest, id: RuntimeStore.fexRunnerID)
        let service = makeService()
        let runtime = try XCTUnwrap(service.runtimes.runtime(id: RuntimeStore.fexRunnerID))
        XCTAssertNotNil(runtime.runnerClient)
        XCTAssertThrowsError(try service.importFEXBottlePrograms([program], name: "No", runtime: runtime))
        XCTAssertFalse(fm.fileExists(atPath: nested.appendingPathComponent("calls.log").path))
        try assertNoCopy()
    }

    func testFullWineImportNeverAcceptsARunnerAndFEXRequiresAnAvailableTarget() throws {
        let program = try fixture()
        let fake = FakeRunner(in: box, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.registry.v1"]}"#,
                              targets: [RunnerTarget(id: "other", name: "Other")])
        fake.install(in: box, id: RuntimeStore.fexRunnerID)
        let service = makeService()
        let runtime = try XCTUnwrap(service.runtimes.runtime(id: RuntimeStore.fexRunnerID))
        XCTAssertThrowsError(try service.importBottle(program.bottle, name: "Bad", runtime: runtime))
        XCTAssertEqual(fake.calls(), [])
        // This fake runner offers a foreign target, not x64.
        XCTAssertThrowsError(try service.importFEXBottleProgram(program, name: "Bad", runtime: runtime))
        XCTAssertTrue(fake.calls().allSatisfy { ["hello", "targets"].contains($0.first) })
        XCTAssertEqual(fake.calls("targets").count, 1)
        try assertNoCopy()
    }
}
