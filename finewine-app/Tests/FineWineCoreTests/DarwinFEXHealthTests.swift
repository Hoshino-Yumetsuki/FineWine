// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

/// A disposable metadata folder and a separate synthetic guest. No executable runner or Wine.
final class DarwinFEXHealthTests: XCTestCase {
    private let sandbox = Sandbox()
    private let fm = FileManager.default
    private var prefix: Prefix!
    private var runtime: WineRuntime!
    private var health = PrefixHealth { _ in PrefixStore.minimumFreeBytes }
    private var root: URL { sandbox.root.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin") }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var guest: URL { state.appendingPathComponent("home/prefix") }
    private var drive: URL { guest.appendingPathComponent("drive_c") }
    private var devices: URL { guest.appendingPathComponent("dosdevices") }
    private var ready: URL { guest.appendingPathComponent(".finewine-ready") }
    private var stamp: URL { guest.appendingPathComponent(".update-timestamp") }
    private var registry: URL { guest.appendingPathComponent("system.reg") }
    private var kernel: URL { drive.appendingPathComponent("windows/system32/kernel32.dll") }

    override func setUpWithError() throws {
        var saved = PrefixMetadata(name: "Private name", runtimeID: RuntimeStore.fexRunnerID)
        saved.runnerTarget = RuntimeStore.fexTarget
        prefix = Prefix(metadata: saved, directory: sandbox.root.appendingPathComponent("Metadata", isDirectory: true))
        try write(metadata, JSONEncoder().encode(saved))
        var manifest = RuntimeManifest(id: RuntimeStore.fexRunnerID, name: "FEX", version: "1", wineVersion: "",
                                       formatVersion: 3)
        manifest.kind = "runner"
        manifest.runnerProtocol = RuntimeManifest.runnerProtocolVersion
        runtime = WineRuntime(manifest: manifest, root: sandbox.root.appendingPathComponent("Absent"), kind: .external)
        health.fexHealth = DarwinFEXHealth(environment: ["HOME": sandbox.root.path], home: sandbox.root, isolated: false)
    }

    private func write(_ file: URL, _ data: Data) throws {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func claim() throws {
        try write(owner, Data(DarwinFEXLocalDirectory.path(prefix.directory).utf8))
        for folder in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    }

    private func seed() throws {
        try claim()
        try write(stamp, Data("123\r\n".utf8))
        try write(registry, Data("registry".utf8))
        try write(kernel, Data([1]))
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        try write(ready, Data()) // wine-session.sh uses touch, not a versioned record.
    }

    private func expect(_ kind: PrefixHealth.Kind, _ severity: PrefixHealth.Severity, _ key: String,
                        file: StaticString = #filePath, line: UInt = #line) {
        let actual = health.check(prefix, runtime: runtime)
        XCTAssertEqual(actual, [.init(kind: kind, severity: severity, detail: tr(key))], file: file, line: line)
    }

    func testOnlyAnOwnedLocalTreeIsReportedInitializedAndSpaceIsMeasuredThere() throws {
        try seed()
        let original = try Data(contentsOf: owner), saved = try Data(contentsOf: metadata)
        let before = try fm.contentsOfDirectory(atPath: state.path).sorted()
        let target = state.path
        health.freeBytes = { url in
            XCTAssertEqual(url.path, target)
            return PrefixStore.minimumFreeBytes
        }
        expect(.fexLocalInitialized, .notice, "runner.fex.health_initialized")
        health.freeBytes = { url in
            XCTAssertEqual(url.path, target)
            return PrefixStore.minimumFreeBytes - 1
        }
        let findings = health.check(prefix, runtime: runtime)
        XCTAssertEqual(findings.map(\.kind), [.fexLocalInitialized, .lowDiskSpace])
        XCTAssertEqual(findings.map(\.severity), [.notice, .problem])
        XCTAssertFalse(findings.contains { $0.detail.contains(target) || $0.detail.contains(prefix.name) })
        XCTAssertEqual(try Data(contentsOf: owner), original)
        XCTAssertEqual(try Data(contentsOf: metadata), saved)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: state.path).sorted(), before)
        XCTAssertFalse(fm.fileExists(atPath: prefix.driveC.path))
    }

    func testMissingStateIsNotClaimedAndTimestampAloneIsNotReady() throws {
        health.freeBytes = { _ in XCTFail("No verified volume"); return nil }
        expect(.notInitialized, .notice, "runner.fex.health_new")
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        expect(.notInitialized, .notice, "runner.fex.health_new")
        XCTAssertFalse(fm.fileExists(atPath: state.path))
        try claim()
        health.freeBytes = { _ in nil }
        expect(.notInitialized, .notice, "runner.fex.health_new")
        XCTAssertFalse(fm.fileExists(atPath: guest.path))
        try seed()
        try fm.removeItem(at: ready)
        expect(.notInitialized, .notice, "runner.fex.health_new")
        XCTAssertFalse(fm.fileExists(atPath: ready.path))
    }

    func testReadyMarkerDoesNotMaskIncompleteBootstrapOrMissingDrive() throws {
        try seed()
        for file in [registry, stamp, kernel] {
            let saved = try Data(contentsOf: file)
            try fm.removeItem(at: file)
            expect(.notInitialized, .problem, "runner.fex.health_incomplete")
            try write(file, saved)
        }
        try write(registry, Data())
        expect(.notInitialized, .problem, "runner.fex.health_incomplete")
        try fm.moveItem(at: drive, to: guest.appendingPathComponent("old"))
        expect(.missingDriveC, .problem, "runner.fex.health_drive")
    }

    func testDOSLinksMustMatchLiteralGuestTargets() throws {
        try seed()
        for (name, valid) in [("c:", "../drive_c"), ("z:", "/")] {
            let url = devices.appendingPathComponent(name)
            try fm.removeItem(at: url)
            expect(.driveCLink, .problem, "runner.fex.health_link")
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: valid + "extra")
            expect(.driveCLink, .problem, "runner.fex.health_link")
            try fm.removeItem(at: url)
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: valid)
        }
        expect(.fexLocalInitialized, .notice, "runner.fex.health_initialized")
    }

    func testOwnerAndMetadataMustMatchBeforeInspectingGuest() throws {
        try seed()
        health.freeBytes = { _ in XCTFail("Unverified state"); return nil }
        let saved = try Data(contentsOf: metadata)
        for change in ["id", "runtimeID", "runnerTarget"] {
            var other = prefix.metadata
            if change == "id" { other.id = UUID() }
            if change == "runtimeID" { other.runtimeID = "wine" }
            if change == "runnerTarget" { other.runnerTarget = nil }
            try write(metadata, JSONEncoder().encode(other))
            expect(.fexIdentityConflict, .problem, "runner.fex.health_conflict")
        }
        try write(metadata, saved)
        for name in ["drive_c", "system.reg", "dosdevices"] {
            let marker = prefix.directory.appendingPathComponent(name)
            try fm.createSymbolicLink(atPath: marker.path, withDestinationPath: "missing")
            expect(.fexIdentityConflict, .problem, "runner.fex.health_conflict")
            try fm.removeItem(at: marker)
        }
        try write(owner, Data((prefix.directory.path + "\n").utf8))
        expect(.fexIdentityConflict, .problem, "runner.fex.health_conflict")
        try fm.removeItem(at: owner)
        expect(.fexUntrusted, .problem, "runner.fex.health_untrusted")
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testSharedReadLockIsNonblockingAndHeldUntilTheCheckFinishes() throws {
        try seed()
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Open state") }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        health.freeBytes = { _ in XCTFail("Locked state"); return nil }
        expect(.fexBusy, .notice, "runner.fex.busy")
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        health.freeBytes = { _ in nil }
        expect(.fexLocalInitialized, .notice, "runner.fex.health_initialized")
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        health.freeBytes = { _ in
            let result = flock(fd, LOCK_EX | LOCK_NB)
            let error = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(error, EWOULDBLOCK)
            return nil
        }
        expect(.fexLocalInitialized, .notice, "runner.fex.health_initialized")
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    }

    func testRedirectedOrSharedFilesAndWritableDirectoriesAreUntrusted() throws {
        try seed()
        for url in [metadata, owner, root, state, guest, drive, devices, ready, stamp, registry, kernel] {
            let old = url.deletingLastPathComponent().appendingPathComponent("saved")
            try fm.moveItem(at: url, to: old)
            try fm.createSymbolicLink(at: url, withDestinationURL: old)
            expect(.fexUntrusted, .problem, "runner.fex.health_untrusted")
            try fm.removeItem(at: url)
            try fm.moveItem(at: old, to: url)
        }
        for url in [metadata, owner, ready, registry, kernel] {
            let alias = sandbox.root.appendingPathComponent("alias")
            try fm.linkItem(at: url, to: alias)
            expect(.fexUntrusted, .problem, "runner.fex.health_untrusted")
            try fm.removeItem(at: alias)
        }
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: drive.path)
        expect(.fexUntrusted, .problem, "runner.fex.health_untrusted")
    }

    func testChangedOwnerDiscardsResultAndDoesNotReportSpace() throws {
        try seed()
        let file = owner
        health.freeBytes = { _ in
            do { try Data("changed".utf8).write(to: file) } catch { XCTFail("\(error)") }
            return 0
        }
        expect(.fexIdentityConflict, .problem, "runner.fex.health_conflict")
    }

    func testMatchingRuntimeAndSameHomeSelectionAsShaderCachesAreRequired() throws {
        try seed()
        let other = sandbox.root.appendingPathComponent("Other", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        health.fexHealth = DarwinFEXHealth(environment: ["HOME": other.path], home: sandbox.root, isolated: false)
        expect(.notInitialized, .notice, "runner.fex.health_new")
        let env = ["HOME": other.path, FineWinePaths.homeOverrideVariable: sandbox.root.path]
        health.fexHealth = DarwinFEXHealth(environment: env, home: other, isolated: true)
        expect(.fexLocalInitialized, .notice, "runner.fex.health_initialized")
        let caches = try DarwinFEXShaderCaches(environment: env, home: other, isolated: true)
        let selected = try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: false) { _, url, _, _ in url }
        XCTAssertEqual(selected?.path, state.path)
        for path in ["relative", sandbox.root.path + "/../escape", sandbox.root.path + "/Library/CloudStorage/provider"] {
            health.fexHealth = DarwinFEXHealth(environment: ["HOME": path], home: sandbox.root, isolated: false)
            expect(.fexUntrusted, .problem, "runner.fex.health_untrusted")
        }
        XCTAssertEqual(health.check(prefix).map(\.kind), [.runnerNotChecked])
        runtime.manifest.kind = "wine"
        XCTAssertEqual(health.check(prefix, runtime: runtime).map(\.kind), [.runnerNotChecked])
        runtime.manifest.kind = "runner"
        runtime.manifest.id = "other"
        XCTAssertEqual(health.check(prefix, runtime: runtime).map(\.kind), [.runnerNotChecked])
    }
}
