import FineWineCore
import XCTest
@testable import FineWine

final class FEXSnapshotPresentationTests: XCTestCase {
    private func fex(_ target: String? = "x64") -> Prefix {
        var metadata = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = target
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/game"))
    }

    func testOnlyExactX64OffersFEXSnapshotsEvenWithoutAnInstalledRuntime() {
        XCTAssertTrue(fex().supportsSnapshots)
        for target in [nil, "", "X64", "x64 ", "arm64"] as [String?] {
            let prefix = fex(target)
            XCTAssertFalse(prefix.supportsSnapshots)
            XCTAssertNil(prefix.idleSnapshotTarget(current: prefix, busy: false, running: false))
            XCTAssertFalse(SnapshotKind.fex.matches(prefix))
            XCTAssertFalse(SnapshotKind.directory.matches(prefix))
        }
    }

    func testConfirmationRequiresTheSameIdleTargetAndUsesItsFreshMetadata() {
        let original = fex()
        var renamed = original, moved = original, switched = original, retargeted = original
        renamed.metadata.name = "Renamed"
        moved.directory = URL(fileURLWithPath: "/example/moved")
        switched.metadata.runtimeID = "wine"
        retargeted.metadata.runnerTarget = nil
        XCTAssertEqual(original.idleSnapshotTarget(current: renamed, busy: false, running: false), renamed)
        XCTAssertNil(original.idleSnapshotTarget(current: renamed, busy: true, running: false))
        XCTAssertNil(original.idleSnapshotTarget(current: renamed, busy: false, running: true))
        for current in [nil, fex(), moved, switched, retargeted] as [Prefix?] {
            XCTAssertNil(original.idleSnapshotTarget(current: current, busy: false, running: false))
        }
    }

    func testOnlyCompleteMatchingSnapshotsHaveActionsIncludingAfterDeletion() {
        let prefix = fex()
        var wine = prefix
        wine.metadata.runtimeID = "wine"
        wine.metadata.runnerTarget = nil
        XCTAssertTrue(wine.supportsSnapshots)
        let directory = PrefixSnapshot(prefixID: wine.id, prefixName: wine.name, note: "", createdAt: Date(), bytes: 0)
        XCTAssertTrue(SnapshotKind(directory).matches(wine))
        XCTAssertFalse(SnapshotKind(directory).matches(prefix))
        XCTAssertFalse(SnapshotKind.fex.matches(wine))
        XCTAssertTrue(SnapshotKind.directory.allowsActions(for: wine, busy: false, running: true))
        for source in [prefix, nil] as [Prefix?] {
            XCTAssertTrue(SnapshotKind.fex.allowsActions(for: source, busy: false, running: false))
            XCTAssertFalse(SnapshotKind.fex.allowsActions(for: source, busy: true, running: false))
            XCTAssertFalse(SnapshotKind.incompleteFEX.allowsActions(for: source, busy: false, running: false))
        }
        XCTAssertFalse(SnapshotKind.fex.allowsActions(for: prefix, busy: false, running: true))
        XCTAssertFalse(SnapshotKind.incompleteFEX.matches(wine))
    }
}
