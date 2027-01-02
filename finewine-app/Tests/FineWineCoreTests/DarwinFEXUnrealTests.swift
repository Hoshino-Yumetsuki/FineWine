// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Opt-in layout acceptance. Deliberately separate from the fixture's setUp/tearDown,
/// with no launch request, state lock, file reads of Engine.ini or write-capable call.
final class DarwinFEXUnrealInspectionTests: XCTestCase {
    func testExistingPortableProjectReadOnly() throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["FINEWINE_TEST_UNREAL_DRIVE_C"], let exe = env["FINEWINE_TEST_UNREAL_EXE"] else {
            throw XCTSkip("Specify a physical drive_c and an exact C: executable for read-only layout acceptance")
        }
        guard root.hasPrefix("/"), (root as NSString).lastPathComponent == "drive_c" else {
            return XCTFail("Expected an absolute physical drive_c directory")
        }
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 3 else { return XCTFail("Cannot safely open the supplied drive_c") }
        defer { close(fd) }
        let match = try XCTUnwrap(DarwinFEXUnreal.inspect(windowsPath: exe, driveFD: fd))
        print("Unreal: root=\(match.root), platforms=\(match.platforms), Engine.ini=\(match.engineIni)")
        XCTAssertEqual(match.root, .package)
        XCTAssertFalse(match.engineIni.isEmpty)
        if let launcher = env["FINEWINE_TEST_UNREAL_UNRELATED_LAUNCHER"] {
            let other = try DarwinFEXUnreal.inspect(windowsPath: launcher, driveFD: fd)
            XCTAssertTrue(other == nil, "The launcher has a separate match; do not infer a parent/child relation")
        }
    }
}

final class DarwinFEXUnrealTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var state: URL { temp.appendingPathComponent("state") }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var user: URL { drive.appendingPathComponent("users/user") }
    private let program = #"C:\Games\Demo\Binaries\Win64\Demo-Win64-Shipping.exe"#
    private var exe: URL { drive.appendingPathComponent("Games/Demo/Binaries/Win64/Demo-Win64-Shipping.exe") }
    private var descriptor: Int32 = -1

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent("finewine-ue-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try write(state.appendingPathComponent("runner.owner"), Data(temp.appendingPathComponent("metadata").path.utf8))
        descriptor = open(state.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 3)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
    }

    override func tearDownWithError() throws {
        if descriptor >= 0 { close(descriptor) }
        if let temp { try fm.removeItem(at: temp) }
    }

    private func write(_ url: URL, _ data: Data = Data("MZ".utf8)) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func install() throws {
        try write(exe)
        try fm.createDirectory(at: user, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func ini(_ project: String = "Demo", _ folder: String = "Windows") -> URL {
        user.appendingPathComponent("AppData/Local/\(project)/Saved/Config/\(folder)/Engine.ini")
    }

    private func portable(_ project: String = "Demo", _ platform: String = "WindowsNoEditor") -> URL {
        drive.appendingPathComponent("Games/\(project)/Saved/Config/\(platform)/Engine.ini")
    }

    private func inspect(_ path: String, id: String? = nil) throws -> DarwinFEXUnreal.Inspection? {
        let fd = open(drive.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        return try DarwinFEXUnreal.inspect(windowsPath: path, driveFD: fd, steamAppID: id)
    }

    private func request(_ settings: PrefixSettings, path: String, id: String? = nil) throws -> Data {
        let unreal = try JSONSerialization.jsonObject(with: JSONEncoder().encode(DarwinFEXUnreal(settings: settings)))
        var input: [String: Any] = ["unreal": unreal, "windowsPath": path]
        input["steamAppID"] = id
        return try JSONSerialization.data(withJSONObject: input)
    }

    @discardableResult
    private func apply(_ settings: PrefixSettings = PrefixSettings(), path: String? = nil,
                       id: String? = nil, cores: Int = 6) throws -> Int {
        try DarwinFEXUnreal.apply(input: request(settings, path: path ?? program, id: id), stateFD: descriptor,
                                  performanceCores: cores)
    }

    func testVideoIsAnIndependentPrefixOptInWithoutRawEnvironmentOrProjectNames() throws {
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: "FINEWINE_UNREAL_ENGINE_VIDEOS", value: "1"),
                                EnvironmentVariable(name: "OTHER", value: "secret")]
        XCTAssertFalse(DarwinFEXUnreal(settings: settings).videos)
        settings.unrealEngineVideos = true
        settings.gameFixChanges.off = [.unrealEngine]
        settings.skipUnrealShaderSetup = true
        let plan = DarwinFEXUnreal(settings: settings)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        XCTAssertEqual(Set(wire.keys), ["videos", "ini"])
        XCTAssertEqual(wire["videos"] as? Bool, true)
        XCTAssertEqual(wire["ini"] as? [String: Bool], ["gameFixes": false, "tuneShaderCompilation": true,
                                                         "skipUnrealShaderSetup": true])
        try install()
        try write(drive.appendingPathComponent("Games/Ordinary.exe"))
        XCTAssertEqual(try apply(settings, path: #"C:\Games\Ordinary.exe"#), 0)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testFirstRunBothPlatformsAreIdempotentAndShaderPolicyDoesNotRequireGameFixes() throws {
        var settings = PrefixSettings()
        settings.gameFixes = false
        settings.skipUnrealShaderSetup = true
        XCTAssertEqual(try apply(settings), 0)
        XCTAssertFalse(fm.fileExists(atPath: drive.path))
        try install()
        XCTAssertEqual(try apply(settings, cores: 0), 2)
        XCTAssertEqual(try apply(settings, cores: 0), 0)
        for url in [ini(), ini("Demo", "WindowsNoEditor")] {
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8),
                           "[SystemSettings]\nr.ShaderPipelineCache.Enabled=0\nr.pso.PrecompileThreadPoolSize=1\n")
        }
        XCTAssertEqual(try apply(settings), 2)
        XCTAssertEqual(try apply(settings), 0)
        let custom = "[SystemSettings]\nr.ShaderPipelineCache.Enabled=1\nr.pso.PrecompileThreadPoolSize=9\n"
        try write(ini(), Data(custom.utf8))
        settings.tuneShaderCompilation = false
        settings.skipUnrealShaderSetup = false
        XCTAssertEqual(try apply(settings), 1)
        XCTAssertEqual(try String(contentsOf: ini(), encoding: .utf8), custom)
        XCTAssertEqual(try String(contentsOf: ini("Demo", "WindowsNoEditor"), encoding: .utf8), "[SystemSettings]\n")
        try fm.removeItem(at: user.appendingPathComponent("AppData"))
        XCTAssertEqual(try apply(settings), 0)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testLauncherEditsOnlyExistingPlatformAndKeepsEncodingLineEndingsAndOtherSections() throws {
        try install()
        try write(drive.appendingPathComponent("Games/Demo.exe"))
        let file = ini("Demo", "WindowsNoEditor")
        let source = ";玩家\r\n[SystemSettings]\r\nr.Other=1\r\n[Elsewhere]\r\nr.pso.PrecompileThreadPoolSize=30\r\n"
        let changed = source.replacingOccurrences(of: "[Elsewhere]", with: "r.pso.PrecompileThreadPoolSize=6\r\n[Elsewhere]")
        for encoding in [TextFileContents.Encoding.utf8, .utf8BOM, .utf16LE, .utf16BE] {
            try write(file, TextFileContents(text: source, encoding: encoding).encoded())
            XCTAssertEqual(try apply(path: #"c:\Games\Demo.exe"#), 1)
            XCTAssertEqual(try Data(contentsOf: file), TextFileContents(text: changed, encoding: encoding).encoded())
            XCTAssertEqual(try apply(path: #"C:\Games\Demo.exe"#), 0)
        }
        try write(file, try XCTUnwrap(source.data(using: .utf16LittleEndian)))
        XCTAssertEqual(try apply(path: #"C:\Games\Demo.exe"#), 1)
        XCTAssertEqual(try Data(contentsOf: file), changed.data(using: .utf16LittleEndian))
        XCTAssertFalse(fm.fileExists(atPath: ini().path))
    }

    func testPackagedGameAndSameNameBootstrapUseOnlyTheExistingLocalPlatform() throws {
        try install()
        try write(drive.appendingPathComponent("Games/Demo.exe"))
        let launcher = #"C:\Games\Demo.exe"#
        let original = ";玩家\r\n[SystemSettings]\r\nr.Keep=42\r\n"
        func encoded(_ text: String) -> Data { TextFileContents(text: text, encoding: .utf16LE).encoded() }
        try write(portable(), encoded(original))
        XCTAssertEqual(try apply(), 1)
        XCTAssertEqual(try Data(contentsOf: portable()), encoded(original + "r.pso.PrecompileThreadPoolSize=6\r\n"))
        XCTAssertEqual(try apply(path: launcher), 0)

        var settings = PrefixSettings()
        settings.gameFixes = false
        settings.tuneShaderCompilation = false
        settings.skipUnrealShaderSetup = true
        XCTAssertEqual(try apply(settings, path: launcher), 1)
        XCTAssertEqual(try Data(contentsOf: portable()), encoded(original + "r.ShaderPipelineCache.Enabled=0\r\n"))
        settings.skipUnrealShaderSetup = false
        XCTAssertEqual(try apply(settings), 1)
        XCTAssertEqual(try Data(contentsOf: portable()), encoded(original))
        XCTAssertFalse(fm.fileExists(atPath: portable("Demo", "Windows").deletingLastPathComponent().path))
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testInspectionOnlyReportsVerifiedExistingTargetsAndNeverClaimsOrSeedsAnything() throws {
        try install()
        let launcher = #"C:\Games\Demo.exe"#
        try write(drive.appendingPathComponent("Games/Demo.exe"))
        XCTAssertThrowsError(try inspect(#"C:\Games\Missing.exe"#))
        XCTAssertEqual(try inspect(launcher), .init(project: "Demo", root: .appData, platforms: [], engineIni: []))
        let local = portable()
        try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertEqual(try inspect(program), .init(project: "Demo", root: .package, platforms: ["WindowsNoEditor"], engineIni: []))
        XCTAssertEqual(try apply(), 0, "an empty platform is not an invitation to seed the install")
        XCTAssertFalse(fm.fileExists(atPath: local.path))
        let player = Data("[SystemSettings]\nr.Other=7\n".utf8)
        try write(local, player)
        let before = try fm.attributesOfItem(atPath: local.path)
        let expected = DarwinFEXUnreal.Inspection(project: "Demo", root: .package, platforms: ["WindowsNoEditor"],
                                                   engineIni: ["WindowsNoEditor"])
        XCTAssertEqual(try inspect(launcher), expected)
        XCTAssertEqual(try inspect(program), expected)
        let after = try fm.attributesOfItem(atPath: local.path)
        for key in [FileAttributeKey.systemFileNumber, .modificationDate] {
            XCTAssertEqual(before[key] as? NSObject, after[key] as? NSObject)
        }
        XCTAssertEqual(try Data(contentsOf: local), player)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
        try write(ini(), player)
        XCTAssertEqual(try inspect(launcher)?.root, .ambiguous)
        XCTAssertThrowsError(try DarwinFEXUnreal.inspect(windowsPath: program, driveFD: AT_FDCWD))
    }

    func testUnownedZeroIsNeverAdoptedByAThreadEditOrByOptingIntoSkip() throws {
        try install()
        let player = "[SystemSettings]\r\nr.ShaderPipelineCache.Enabled=0\r\nr.Keep=7\r\n"
        try write(portable(), Data(player.utf8))
        XCTAssertEqual(try apply(), 1)
        XCTAssertEqual(try String(contentsOf: portable(), encoding: .utf8), player + "r.pso.PrecompileThreadPoolSize=6\r\n")
        var settings = PrefixSettings()
        settings.skipUnrealShaderSetup = true
        XCTAssertEqual(try apply(settings), 0)
        settings.skipUnrealShaderSetup = false
        settings.tuneShaderCompilation = false
        XCTAssertEqual(try apply(settings), 1)
        XCTAssertEqual(try Data(contentsOf: portable()), Data(player.utf8))
        XCTAssertEqual(try apply(settings), 0)
    }

    func testPlayerOwnedThreadAndSetupValuesAreNotOverriddenEvenWhenTheyMatchTheDefaults() throws {
        try install()
        for threads in [6, 19] {
            let player = Data("[SystemSettings]\nr.pso.PrecompileThreadPoolSize=\(threads)\nr.ShaderPipelineCache.Enabled=1\n".utf8)
            try write(ini(), player)
            var settings = PrefixSettings()
            XCTAssertEqual(try apply(settings), 0)
            settings.skipUnrealShaderSetup = true
            XCTAssertEqual(try apply(settings), 0)
            settings.skipUnrealShaderSetup = false
            settings.tuneShaderCompilation = false
            XCTAssertEqual(try apply(settings), 0)
            XCTAssertEqual(try Data(contentsOf: ini()), player)
        }
    }

    func testRewrittenOrCopiedSettingsDoNotInheritFineWineOwnership() throws {
        try install()
        var settings = PrefixSettings()
        settings.tuneShaderCompilation = false
        settings.skipUnrealShaderSetup = true
        XCTAssertEqual(try apply(settings), 2)
        let file = ini(), copy = temp.appendingPathComponent("copied.ini")
        let other = ini("Demo", "WindowsNoEditor")
        let original = try Data(contentsOf: file)
        try fm.copyItem(at: file, to: copy)
        try fm.removeItem(at: file)
        try fm.moveItem(at: copy, to: file)
        let rewritten = original + Data("r.Player=1\n".utf8)
        try write(other, rewritten)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: other.path)
        settings.skipUnrealShaderSetup = false
        XCTAssertEqual(try apply(settings), 0)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: other), rewritten)
    }

    func testReadOnlyOrAmbiguousSettingsAreNeverReplaced() throws {
        try install()
        let local = portable()
        for text in ["[SystemSettings]\nr.Other=1\n[SystemSettings]\nr.Other=2\n",
                     "[SystemSettings]\r\nr.Keep=1\nr.Other=2\r\n",
                     "[SystemSettings]\nr.ShaderPipelineCache.Enabled=0\nR.ShaderPipelineCache.Enabled=1\n"] {
            try write(local, Data(text.utf8))
            XCTAssertEqual(try apply(), 0)
            XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), text)
        }
        let original = Data("[SystemSettings]\nr.Other=1\n".utf8)
        try write(local, original)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: local.path)
        XCTAssertEqual(try apply(), 0)
        XCTAssertEqual(try Data(contentsOf: local), original)
    }

    func testAnUnrelatedLauncherDoesNotDiscoverEvenASingleChildOrFollowItsLinks() throws {
        let launcher = #"C:\Games\Store.exe"#
        try write(drive.appendingPathComponent("Games/Store.exe"))
        try write(drive.appendingPathComponent("Games/Product/Client/Binaries/Win64/Client-Win64-Shipping.exe"))
        let file = portable("Product/Client")
        let player = Data("[SystemSettings]\nr.ShaderPipelineCache.Enabled=1\n".utf8)
        try write(file, player)
        try write(drive.appendingPathComponent("Games/Product/steam_appid.txt"), Data("2417610".utf8))
        try fm.createDirectory(at: user, withIntermediateDirectories: true)
        var settings = PrefixSettings()
        settings.skipUnrealShaderSetup = true
        XCTAssertNil(try inspect(launcher))
        let child = #"C:\Games\Product\Client\Binaries\Win64\Client-Win64-Shipping.exe"#
        XCTAssertEqual(try inspect(child), .init(project: "Client", root: .package, platforms: ["WindowsNoEditor"],
                                                  engineIni: ["WindowsNoEditor"]))
        XCTAssertEqual(try apply(settings, path: launcher), 0)
        XCTAssertEqual(try Data(contentsOf: file), player)
        try fm.createSymbolicLink(at: drive.appendingPathComponent("Games/Client"),
                                  withDestinationURL: drive.appendingPathComponent("Games/Product/Client"))
        XCTAssertEqual(try apply(settings, path: launcher), 0)
        XCTAssertEqual(try Data(contentsOf: file), player)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testExplicitLinkChecksBothImagesAndOnlyTheExistingPortableConfigOnEitherRuntime() throws {
        let launcher = #"C:\Games\Store.exe"#, store = drive.appendingPathComponent("Games/Store.exe")
        try install()
        let file = portable(), original = Data("[SystemSettings]\r\nr.Player=51\r\n".utf8)
        try write(store, PEBuilder.executable())
        try write(exe, PEBuilder.executable())
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: request(PrefixSettings(), path: launcher)) as? [String: Any])
        input["unrealGamePath"] = program
        func linked() throws -> Int {
            try DarwinFEXUnreal.apply(input: JSONSerialization.data(withJSONObject: input), stateFD: descriptor, performanceCores: 4)
        }
        XCTAssertEqual(try linked(), 0)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertFalse(fm.fileExists(atPath: ini().path))
        try write(file, original)
        XCTAssertEqual(try linked(), 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), String(decoding: original, as: UTF8.self) +
                       "r.pso.PrecompileThreadPoolSize=4\r\n")
        XCTAssertEqual(try linked(), 0)
        var metadata = PrefixMetadata(name: "Local", runtimeID: "wine")
        metadata.settings.tuneShaderCompilation = false
        var entry = Program(name: "Store", windowsPath: launcher)
        entry.unrealGamePath = program
        metadata.programs = [entry]
        let prefix = Prefix(metadata: metadata, directory: drive.deletingLastPathComponent())
        let selection = try XCTUnwrap(UnrealEngineProject.selection(for: entry, in: prefix))
        XCTAssertEqual(try selection.apply(in: prefix), 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
        try write(exe, PEBuilder.executable(machine: 0xaa64))
        XCTAssertEqual(try linked(), 0)
        try write(exe, PEBuilder.executable())
        try write(store, PEBuilder.executable(dll: true))
        XCTAssertEqual(try linked(), 0)
        try write(store, PEBuilder.executable())
        try write(ini(), original)
        XCTAssertEqual(try linked(), 0)
        XCTAssertEqual(try Data(contentsOf: file), original)
        try fm.removeItem(at: exe)
        try fm.createSymbolicLink(at: exe, withDestinationURL: store)
        XCTAssertThrowsError(try linked())
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testLinkDoesNotFollowAReassignedProgramOrAuthorizeArbitraryPaths() throws {
        let launcher = #"C:\Games\Store.exe"#
        XCTAssertTrue(UnrealEngineProject.acceptsGame(program, for: launcher))
        for path in [#"C:\Elsewhere\Demo\Binaries\Win64\Demo-Win64-Shipping.exe"#,
                     #"C:\Games\..\Demo\Binaries\Win64\Demo-Win64-Shipping.exe"#,
                     #"C:\Games\Demo\Binaries\Win64\Other-Win64-Shipping.exe"#,
                     #"C:\Games\Demo\Binaries\Win64\Demo-Win64-Shipping.exe:foo.exe"#,
                     #"Z:\Games\Demo\Binaries\Win64\Demo-Win64-Shipping.exe"#, launcher] {
            XCTAssertFalse(UnrealEngineProject.acceptsGame(path, for: launcher), path)
        }
        var entry = Program(name: "Store", windowsPath: launcher)
        entry.unrealGamePath = program
        XCTAssertEqual(try JSONDecoder().decode(Program.self, from: JSONEncoder().encode(entry)), entry)
        var metadata = PrefixMetadata(name: "Demo")
        metadata.programs = [entry, entry]
        let prefix = Prefix(metadata: metadata, directory: temp)
        XCTAssertNil(UnrealEngineProject.selection(for: entry, in: prefix))
        entry.windowsPath = #"C:\Games\AnotherStore.exe"#
        XCTAssertNil(entry.unrealGamePath)
    }

    func testOnlyAnIdentifiedProjectBesideADifferentlyNamedLauncherCanUseLocalSettings() throws {
        try install()
        let launcher = #"C:\Games\Store.exe"#
        try write(drive.appendingPathComponent("Games/Store.exe"))
        try write(drive.appendingPathComponent("Games/MGSDelta/Binaries/Win64/MGSDelta-Win64-Shipping.exe"))
        let local = portable("MGSDelta", "Windows")
        let player = Data("[SystemSettings]\nr.Other=7\n".utf8)
        try write(local, player)
        try write(portable(), player)
        XCTAssertEqual(try apply(path: launcher), 0)
        try write(drive.appendingPathComponent("Games/steam_appid.txt"), Data("2417610\n".utf8))
        XCTAssertEqual(try inspect(launcher), .init(project: "MGSDelta", root: .package, platforms: ["Windows"], engineIni: ["Windows"]))
        XCTAssertEqual(try apply(path: launcher, id: "1"), 0, "a prefix ID still overrides the marker")
        XCTAssertEqual(try apply(path: launcher), 1)
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8),
                       "[SystemSettings]\nr.Other=7\nr.pso.evictiontime=0\nr.pso.PrecompileThreadPoolSize=6\n")
        var off = PrefixSettings()
        off.gameFixChanges.off = [.unrealEngine]
        off.tuneShaderCompilation = false
        XCTAssertEqual(try apply(off, path: launcher, id: "2417610"), 1)
        XCTAssertEqual(try Data(contentsOf: local), player)
        XCTAssertEqual(try Data(contentsOf: portable()), player)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testAmbiguousConfigRootsAndMismatchedPackageNamesAreNotWriteTargets() throws {
        try install()
        let player = Data("[SystemSettings]\nr.Other=9\n".utf8)
        for file in [ini(), portable()] { try write(file, player) }
        XCTAssertEqual(try apply(), 0)
        for file in [ini(), portable()] { XCTAssertEqual(try Data(contentsOf: file), player) }
        try fm.removeItem(at: user.appendingPathComponent("AppData"))
        for name in ["Other-Win64-Shipping.exe", "Demo-WinGDK-Shipping.exe"] {
            try write(exe.deletingLastPathComponent().appendingPathComponent(name))
            XCTAssertEqual(try apply(path: #"C:\Games\Demo\Binaries\Win64\"# + name), 0)
        }
        XCTAssertEqual(try Data(contentsOf: portable()), player)
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testRedirectedPackageAndLocalSettingsFailWithoutFallingBackToAppData() throws {
        try install()
        try write(drive.appendingPathComponent("Games/Demo.exe"))
        let player = Data("[SystemSettings]\nr.Keep=5\n".utf8)
        try write(portable(), player)
        let moved = temp.appendingPathComponent("redirected")
        let paths = ["Demo", "Demo/Binaries", "Demo/Binaries/Win64", "Demo/Saved", "Demo/Saved/Config"]
        for file in paths.map({ drive.appendingPathComponent("Games/" + $0) }) +
            [exe, portable().deletingLastPathComponent(), portable()] {
            try fm.moveItem(at: file, to: moved)
            try fm.createSymbolicLink(at: file, withDestinationURL: moved)
            XCTAssertThrowsError(try inspect(program), file.lastPathComponent)
            XCTAssertThrowsError(try apply(path: #"C:\Games\Demo.exe"#), file.lastPathComponent)
            XCTAssertThrowsError(try apply(), file.lastPathComponent)
            try fm.removeItem(at: file)
            try fm.moveItem(at: moved, to: file)
        }
        let other = portable("Demo", "Windows")
        try write(other, player)
        try fm.linkItem(at: portable(), to: moved)
        XCTAssertThrowsError(try apply())
        for file in [other, portable(), moved] { XCTAssertEqual(try Data(contentsOf: file), player) }
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testKnownFixByIDWithIndependentOptOutAndBoundedLocalDetection() throws {
        try install()
        let known = ini("MGSDelta")
        var settings = PrefixSettings()
        settings.tuneShaderCompilation = false
        XCTAssertEqual(try apply(settings, id: "2417610"), 2)
        XCTAssertEqual(try String(contentsOf: known, encoding: .utf8), "[SystemSettings]\nr.pso.evictiontime=0\n")
        XCTAssertFalse(fm.fileExists(atPath: ini().path))
        settings.gameFixChanges.off = [.unrealEngine]
        try write(drive.appendingPathComponent("Games/Demo/steam_appid.txt"), Data("2417610\n".utf8))
        XCTAssertEqual(try apply(settings), 2)
        XCTAssertEqual(try String(contentsOf: known, encoding: .utf8), "[SystemSettings]\n")
        settings.gameFixChanges.off = []
        XCTAssertEqual(try apply(settings, id: "1"), 0, "an explicit prefix ID wins over a sidecar")
        XCTAssertEqual(try apply(settings), 2)
        try write(known, Data("[SystemSettings]\nr.pso.evictiontime=12\n".utf8))
        settings.gameFixes = false
        XCTAssertEqual(try apply(settings), 1)
        XCTAssertTrue(try String(contentsOf: known, encoding: .utf8).contains("evictiontime=12"))
        let app = drive.appendingPathComponent("Steam/steamapps")
        try write(app.appendingPathComponent("common/Delta/start.exe"))
        try write(app.appendingPathComponent("appmanifest_2417610.acf"), Data(#""installdir" "DELTA""#.utf8))
        settings.gameFixes = true
        XCTAssertEqual(try apply(settings, path: #"C:\Steam\steamapps\common\Delta\start.exe"#), 1)
        XCTAssertTrue(try String(contentsOf: known, encoding: .utf8).contains("evictiontime=12"))
        XCTAssertTrue(try String(contentsOf: ini("MGSDelta", "WindowsNoEditor"), encoding: .utf8).contains("evictiontime=0"))
    }

    func testInstalledManifestMatchesNonUnrealFixesButDoesNotGuessAnAmbiguousTitle() throws {
        let steam = drive.appendingPathComponent("Steam/steamapps")
        let path = #"C:\Steam\steamapps\common\Example\bin\Demo.exe"#
        try write(steam.appendingPathComponent("common/Example/bin/Demo.exe"))
        func detected() throws -> String? {
            var found: String?
            try DarwinFEXUnreal.apply(input: request(.init(), path: path), stateFD: descriptor) { found = $0 }
            return found
        }
        let manifest = Data(#""installdir" "EXAMPLE""#.utf8)
        try write(steam.appendingPathComponent("appmanifest_11440.acf"), manifest)
        XCTAssertEqual(try detected(), "11440")
        try write(steam.appendingPathComponent("appmanifest_10150.acf"), manifest)
        XCTAssertNil(try detected())
        try write(steam.appendingPathComponent("common/Example/steam_appid.txt"), Data("500810".utf8))
        XCTAssertEqual(try detected(), "500810")
    }

    func testInstalledMarkerOnlyReportsGuestFixesForTheClaimedProgram() throws {
        try install()
        var settings = PrefixSettings()
        settings.gameFixChanges.off = [.unrealEngine]
        let path = #"C:\Games\Demo\game.exe"#
        let folder = drive.appendingPathComponent("Games/Demo")
        let marker = folder.appendingPathComponent("steam_appid.txt")
        func detected(_ id: String? = nil) throws -> String? {
            var result: String?
            try DarwinFEXUnreal.apply(input: request(settings, path: path, id: id), stateFD: descriptor) { result = $0 }
            return result
        }
        try write(marker, Data("553850\n".utf8))
        XCTAssertNil(try detected(), "no installed executable")
        try write(folder.appendingPathComponent("game.exe"))
        XCTAssertEqual(try detected(), "553850")
        XCTAssertNil(try detected("1"), "explicit prefix ID wins")
        try write(marker, Data("500810".utf8))
        XCTAssertEqual(try detected(), "500810")
        for id in ["1", "2620", "3280350", "553850=1", "５５３８５０"] {
            try write(marker, Data(id.utf8))
            XCTAssertNil(try detected(), id)
        }
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testRejectsEscapingPathsAndDerivedProjectsWithoutTouchingOtherProfiles() throws {
        try install()
        for path in [#"Z:\Games\Demo.exe"#, #"C:Demo.exe"#, #"C:\..\Demo.exe"#, #"C:\.\Demo.exe"#,
                     #"C:\Games\\Demo.exe"#, #"C:\Games/../../Demo.exe"#, #"C:\Games\Demo.exe:alt.exe"#,
                     #"\\server\share\Demo.exe"#, #"C:\Games\Demo.exe "#, "C:\\Games\\bad\0.exe", "C:\\not.exe\\"] {
            XCTAssertThrowsError(try apply(path: path, id: "2417610"), path)
        }
        try write(exe.deletingLastPathComponent().appendingPathComponent("..-Win64-Shipping.exe"))
        XCTAssertThrowsError(try apply(path: #"C:\Games\Demo\Binaries\Win64\..-Win64-Shipping.exe"#))
        let outside = temp.appendingPathComponent("other-prefix/drive_c/users/user/AppData/Local/Demo/Saved/Config/Windows/Engine.ini")
        let other = drive.appendingPathComponent("users/other/AppData/Local/Demo/Saved/Config/Windows/Engine.ini")
        let sentinel = Data("private\n".utf8)
        for file in [outside, other] { try write(file, sentinel) }
        XCTAssertEqual(try apply(), 2)
        for file in [outside, other] { XCTAssertEqual(try Data(contentsOf: file), sentinel) }
    }

    func testRedirectedSourceOrDestinationComponentsAreRefusedAtEveryDepth() throws {
        try install()
        try write(ini(), Data("[SystemSettings]\n".utf8))
        let moved = temp.appendingPathComponent("redirected")
        let components = ["home", "home/prefix", "home/prefix/drive_c", "home/prefix/drive_c/Games",
                          "home/prefix/drive_c/Games/Demo/Binaries/Win64", "home/prefix/drive_c/users/user",
                          "home/prefix/drive_c/users/user/AppData/Local", "home/prefix/drive_c/users/user/AppData/Local/Demo"]
        for file in components.map({ state.appendingPathComponent($0) }) + [exe, ini().deletingLastPathComponent(), ini()] {
            try fm.moveItem(at: file, to: moved)
            try fm.createSymbolicLink(at: file, withDestinationURL: moved)
            XCTAssertThrowsError(try apply(), file.lastPathComponent)
            try fm.removeItem(at: file)
            try fm.moveItem(at: moved, to: file)
        }
        let marker = exe.deletingLastPathComponent().appendingPathComponent("steam_appid.txt")
        try fm.createSymbolicLink(at: marker, withDestinationURL: moved)
        XCTAssertThrowsError(try apply())
        XCTAssertEqual(try String(contentsOf: ini(), encoding: .utf8), "[SystemSettings]\n")
    }

    func testInvalidSiblingAndLinkedFilesFailBeforeEitherPlatformIsReplaced() throws {
        try install()
        let first = ini(), second = ini("Demo", "WindowsNoEditor")
        let original = Data("[SystemSettings]\nr.Other=1\n".utf8)
        try write(first, original)
        try write(second, Data([0, 0, 0]))
        XCTAssertThrowsError(try apply())
        try fm.removeItem(at: second)
        try fm.linkItem(at: first, to: second)
        XCTAssertThrowsError(try apply())
        try fm.removeItem(at: second)
        try write(second)
        let file = try FileHandle(forWritingTo: second)
        try file.truncate(atOffset: UInt64(TextFileContents.sizeLimit + 1))
        try file.close()
        XCTAssertThrowsError(try apply())
        try fm.removeItem(at: second)
        XCTAssertEqual(mkfifo(second.path, 0o600), 0)
        XCTAssertThrowsError(try apply())
        try fm.removeItem(at: second)
        try fm.createSymbolicLink(at: second, withDestinationURL: temp.appendingPathComponent("missing"))
        XCTAssertThrowsError(try apply())
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: first.deletingLastPathComponent().path), ["Engine.ini"])
    }

    func testNoFallbackToWorkingDirectoryOrUnclaimedState() throws {
        try install()
        let input = try request(PrefixSettings(), path: program)
        for fd in [Int32(-1), AT_FDCWD, 0, 1, 2] {
            XCTAssertThrowsError(try DarwinFEXUnreal.apply(input: input, stateFD: fd))
        }
        XCTAssertThrowsError(try DarwinFEXUnreal.apply(input: Data("{}".utf8), stateFD: descriptor))
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertThrowsError(try apply(), "an idle directory and owner file are not a runner claim")
        XCTAssertEqual(try inspect(program)?.root, .appData, "inspection never takes a runner lock")
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        try fm.removeItem(at: state.appendingPathComponent("runner.owner"))
        XCTAssertThrowsError(try apply())
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
    }

    func testASeparateWriterCannotUseTheRunnersClaimAndCommandsDoNotEdit() throws {
        try install()
        let data = try request(PrefixSettings(), path: program)
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        input["isCommand"] = true
        XCTAssertEqual(try DarwinFEXUnreal.apply(input: JSONSerialization.data(withJSONObject: input), stateFD: descriptor), 0)
        let other = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(other, 3)
        defer { close(other) }
        XCTAssertThrowsError(try DarwinFEXUnreal.apply(input: data, stateFD: other))
        XCTAssertFalse(fm.fileExists(atPath: user.appendingPathComponent("AppData").path))
        XCTAssertEqual(try apply(), 2)
        XCTAssertNotEqual(flock(other, LOCK_EX | LOCK_NB), 0, "the helper must not release the runner's lock")
    }
}
