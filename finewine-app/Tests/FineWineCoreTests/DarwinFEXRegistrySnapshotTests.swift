// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// All paths, including the runner's HOME and any redirect targets, are fixtures.
final class DarwinFEXRegistrySnapshotTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private var prefix: Prefix!
    private var caches: DarwinFEXShaderCaches!
    private var root: URL { sandbox.root.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin") }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var guest: URL { state.appendingPathComponent("home/prefix", isDirectory: true) }
    private var user: URL { guest.appendingPathComponent("user.reg") }
    private var system: URL { guest.appendingPathComponent("system.reg") }
    private let machine = #"""
    WINE REGISTRY Version 2
    [Software\\Microsoft\\Windows NT\\CurrentVersion] 1
    "CurrentBuild"="19045"
    "CurrentBuildNumber"="19045"
    """#

    override func setUpWithError() throws {
        var saved = PrefixMetadata(name: "Offline", runtimeID: RuntimeStore.fexRunnerID)
        saved.runnerTarget = RuntimeStore.fexTarget
        saved.settings.windowsVersion = .win7
        saved.settings.windowsBuild = "7601"
        saved.settings.dpi = 144
        saved.settings.virtualDesktop = VirtualDesktop(width: 1024, height: 768)
        prefix = Prefix(metadata: saved, directory: sandbox.root.appendingPathComponent("Metadata", isDirectory: true))
        caches = try DarwinFEXShaderCaches(environment: ["HOME": sandbox.root.path], home: sandbox.root,
                                           isolated: false)
        try write(metadata, JSONEncoder().encode(saved))
    }

    private func write(_ file: URL, _ data: Data) throws {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func seed() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        try write(user, Data(WineRegistryReaderTests.sample.utf8))
        try write(system, Data(machine.utf8))
        for folder in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    }

    private func read() -> PrefixRegistrySnapshot? {
        DarwinFEXRegistrySnapshot.read(for: prefix, caches: caches)
    }

    func testOnlyGuestHivesContributeAndMatchTheOrdinaryWineReader() throws {
        try seed()
        let extra = #"""
        [Software\\Wine\\Mac Driver] 1
        "RetinaMode"="Yes"
        [Software\\Wine\\Explorer]
        "Desktop"="Default"
        [Software\\Wine\\Explorer\\Desktops]
        "Default"="1600x900"
        [SOFTWARE\\WINE\\DLLOVERRIDES]
        "D3D11"="builtin"
        "テスト"="native,builtin"
        "Binary"=dword:00000001
        [Software\\Wine\\AppDefaults\\Other.exe]
        "Version"="winxp"
        """#
        let text = (WineRegistryReaderTests.sample + "\n" + extra).replacingOccurrences(of: "\n", with: "\r\n")
        try write(user, Data(text.utf8))
        let files = [metadata, owner, user, system]
        let before = try files.map { try Data(contentsOf: $0) }
        let snapshot = try XCTUnwrap(read())
        XCTAssertEqual(snapshot, PrefixRegistrySnapshot.read(prefix: guest))
        XCTAssertEqual(snapshot.windowsVersion, "win10")
        XCTAssertEqual(snapshot.windowsBuild, "19045")
        XCTAssertEqual(snapshot.dpi, 120)
        XCTAssertEqual(snapshot.retinaMode, true)
        XCTAssertEqual(snapshot.virtualDesktop, "1600x900")
        XCTAssertEqual(snapshot.dllOverrides, ["d3d11": "builtin", "winemenubuilder.exe": "", "テスト": "native,builtin"])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        XCTAssertFalse(fm.fileExists(atPath: guest.appendingPathComponent("drive_c").path))
    }

    func testScopedBuildOverridesMachineOnlyWithVersionAndRereadsChanges() throws {
        try seed()
        let preset = #"""
        WINE REGISTRY Version 2
        [Software\\Wine]
        "Version"="win11"
        "VersionBuild"=dword:000065f4
        [Control Panel\\Desktop]
        "LogPixels"=dword:000000c0
        [Software\\Wine\\Explorer\\Desktops]
        "Default"="800x600"
        """#
        try write(user, Data(preset.utf8))
        let snapshot = try XCTUnwrap(read())
        XCTAssertEqual(snapshot.windowsVersion, "win11")
        XCTAssertEqual(snapshot.windowsBuild, "26100")
        XCTAssertEqual(PrefixRegistrySnapshot.read(prefix: guest).windowsBuild, "19045",
                       "Ordinary Wine still reads CurrentBuild, not the FEX preset DWORD")
        XCTAssertEqual(snapshot.dpi, 192)
        XCTAssertNil(snapshot.retinaMode)
        XCTAssertNil(snapshot.virtualDesktop, "A remembered size is not an enabled desktop")
        try write(user, Data(preset.replacingOccurrences(of: #""Version"="win11""#, with: "").utf8))
        XCTAssertEqual(read()?.windowsBuild, "19045")
        try fm.removeItem(at: user)
        let fallback = #"""
        WINE REGISTRY Version 2
        [Software\\Microsoft\\Windows NT\\CurrentVersion]
        "CurrentBuildNumber"="22631"
        """#
        try write(system, Data(fallback.utf8))
        var expected = PrefixRegistrySnapshot()
        expected.windowsBuild = "22631"
        XCTAssertEqual(read(), expected)
        XCTAssertNil(PrefixRegistrySnapshot.read(prefix: guest).windowsBuild,
                     "CurrentBuildNumber is only a fallback for FEX")
        try fm.removeItem(at: system)
        try write(user, Data(WineRegistryReaderTests.sample.utf8))
        XCTAssertEqual(read()?.windowsVersion, "win10")
        XCTAssertNil(read()?.windowsBuild)
    }

    func testSharedFieldsKeepOrdinaryWineSemanticsSeparateFromFEX() throws {
        try seed()
        let text = #"""
        WINE REGISTRY Version 2
        [Software\\Wine\\Explorer]
        "Desktop"="Game"
        [Software\\Wine\\Explorer\\Desktops]
        "Default"="800x600"
        "Game"="1920x1080"
        [Software\\Wine\\Mac Driver]
        "RetinaMode"="yellow"
        [Software\\Wine\\DllOverrides]
        "disabled"=""
        "bad"="one\ntwo"
        [Control Panel\\Desktop]
        "LogPixels"=dword:00000090
        """#
        try write(user, Data(text.utf8))
        let wine = PrefixRegistrySnapshot.read(prefix: guest)
        XCTAssertEqual(wine.virtualDesktop, "800x600")
        XCTAssertEqual(wine.retinaMode, true, "Wine's existing parser tests the y prefix")
        XCTAssertEqual(wine.dllOverrides, ["disabled": "", "bad": "one\ntwo"])
        let fex = try XCTUnwrap(read())
        XCTAssertEqual(fex.virtualDesktop, "1920x1080")
        XCTAssertNil(fex.retinaMode)
        XCTAssertEqual(fex.dllOverrides, ["disabled": ""])
        XCTAssertEqual(fex.dpi, 144)
        XCTAssertEqual(fex.dpi, wine.dpi)
        XCTAssertEqual(fex.windowsBuild, wine.windowsBuild)
    }

    func testNoGuessFromSettingsMetadataFolderUserDefaultsOrUnrelatedData() throws {
        try write(prefix.directory.appendingPathComponent("user.reg"), Data(WineRegistryReaderTests.sample.utf8))
        XCTAssertNil(read())
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try seed()
        try fm.removeItem(at: user)
        try fm.removeItem(at: system)
        try write(guest.appendingPathComponent("userdef.reg"), Data(WineRegistryReaderTests.sample.utf8))
        XCTAssertNil(read())
        XCTAssertFalse(fm.fileExists(atPath: user.path))
        XCTAssertFalse(fm.fileExists(atPath: system.path))
        for text in ["", "bad data", "WINE REGISTRY Version 2\n[Other]\n\"Version\"=\"win10\"",
                     "WINE REGISTRY Version 2\n[Software\\\\Wine]\n\"Version\"=\"\"",
                     "WINE REGISTRY Version 2\n[Software\\\\Wine]\n\"Version\"=dword:00000001"] {
            try write(user, Data(text.utf8))
            XCTAssertNil(read())
        }
    }

    func testOnlyBoundedReportSectionsAreParsed() throws {
        try seed()
        let unrelated = "[Unrelated]\n\"Blob\"=\"" + String(repeating: "x", count: 1 << 20) + "\"\n"
        try write(user, Data((unrelated + WineRegistryReaderTests.sample).utf8))
        XCTAssertEqual(read()?.dpi, 120)
        let selected = unrelated.replacingOccurrences(of: "[Unrelated]", with: #"[Software\\Wine\\DllOverrides]"#)
        try write(user, Data(selected.utf8))
        XCTAssertNil(read())
    }

    func testBusyMissingOwnerWrongMetadataAndWrongRuntimeAreUnavailable() throws {
        try seed()
        let lock = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(read())
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        XCTAssertNotNil(read())
        let saved = prefix.metadata
        prefix.metadata.runnerTarget = "other"
        XCTAssertNil(read())
        prefix.metadata = saved
        var stale = saved
        stale.id = UUID()
        try write(metadata, JSONEncoder().encode(stale))
        XCTAssertNil(read())
        stale = saved
        stale.runtimeID = "wine"
        try write(metadata, JSONEncoder().encode(stale))
        XCTAssertNil(read())
        try write(metadata, JSONEncoder().encode(saved))
        try write(owner, Data(sandbox.root.path.utf8))
        XCTAssertNil(read())
        try fm.removeItem(at: owner)
        XCTAssertNil(read())
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testRedirectedDirectoriesHivesAndHardLinksCannotYieldPartialReports() throws {
        try seed()
        let moved = sandbox.root.appendingPathComponent("Elsewhere")
        let redirects = [root, state, prefix.directory, owner, metadata, state.appendingPathComponent("home"),
                         guest, user, system]
        for url in redirects {
            try fm.moveItem(at: url, to: moved)
            try fm.createSymbolicLink(at: url, withDestinationURL: moved)
            XCTAssertNil(read(), url.lastPathComponent)
            try fm.removeItem(at: url)
            try fm.moveItem(at: moved, to: url)
        }
        for url in [user, system] {
            try fm.linkItem(at: url, to: moved)
            XCTAssertNil(read())
            try fm.removeItem(at: moved)
        }
        XCTAssertNotNil(read())
        try fm.removeItem(at: user)
        try fm.createSymbolicLink(at: user, withDestinationURL: moved)
        XCTAssertNil(read(), "A dangling link is not a missing hive")
    }

    func testUnsafePermissionsSpecialFilesAndOversizeAreRefused() throws {
        try seed()
        for url in [state, state.appendingPathComponent("home"), guest, user, system] {
            let mode = try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: url.path)
            XCTAssertNil(read())
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        XCTAssertNotNil(read())
        try fm.removeItem(at: user)
        XCTAssertEqual(mkfifo(user.path, 0o600), 0)
        XCTAssertNil(read())
        try fm.removeItem(at: user)
        try write(user, Data(WineRegistryReaderTests.sample.utf8))
        for (file, limit) in [(user, 16 << 20), (system, 32 << 20)] {
            let saved = try Data(contentsOf: file)
            XCTAssertEqual(truncate(file.path, off_t(limit + 1)), 0)
            XCTAssertNil(read())
            try write(file, saved)
        }
        try write(user, Data(WineRegistryReaderTests.sample.utf8) + Data([0]))
        XCTAssertNil(read())
    }
}
