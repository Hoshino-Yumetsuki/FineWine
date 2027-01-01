import FineWineCore
import XCTest
@testable import FineWine

/// Both paths use private preferences and an in-memory feed. No windows or network.
final class IsolatedUpdateTests: XCTestCase {
    @MainActor
    func testIsolatedIgnoresSavedOptInAndManualCheckOnlyShowsLocalInformation() async throws {
        let suite = "FineWine-update-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let last = Date(timeIntervalSince1970: 1234)
        defaults.set(true, forKey: "UpdateChecksAutomatically")
        defaults.set("nightly", forKey: "UpdateChannel")
        defaults.set(last, forKey: "UpdateLastChecked")
        let info: [String: Any] = ["CFBundleIdentifier": "io.github.stoicswe.FineWine.DualDev",
                                   "FineWineIsolatedDevelopment": true]
        let model = UpdateModel(identity: AppUpdateIdentity(info: info), defaults: defaults) {
            XCTFail("An isolated build must not request the standard feed")
            return []
        }
        var presentations = 0
        model.openUpdateWindow = { presentations += 1 }
        model.start()
        model.channel = .release
        model.checksAutomatically = false
        XCTAssertTrue(defaults.bool(forKey: "UpdateChecksAutomatically"))
        model.checksAutomatically = true
        XCTAssertFalse(model.checksAutomatically)
        XCTAssertFalse(model.canUpdate)
        await model.check(manual: false)
        XCTAssertEqual(presentations, 0)
        await model.check(manual: true)
        await model.install(closingPrograms: true)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.offer)
        XCTAssertNil(model.lastChecked)
        XCTAssertTrue(model.log.isEmpty)
        XCTAssertEqual(defaults.string(forKey: "UpdateChannel"), "nightly")
        XCTAssertEqual(defaults.object(forKey: "UpdateLastChecked") as? Date, last)
    }

    @MainActor
    func testRegularAppStillOffersReleasesAndHonorsSkipUnlessManual() async throws {
        let suite = "FineWine-update-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let release = ReleaseInfo(tag: "2.0", name: "Fixture", publishedAt: .distantFuture, assets: [
            .init(name: "FineWine-2.0.zip", size: 1, downloadURL: URL(fileURLWithPath: "/unused"))
        ])
        let identity = AppUpdateIdentity(info: ["CFBundleIdentifier": UpdateInstaller.bundleIdentifier])
        let model = UpdateModel(identity: identity, defaults: defaults) { [release] in [release] }
        XCTAssertTrue(model.canUpdate)
        XCTAssertTrue(model.checksAutomatically)
        model.channel = .release
        await model.check(manual: false)
        XCTAssertEqual(model.phase, .available)
        XCTAssertEqual(model.offer?.release, release)
        XCTAssertNotNil(model.lastChecked)
        model.skip()
        await model.check(manual: false)
        XCTAssertNil(model.offer)
        model.checksAutomatically = false
        await model.check(manual: true)
        XCTAssertEqual(model.offer?.release, release)
        XCTAssertFalse(model.checksAutomatically)
    }
}
