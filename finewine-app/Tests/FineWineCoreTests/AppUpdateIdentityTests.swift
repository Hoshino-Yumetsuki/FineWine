import XCTest
@testable import FineWineCore

/// Plist-only fixtures: no executable, network, signing, running app or relaunch.
final class AppUpdateIdentityTests: XCTestCase {
    private let standard = "io.github.stoicswe.FineWine"
    private let isolated = "io.github.stoicswe.FineWine.DualDev"

    func testIsolationDoesNotDependOnChannelOrBothMarkersBeingPresent() {
        XCTAssertEqual(UpdateInstaller.bundleIdentifier, standard)
        for channel in ["release", "beta", "nightly", "dev"] {
            var info: [String: Any] = ["CFBundleIdentifier": standard, "FineWineChannel": channel]
            XCTAssertFalse(AppUpdateIdentity(info: info).isIsolated)
            info["FineWineIsolatedDevelopment"] = false
            XCTAssertFalse(AppUpdateIdentity(info: info).isIsolated)
            info["CFBundleIdentifier"] = isolated
            XCTAssertTrue(AppUpdateIdentity(info: info).isIsolated)
        }
        XCTAssertTrue(AppUpdateIdentity(info: ["CFBundleIdentifier": isolated]).isIsolated)
        for flag in [true, 1, "1"] as [Any] {
            XCTAssertTrue(AppUpdateIdentity(info: ["CFBundleIdentifier": standard,
                                                   "FineWineIsolatedDevelopment": flag]).isIsolated)
        }
    }

    private func write(_ info: [String: Any], to app: URL) throws {
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    }

    func testOnlyMatchingStandardBundlesQualifyRegardlessOfNamesAndChannels() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appendingPathComponent("Renamed.app")
        let incoming = root.appendingPathComponent("FineWine.app")
        try write(["CFBundleIdentifier": standard, "FineWineChannel": "dev"], to: installed)
        try write(["CFBundleIdentifier": standard, "FineWineChannel": "release",
                   "FineWineIsolatedDevelopment": false], to: incoming)
        XCTAssertNoThrow(try UpdateInstaller.validateReplacement(installed: installed, with: incoming))
        try write(["CFBundleIdentifier": isolated], to: installed)
        try write(["CFBundleIdentifier": isolated], to: incoming)
        XCTAssertThrowsError(try UpdateInstaller.validateReplacement(installed: installed, with: incoming))
        try write(["CFBundleIdentifier": "example.other"], to: installed)
        try write(["CFBundleIdentifier": "example.other"], to: incoming)
        XCTAssertThrowsError(try UpdateInstaller.validateReplacement(installed: installed, with: incoming))
    }

    func testReplaceRechecksBothPlistsBeforeMovingOrRemovingAnything() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appendingPathComponent("Installed.app")
        let incoming = root.appendingPathComponent("Candidate.app")
        let aside = root.appendingPathComponent(".FineWine-previous-\(ProcessInfo.processInfo.processIdentifier).app")
        try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        let regular = ["CFBundleIdentifier": standard]
        let invalid: [[String: Any]] = [["CFBundleIdentifier": isolated, "FineWineIsolatedDevelopment": true],
                                        ["CFBundleIdentifier": isolated],
                                        ["CFBundleIdentifier": standard, "FineWineIsolatedDevelopment": 1],
                                        ["CFBundleIdentifier": "example.other"], [:]]
        for changed in [installed, incoming] {
            for info in invalid {
                try write(regular, to: installed)
                try write(regular, to: incoming)
                try UpdateInstaller.validateReplacement(installed: installed, with: incoming)
                try write(info, to: changed)
                let plists = [installed, incoming].map { $0.appendingPathComponent("Contents/Info.plist") }
                let before = try plists.map { try Data(contentsOf: $0) }
                XCTAssertThrowsError(try UpdateInstaller.replace(installed: installed, with: incoming) { _ in
                    XCTFail("A rejected update must not enter the replacement step")
                })
                XCTAssertEqual(try plists.map { try Data(contentsOf: $0) }, before)
                XCTAssertTrue(fm.fileExists(atPath: aside.path))
            }
        }
        try fm.removeItem(at: incoming.appendingPathComponent("Contents/Info.plist"))
        XCTAssertThrowsError(try UpdateInstaller.validateReplacement(installed: installed, with: incoming))
    }
}
