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
        var store = PrefixStore(paths: box.paths)
        store.fexSnapshotStates = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false) { _ in free }
        return store
    }

    private func assertNoCopy(file: StaticString = #filePath, line: UInt = #line) throws {
        for url in [box.paths.prefixes, states] where fm.fileExists(atPath: url.path) {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: url.path), [], file: file, line: line)
        }
    }

    func testOnlyExplicitPortableProgramAndVersionAreCopiedToFreshGuest() throws {
        let program = try fixture(), store = try store(), progress = CopyProgress()
        let original = try Data(contentsOf: donor.appendingPathComponent("user.reg"))
        let devices = donor.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: devices.appendingPathComponent("z:"), withDestinationURL: box.root)
        XCTAssertEqual(try DarwinFEXLocalDirectory.path(program.folder), try DarwinFEXLocalDirectory.path(source))
        let copy = try store.importFEXBottleProgram(program, name: " 新容器 ", progress: progress) {}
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
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: copy.name, progress: CopyProgress()) {})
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
        let copy = try store.importFEXBottleProgram(choice, name: "Title", progress: CopyProgress()) {}
        let apps = states.appendingPathComponent(copy.id.uuidString.lowercased())
            .appendingPathComponent("home/prefix/drive_c/Program Files/示例 App")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: apps.path), ["Titles"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: apps.appendingPathComponent("Titles").path), ["One"])
    }

    func testRefuseReplacedSourceAndUnverifiedBottleArchitecture() throws {
        let store = try store(), program = try fixture()
        try fm.removeItem(at: app)
        box.write(image(), to: app)
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "New", progress: CopyProgress()) {})
        let replacement = try XCTUnwrap(FEXBottleProgram(bottle: program.bottle, executable: app))
        for header in ["WINE REGISTRY Version 2\n#arch=win32\n", "#unknown\n",
                       "WINE REGISTRY Version 2\n#arch=win32\n#arch=win64\n"] {
            box.write(header, to: donor.appendingPathComponent("system.reg"))
            XCTAssertThrowsError(try store.importFEXBottleProgram(replacement, name: "New", progress: CopyProgress()) {})
        }
        try assertNoCopy()
    }

    func testNoLinksOrSpecialFilesAreFollowed() throws {
        let program = try fixture(), store = try store(), file = source.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: file, withDestinationURL: box.root)
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: CopyProgress()) {})
        try fm.removeItem(at: file)
        try fm.linkItem(at: donor.appendingPathComponent("user.reg"), to: file)
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: CopyProgress()) {})
        try fm.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: CopyProgress()) {})
        let registry = donor.appendingPathComponent("system.reg")
        try fm.removeItem(at: registry)
        try fm.createSymbolicLink(at: registry, withDestinationURL: app)
        XCTAssertNil(CrossOverBottle.read(donor))
        try assertNoCopy()
    }

    func testCancellationSpaceAndStaleCheckNeverPublishEitherRoot() throws {
        let program = try fixture(), store = try store(), progress = CopyProgress()
        let full = try self.store(free: PrefixStore.minimumFreeBytes + 1000)
        XCTAssertThrowsError(try full.importFEXBottleProgram(program, name: "Copy", progress: progress) {})
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: progress) {
            progress.cancel()
        }) { XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage) }
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: CopyProgress()) {
            self.box.write("changed", to: self.source.appendingPathComponent("Data/file.txt"))
        })
        try assertNoCopy()
        XCTAssertThrowsError(try store.importFEXBottleProgram(program, name: "Copy", progress: CopyProgress()) {
            throw FineWineError("removed")
        })
        try assertNoCopy()
    }

    func testFullWineImportNeverAcceptsARunnerAndFEXRequiresAnAvailableTarget() throws {
        let program = try fixture()
        let fake = FakeRunner(in: box, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.registry.v1"]}"#,
                              targets: [RunnerTarget(id: "other", name: "Other")])
        fake.install(in: box, id: RuntimeStore.fexRunnerID)
        let service = PrefixService(paths: box.paths, runtimes: RuntimeStore(paths: box.paths, bundledRoot: nil))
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
