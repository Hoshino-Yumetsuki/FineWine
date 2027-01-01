import Darwin
import XCTest
@testable import FineWineCore

/// Only temporary files and query-only fake runners. Never launch an EXE or change Finder defaults.
final class OpenedFilePolicyTests: XCTestCase {
    private let sandbox = Sandbox()
    private var exe: URL { sandbox.root.appendingPathComponent("Two Words.EXE") }
    private var msi: URL { sandbox.root.appendingPathComponent("Setup.MSI") }

    override func setUp() {
        super.setUp()
        sandbox.write(image(), to: exe)
        sandbox.write(package(), to: msi)
    }

    /// Only the CFB header, FAT and root entry are needed for the picker. No installer is run.
    private func package(block: Int = 512, database: UInt8 = 0x84) -> Data {
        var data = Data(count: block * 3)
        func word(_ value: UInt32, at offset: Int) {
            for i in 0..<4 { data[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        data.replaceSubrange(0..<8, with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1])
        data[26] = block == 512 ? 3 : 4
        data[28] = 0xfe; data[29] = 0xff; data[30] = block == 512 ? 9 : 12; data[32] = 6
        if block == 4096 { word(1, at: 40) }
        word(1, at: 44); word(1, at: 48); word(4096, at: 56)
        word(0xfffffffd, at: block); word(0xfffffffe, at: block + 4)
        let root = 2 * block
        data.replaceSubrange(root..<(root + 22), with: "Root Entry\0".data(using: .utf16LittleEndian)!)
        data[root + 64] = 22; data[root + 66] = 5
        word(.max, at: root + 68); word(.max, at: root + 72); word(1, at: root + 76)
        data.replaceSubrange((root + 80)..<(root + 96), with: [database, 0x10, 0x0c, 0, 0, 0, 0, 0, 0xc0, 0, 0, 0, 0, 0, 0, 0x46])
        return data
    }

    private func image(machine: UInt16 = 0x8664, dll: Bool = false) -> Data {
        var data = Data(count: 1024)
        func put(_ value: UInt16, _ offset: Int) {
            data[offset] = UInt8(truncatingIfNeeded: value)
            data[offset + 1] = UInt8(value >> 8)
        }
        put(0x5a4d, 0); put(64, 60); put(0x4550, 64)
        put(machine, 68); put(1, 70); put(240, 84); put(dll ? 0x2002 : 2, 86)
        put(machine == 0x014c ? 0x10b : 0x20b, 88); put(512, 88 + 60)
        let section = 88 + 240
        put(4096, section + 12); put(512, section + 16); put(512, section + 20)
        return data
    }

    private func wine(_ id: String = "wine", usable: Bool = true) -> WineRuntime {
        let manifest = RuntimeManifest(id: id, name: "Wine", version: "1", wineVersion: "12")
        return WineRuntime(manifest: manifest, root: sandbox.makeRuntime(manifest: manifest, wine: usable), kind: .bundled)
    }

    private func runner(id: String = RuntimeStore.fexRunnerID, feature: String = "fex.darwin.v1", msiFeature: String = "",
                        helloID: String? = nil, version: Int = 1, target: String = "x64",
                        available: Bool = true, check: Bool = true) throws -> WineRuntime {
        let folder = sandbox.root.appendingPathComponent(UUID().uuidString)
        let script = folder.appendingPathComponent("runner")
        sandbox.write("""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":\(version),"runner":"\(helloID ?? id)","features":["\(feature)","\(msiFeature)"]}' ;;
          targets) echo '{"targets":[{"id":"\(target)","state":"\(available ? "stopped" : "unavailable")"}]}' ;;
          check) echo '{"ok":\(check)}' ;;
          *) exit 127 ;;
        esac
        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var manifest = RuntimeManifest(id: id, name: id, version: "1", wineVersion: "", formatVersion: 3, root: folder.path)
        manifest.kind = "runner"
        manifest.runner = "runner"
        manifest.runnerProtocol = 1
        return WineRuntime(manifest: manifest, root: folder, kind: .external)
    }

    private func prefix(_ runtime: WineRuntime, target: String? = nil) throws -> Prefix {
        var metadata = PrefixMetadata(name: "Existing", runtimeID: runtime.id)
        metadata.runnerTarget = target
        let directory = sandbox.root.appendingPathComponent(metadata.id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return Prefix(metadata: metadata, directory: directory)
    }

    func testAutoCreateKeepsWineFirstAndOnlyFallsBackToVerifiedFEXForAMD64() throws {
        let fex = try runner(), local = wine(), broken = wine("broken", usable: false)
        let policy = OpenedFilePolicy.autoCreate
        XCTAssertEqual(policy.route(for: exe, prefixes: [], runtimes: [fex, local]), .run(.new(local, runnerTarget: nil)))
        XCTAssertEqual(policy.route(for: exe, prefixes: [], runtimes: [broken, fex]), .run(.new(fex, runnerTarget: "x64")))
        XCTAssertEqual(policy.route(for: msi, prefixes: [], runtimes: [fex]), .unavailable)
        XCTAssertEqual(policy.route(for: msi, prefixes: [], runtimes: [fex, local]), .run(.new(local, runnerTarget: nil)))
        for machine: UInt16 in [0x14c, 0xaa64, 0xa641] {
            sandbox.write(image(machine: machine), to: exe)
            XCTAssertEqual(policy.route(for: exe, prefixes: [], runtimes: [fex]), .unavailable)
        }
    }

    func testAutoAndAskResolveToTheExactChosenRuntimeAndTarget() throws {
        let fex = try runner(msiFeature: "fex.msi.v1"), local = wine()
        let x64 = try prefix(fex, target: "x64"), arm = try prefix(local)
        let newWine = OpenedFileDestination.new(local, runnerTarget: nil)
        let newFEX = OpenedFileDestination.new(fex, runnerTarget: "x64")
        for file in [exe, msi] {
            let automatic = OpenedFilePolicy.autoCreate.route(for: file, prefixes: [x64], runtimes: [fex, local])
            XCTAssertTrue(automatic.offersCreation)
            XCTAssertEqual(automatic.destination { _ in XCTFail("Automatic must not ask"); return nil }, newWine)
            let onlyFEX = OpenedFilePolicy.autoCreate.route(for: file, prefixes: [], runtimes: [fex])
            XCTAssertEqual(onlyFEX.destination { _ in XCTFail("Automatic must not ask"); return nil }, newFEX)

            let route = OpenedFilePolicy.ask.route(for: file, prefixes: [x64, arm], runtimes: [fex, local])
            let expected: [OpenedFileDestination] = [newWine, newFEX, .existing(x64), .existing(arm)]
            XCTAssertTrue(route.offersCreation)
            for index in expected.indices {
                XCTAssertEqual(route.destination { choices in
                    XCTAssertEqual(choices, expected)
                    return index
                }, expected[index])
            }
            XCTAssertNil(route.destination { _ in nil }, "Cancel must not create a prefix")
            XCTAssertNil(route.destination { _ in -1 })
            XCTAssertNil(route.destination { $0.count })
        }
    }

    func testHiddenWineOwnerStillWinsButIsNeverOfferedForAnOutsideFile() throws {
        let fex = try runner(), local = wine()
        let owner = try prefix(local), listed = try prefix(local)
        let installed = owner.driveC.appendingPathComponent("Apps/Game.exe")
        sandbox.write(image(), to: installed)
        let runtimes = [fex, local]
        for policy in OpenedFilePolicy.allCases {
            let route = policy.route(for: installed, prefixes: [listed, owner], runtimes: runtimes, listed: [listed.id])
            XCTAssertFalse(route.offersCreation)
            XCTAssertEqual(route.destination { _ in XCTFail("Owned files do not prompt"); return nil }, .existing(owner))
            let busy = policy.route(for: installed, prefixes: [listed, owner], runtimes: runtimes,
                                    excluding: [owner.id], listed: [listed.id])
            XCTAssertEqual(busy, .unavailable)
            XCTAssertNil(busy.destination { _ in XCTFail("A busy owner cannot be redirected"); return 0 })
        }
        let outside = OpenedFilePolicy.ask.route(for: exe, prefixes: [listed, owner], runtimes: runtimes, listed: [listed.id])
        XCTAssertEqual(outside, .choose([.new(local, runnerTarget: nil), .new(fex, runnerTarget: "x64"), .existing(listed)]))
    }

    func testWineOwnerUsesBundledFallbackOnlyWhenItsOwnRuntimeIsMissing() throws {
        let bundled = wine(), fex = try runner(), broken = wine("broken", usable: false)
        var owner = try prefix(bundled)
        let file = owner.driveC.appendingPathComponent("app.exe")
        sandbox.write(image(), to: file)
        for runtimeID in [nil, "previous-bundled-id", bundled.id] as [String?] {
            owner.metadata.runtimeID = runtimeID
            XCTAssertEqual(OpenedFilePolicy.ask.route(for: file, prefixes: [owner], runtimes: [fex, bundled]),
                           .run(.existing(owner)))
        }
        owner.metadata.runtimeID = broken.id
        XCTAssertEqual(OpenedFilePolicy.autoCreate.route(for: file, prefixes: [owner], runtimes: [bundled, broken, fex]),
                       .unavailable)
        owner.metadata.runtimeID = "missing-vm"
        owner.metadata.runnerTarget = "Windows 11"
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: file, prefixes: [owner], runtimes: [bundled]), .unavailable)
    }

    func testMSICancelAndOwnerNeverFallThroughToWineOnAnOldFEXRunner() throws {
        let local = wine(), old = try runner(), current = try runner(msiFeature: "fex.msi.v1")
        let owner = try prefix(old, target: "x64")
        let file = owner.directory.appendingPathComponent("Setup.msi")
        sandbox.write(package(), to: file)
        for policy in OpenedFilePolicy.allCases {
            XCTAssertEqual(policy.route(for: file, prefixes: [owner], runtimes: [local, old]), .unavailable)
            XCTAssertEqual(policy.route(for: file, prefixes: [owner], runtimes: [local, current]), .run(.existing(owner)))
        }
        let route = OpenedFilePolicy.ask.route(for: msi, prefixes: [owner], runtimes: [local, old])
        XCTAssertNil(route.destination { choices in
            XCTAssertEqual(choices, [.new(local, runnerTarget: nil)])
            return nil
        })
    }

    func testMSIRequiresTheExactRunnerCapabilityForNewExistingAndBrowse() throws {
        for feature in ["", "fex.msi.v10", "fex.msi.v1"] {
            let fex = try runner(msiFeature: feature), saved = try prefix(fex, target: "x64")
            let offered = feature == "fex.msi.v1"
            let filter = try XCTUnwrap(OpenedFileSupport.resolve(for: saved, runtimes: [fex]))
            XCTAssertEqual(filter.fileExtensions.contains("msi"), offered)
            XCTAssertEqual(filter.accepts(msi), offered)
            XCTAssertTrue(filter.accepts(exe))
            let new = OpenedFileDestination.new(fex, runnerTarget: "x64")
            XCTAssertEqual(OpenedFilePolicy.autoCreate.route(for: msi, prefixes: [], runtimes: [fex]),
                           offered ? .run(new) : .unavailable)
            XCTAssertEqual(OpenedFilePolicy.ask.route(for: msi, prefixes: [saved], runtimes: [fex]),
                           offered ? .choose([new, .existing(saved)]) : .unavailable)
        }
    }

    func testMSIPreflightRejectsOLEDocumentsPatchesTransformsAndTruncatedHeaders() throws {
        let fex = OpenedFileSupport.fex(msi: true)
        for block in [512, 4096] {
            sandbox.write(package(block: block), to: msi)
            XCTAssertTrue(fex.accepts(msi))
        }
        let magicOnly = package().prefix(8) + Data(count: 4088)
        var badDirectory = package()
        badDirectory[48] = 9
        for invalid in [magicOnly, image(), package(database: 0x82), package(database: 0x86),
                        package().dropLast(), badDirectory] {
            sandbox.write(invalid, to: msi)
            XCTAssertFalse(fex.accepts(msi))
            XCTAssertFalse(OpenedFilePolicy.acceptsFile(msi))
        }
    }

    func testAskOnlyListsRunnableNewAndExistingDestinationsIncludingDuplicateNames() throws {
        let fex = try runner(), local = wine(), broken = wine("broken", usable: false)
        let x64 = try prefix(fex, target: "x64"), arm = try prefix(local), busy = try prefix(local)
        let prefixes = [try prefix(fex), try prefix(fex, target: "other"), try prefix(broken), x64, arm, busy]
        let runtimes = [broken, fex, local]
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: exe, prefixes: prefixes, runtimes: runtimes, excluding: [busy.id]),
                       .choose([.new(local, runnerTarget: nil), .new(fex, runnerTarget: "x64"), .existing(x64), .existing(arm)]))
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: msi, prefixes: prefixes, runtimes: runtimes, excluding: [busy.id]),
                       .choose([.new(local, runnerTarget: nil), .existing(arm)]))
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: exe, prefixes: [], runtimes: [fex]),
                       .choose([.new(fex, runnerTarget: "x64")]))
    }

    func testOwnerIsNeverSilentlyReplacedByAnotherRuntime() throws {
        let fex = try runner(), local = wine(), owner = try prefix(fex, target: "x64")
        let inside = owner.directory.appendingPathComponent("app.exe")
        sandbox.write(image(), to: inside)
        for policy in OpenedFilePolicy.allCases {
            XCTAssertEqual(policy.route(for: inside, prefixes: [owner], runtimes: [local, fex]), .run(.existing(owner)))
            XCTAssertEqual(policy.route(for: inside, prefixes: [owner], runtimes: [local]), .unavailable)
            XCTAssertEqual(policy.route(for: inside, prefixes: [owner], runtimes: [local, fex], excluding: [owner.id]), .unavailable)
        }
        sandbox.write(image(machine: 0x14c), to: inside)
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: inside, prefixes: [owner], runtimes: [local, fex]), .unavailable)
    }

    func testInvalidHelloUnavailableTargetAndFailedCheckAreNotOffered() throws {
        for fex in try [runner(feature: "fex.darwin.v10"), runner(helloID: "other"), runner(version: 2),
                        runner(target: "wrong"), runner(available: false)] {
            let existing = try prefix(fex, target: "x64")
            XCTAssertEqual(OpenedFilePolicy.ask.route(for: exe, prefixes: [existing], runtimes: [fex]), .unavailable)
            XCTAssertNil(OpenedFileSupport.resolve(for: existing, runtimes: [fex]))
        }
        let failed = try runner(check: false), existing = try prefix(failed, target: "x64")
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: exe, prefixes: [existing], runtimes: [failed]),
                       .choose([.new(failed, runnerTarget: "x64")]))
    }

    func testVMCanBeChosenExplicitlyButIsNeverAutoCreatedOrFallenBackToWine() throws {
        let vm = try runner(id: "seemless", feature: "play.v1", target: "Windows 11")
        let existing = try prefix(vm, target: "Windows 11")
        XCTAssertEqual(OpenedFilePolicy.autoCreate.route(for: exe, prefixes: [existing], runtimes: [vm]), .unavailable)
        XCTAssertEqual(OpenedFilePolicy.ask.route(for: msi, prefixes: [existing], runtimes: [vm]), .choose([.existing(existing)]))
        XCTAssertNil(OpenedFileSupport.resolve(for: existing, runtimes: [wine()]))
    }

    func testPickerFiltersByContentAndWineKeepsItsNSISException() throws {
        XCTAssertTrue(OpenedFileSupport.fex(msi: false).accepts(exe))
        XCTAssertFalse(OpenedFileSupport.fex(msi: false).accepts(msi))
        XCTAssertTrue(OpenedFileSupport.virtualMachine.accepts(msi))
        sandbox.write(image(machine: 0x014c), to: exe)
        XCTAssertFalse(OpenedFileSupport.fex(msi: false).accepts(exe))
        XCTAssertFalse(OpenedFileSupport.wine(runs32Bit: false).accepts(exe))
        XCTAssertTrue(OpenedFileSupport.wine(runs32Bit: true).accepts(exe))
        var nsis = image(machine: 0x014c)
        nsis.replaceSubrange(516..<532, with: Data([0xef, 0xbe, 0xad, 0xde]) + Data("NullsoftInst".utf8))
        sandbox.write(nsis, to: exe)
        XCTAssertTrue(OpenedFileSupport.wine(runs32Bit: false).accepts(exe))
        XCTAssertFalse(OpenedFileSupport.fex(msi: false).accepts(exe))
    }

    func testNoPopupForMalformedNonFilesOrUnsupportedExtensions() throws {
        for data in [Data(), Data("not a program".utf8), image(dll: true), image().prefix(400), image(machine: 0x9999)] {
            sandbox.write(data, to: exe)
            XCTAssertEqual(OpenedFilePolicy.ask.route(for: exe, prefixes: [], runtimes: [wine()]), .unsupported)
        }
        sandbox.write(image(), to: exe)
        let link = sandbox.root.appendingPathComponent("link.exe")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: exe)
        let pipe = sandbox.root.appendingPathComponent("pipe.exe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let folder = sandbox.root.appendingPathComponent("folder.exe", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bat = sandbox.root.appendingPathComponent("run.bat")
        sandbox.write(image(), to: bat)
        for url in [link, pipe, folder, bat, URL(string: "https://example.invalid/Game.exe")!] {
            XCTAssertFalse(OpenedFilePolicy.acceptsFile(url), url.path)
            XCTAssertFalse(OpenedFileSupport.fex(msi: false).accepts(url), url.path)
        }
    }
}
