import FineWineCore
import XCTest
@testable import FineWine

/// No AppModel initialization, clock sleeps, installed runtimes or user folders.
final class PrefixSizeCacheTests: XCTestCase {
    private func guest() -> Prefix {
        var metadata = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = RuntimeStore.fexTarget
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/guest", isDirectory: true))
    }

    private func target(_ prefix: Prefix, blocked: Bool = false, revision: Int = 0) -> PrefixSizeTarget? {
        PrefixSizeTarget(prefix, onRunner: true, blocked: blocked, revision: revision)
    }

    func testOnlyIdleX64CanUseGuestAccountingAndNoRunnerFallsBackToWine() {
        var prefix = guest()
        XCTAssertNotNil(target(prefix))
        XCTAssertNil(target(prefix, blocked: true))
        for invalid in [nil, "", "X64", "arm64"] as [String?] {
            prefix.metadata.runnerTarget = invalid
            XCTAssertNil(PrefixSizeTarget(prefix, onRunner: false, blocked: false, revision: 0))
        }
        prefix.metadata.runtimeID = "another-runner"
        XCTAssertNil(target(prefix))
        prefix.metadata.runtimeID = "wine"
        prefix.metadata.runnerTarget = nil
        XCTAssertNotNil(PrefixSizeTarget(prefix, onRunner: false, blocked: false, revision: 0))
    }

    func testSameUUIDDoesNotCarrySizesAcrossStorageChanges() throws {
        let guest = guest()
        let original = try XCTUnwrap(target(guest))
        var cache = PrefixSizeCache()
        let request = cache.begin(original)
        cache.finish(request, .success(42), current: original)
        var renamed = guest, moved = guest, remounted = guest, shared = guest
        renamed.metadata.name = "Changed label"
        moved.directory.appendPathComponent("moved")
        remounted.place = .drive("another-volume")
        shared.metadata.settings.keepsFEXDownloadsPrivate = false
        XCTAssertEqual(cache.bytes(for: try XCTUnwrap(target(renamed))), 42)
        for changed in [target(moved), target(remounted), target(shared), target(guest, revision: 1), target(self.guest())] {
            let next = try XCTUnwrap(changed)
            XCTAssertNil(cache.bytes(for: next))
            XCTAssertTrue(cache.due(next))
        }
        let late = cache.begin(original)
        cache.finish(late, .success(99), current: target(moved))
        XCTAssertNil(cache.bytes(for: original))
    }

    func testRootReportSupersedesBackgroundScanAndRemovalRevokesRequests() throws {
        let target = try XCTUnwrap(target(guest()))
        var cache = PrefixSizeCache()
        let slow = cache.begin(target)
        XCTAssertFalse(cache.due(target))
        let refresh = cache.begin(target)
        XCTAssertTrue(slow.isCancelled)
        XCTAssertFalse(refresh.isCancelled)
        cache.finish(refresh, .success(77), current: target)
        cache.finish(slow, .success(3), current: target)
        XCTAssertEqual(cache.bytes(for: target), 77)
        let cancelled = cache.begin(target)
        cache.finish(cancelled, .failure(.cancelled), current: target)
        XCTAssertEqual(cache.bytes(for: target), 77)
        let beforeLaunch = cache.begin(target)
        cache.retain([]) // Started, detached or deleted, then listed again with the same ID.
        XCTAssertTrue(beforeLaunch.isCancelled)
        cache.finish(beforeLaunch, .success(100), current: target)
        XCTAssertNil(cache.bytes(for: target))
        XCTAssertTrue(cache.due(target))
    }

    func testExpiryBackoffAndTrueZeroWithoutSleeping() throws {
        let target = try XCTUnwrap(target(guest()))
        var cache = PrefixSizeCache()
        let now = ContinuousClock.now
        let initial = cache.begin(target)
        cache.finish(initial, .success(0), current: target, now: now)
        XCTAssertEqual(cache.bytes(for: target, now: now), 0)
        XCTAssertFalse(cache.due(target, now: now + .seconds(299)))
        XCTAssertNil(cache.bytes(for: target, now: now + .seconds(300)))
        XCTAssertTrue(cache.due(target, now: now + .seconds(300)))
        let failures: [(DarwinFEXStorage.Failure, Duration)] = [(.busy, .seconds(15)), (.unavailable, .seconds(60)),
                                                              (.budgetExceeded, .seconds(300))]
        for (reason, delay) in failures {
            let request = cache.begin(target)
            cache.finish(request, .failure(reason), current: target, now: now)
            XCTAssertNil(cache.bytes(for: target, now: now))
            XCTAssertFalse(cache.due(target, now: now))
            XCTAssertEqual(cache.nextRefresh(for: [target], now: now), now + delay)
            XCTAssertTrue(cache.due(target, now: now + delay))
        }
    }
}
