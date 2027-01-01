// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// Simulate capacity on two different volumes without filling a disk or starting a runner.
final class DarwinFEXCreationVolumeTests: XCTestCase {
    private let sandbox = Sandbox()
    private let volumes = FakeVolumes()
    private let fm = FileManager.default
    private let minimum = PrefixStore.minimumFreeBytes
    private let fex = RuntimeStore.fexRunnerID
    private var home: URL { sandbox.root.appendingPathComponent("Runner Home", isDirectory: true) }
    private var root: URL { home.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin", isDirectory: true) }
    private var metadata: URL { sandbox.root.appendingPathComponent("External/Metadata", isDirectory: true) }

    private func directory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func setUpWithError() throws {
        try directory(home)
        volumes.list = [VolumeInfo(root: sandbox.root, uuid: "A", name: "Metadata", fileSystem: "apfs",
                                   isInternal: true, availableBytes: 10 * minimum)]
    }

    private func makeStore(bytes: Int64?, at expected: URL? = nil, environment: [String: String] = [:],
                           isolated: Bool = false) -> PrefixStore {
        var result = PrefixStore(paths: sandbox.paths, volumes: volumes)
        result.fexCreationVolume = DarwinFEXCreationVolume(environment: environment, home: home, isolated: isolated) { fd in
            guard let expected else { XCTFail("Unexpected capacity query"); return nil }
            var opened = stat(), wanted = stat()
            XCTAssertEqual(fstat(fd, &opened), 0)
            XCTAssertEqual(lstat(expected.path, &wanted), 0)
            XCTAssertEqual(opened.st_dev, wanted.st_dev)
            XCTAssertEqual(opened.st_ino, wanted.st_ino)
            return bytes
        }
        return result
    }

    func testLowStateSpaceDespiteAmpleMetadataSpaceLeavesNoRegistrationOrGuest() throws {
        let store = makeStore(bytes: minimum - 1, at: home)
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let expected = tr("location.err_low_space", "FEX " + tr("tools.c_drive_label"), format(minimum - 1), format(minimum))
        for place in [PrefixPlace.thisMac, .customFolder(metadata)] {
            XCTAssertThrowsError(try store.create(name: "New", runtimeID: fex, place: place)) { error in
                XCTAssertEqual(error as? FineWineError, FineWineError(expected))
            }
        }
        XCTAssertTrue(store.drives.customFolders.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: sandbox.paths.root.path))
        XCTAssertFalse(fm.fileExists(atPath: metadata.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
    }

    func testOnlyStateNeedsWineCapacityAndExactThresholdSuffices() throws {
        volumes.list[0].availableBytes = 1_000_000
        try directory(root)
        let store = makeStore(bytes: minimum, at: root)
        let prefix = try store.create(name: "New", runtimeID: fex, place: .customFolder(metadata))
        XCTAssertEqual(prefix.directory.deletingLastPathComponent().path, metadata.path)
        XCTAssertEqual(store.load(directory: prefix.directory)?.id, prefix.id)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: prefix.directory.path), [PrefixStore.metadataName])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testMountedMetadataDriveDoesNotSubstituteForTheStateVolume() throws {
        let external = VolumeInfo(root: metadata, uuid: "B", name: "External", fileSystem: "apfs",
                                  isInternal: false, availableBytes: 10 * minimum)
        try directory(metadata)
        volumes.list.append(external)
        let store = makeStore(bytes: 0, at: home)
        let place = try store.drives.use(external)
        XCTAssertThrowsError(try store.create(name: "New", runtimeID: fex, place: place))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: PrefixDriveStore.prefixesFolder(on: external).path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
        XCTAssertNoThrow(try store.create(name: "New", runtimeID: "wine", place: place))
    }

    func testNearestAncestorTracksOverrideAndMissingDualDevHome() throws {
        let other = sandbox.root.appendingPathComponent("Override", isDirectory: true)
        let support = other.appendingPathComponent("Library/Application Support", isDirectory: true)
        try directory(support)
        let env = ["HOME": home.path, FineWinePaths.homeOverrideVariable: other.path]
        let chosen = makeStore(bytes: minimum, at: support, environment: env, isolated: true)
        _ = try chosen.create(name: "Override", runtimeID: fex)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: support.path), [])
        let dev = makeStore(bytes: minimum, at: home, environment: ["HOME": other.path], isolated: true)
        _ = try dev.create(name: "Isolated", runtimeID: fex)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
        let shell = makeStore(bytes: minimum, at: support, environment: ["HOME": other.path])
        _ = try shell.create(name: "Shell", runtimeID: fex)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: support.path), [])
    }

    func testUnsafeStatePathIsNotFollowedOrTreatedAsMissing() throws {
        try directory(root)
        let store = makeStore(bytes: nil)
        for url in [root, root.deletingLastPathComponent(), home.appendingPathComponent("Library"), home] {
            let real = url.deletingLastPathComponent().appendingPathComponent("saved")
            try fm.moveItem(at: url, to: real)
            try fm.createSymbolicLink(at: url, withDestinationURL: real)
            XCTAssertThrowsError(try store.create(name: "Redirected", runtimeID: fex))
            try fm.removeItem(at: url)
            try fm.moveItem(at: real, to: url)
        }
        let support = root.deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: support.path)
        XCTAssertThrowsError(try store.create(name: "Writable ancestor", runtimeID: fex))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertThrowsError(try store.create(name: "Not private", runtimeID: fex))
        try fm.removeItem(at: root)
        try fm.createSymbolicLink(atPath: root.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try store.create(name: "Dangling", runtimeID: fex))
        try fm.removeItem(at: root)
        try Data().write(to: URL(fileURLWithPath: root.path, isDirectory: false))
        XCTAssertThrowsError(try store.create(name: "Not a folder", runtimeID: fex))
        XCTAssertFalse(fm.fileExists(atPath: sandbox.paths.root.path))
    }

    func testUnsafeHomesAndMetadataAliasesCannotCreateState() throws {
        for path in ["relative", home.path + "/../escape", home.path + "/Library/CloudStorage/example"] {
            let invalid = makeStore(bytes: nil, environment: ["HOME": path])
            XCTAssertThrowsError(try invalid.create(name: "Unsafe", runtimeID: fex))
        }
        let store = makeStore(bytes: nil)
        XCTAssertThrowsError(try store.create(name: "Nested", runtimeID: fex, place: .customFolder(root)))
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try directory(root)
        let link = sandbox.root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertThrowsError(try store.create(name: "Alias", runtimeID: fex, place: .customFolder(link)))
        XCTAssertTrue(store.drives.customFolders.isEmpty)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testUnknownCapacityDoesNotFallBackToMetadataVolume() throws {
        for bytes in [nil, -1] as [Int64?] {
            let store = makeStore(bytes: bytes, at: home)
            XCTAssertThrowsError(try store.create(name: "Unknown", runtimeID: fex)) { error in
                XCTAssertEqual(error as? FineWineError, FineWineError(tr("error.destination_unavailable")))
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: sandbox.paths.root.path))
    }

    func testWineAndOtherRunnersStillUseTheSelectedFolder() throws {
        let store = makeStore(bytes: nil)
        for runtime in [nil, "wine", "other-runner"] as [String?] {
            volumes.list[0].availableBytes = minimum - 1
            XCTAssertThrowsError(try store.create(name: runtime ?? "Default", runtimeID: runtime))
            volumes.list[0].availableBytes = minimum
            _ = try store.create(name: runtime ?? "Default", runtimeID: runtime)
        }
        XCTAssertEqual(store.list().count, 3)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
    }

    func testRealCapacityProbeIsReadOnlyBeforeFirstLaunch() throws {
        let probe = DarwinFEXCreationVolume(environment: [:], home: home, isolated: false)
        let free = try probe.freeBytes(metadataFolder: metadata)
        var volume = statfs()
        XCTAssertEqual(statfs(home.path, &volume), 0)
        XCTAssertGreaterThanOrEqual(free, 0)
        XCTAssertEqual(free % Int64(volume.f_bsize), 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
    }
}
