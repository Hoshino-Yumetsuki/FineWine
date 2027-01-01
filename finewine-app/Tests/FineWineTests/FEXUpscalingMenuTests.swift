import XCTest
@testable import FineWine
@testable import FineWineCore

final class FEXUpscalingMenuTests: XCTestCase {
    private typealias Target = FEXUpscalingMenu.Target

    private func fixture() -> (Prefix, WineRuntime) {
        let id = RuntimeStore.fexRunnerID
        var meta = PrefixMetadata(name: "Game", runtimeID: id)
        meta.runnerTarget = RuntimeStore.fexTarget
        meta.settings.metalFXUpscaling = false
        let prefix = Prefix(metadata: meta, directory: URL(fileURLWithPath: "/example/metadata", isDirectory: true))
        var manifest = RuntimeManifest(id: id, name: "FEX", version: "1", wineVersion: "", formatVersion: 3)
        manifest.kind = "runner"
        return (prefix, WineRuntime(manifest: manifest, root: URL(fileURLWithPath: "/example/runtime"), kind: .external))
    }

    @MainActor func testOnlyRunningFEXTargetsHaveSessionControls() async throws {
        var (prefix, runtime) = fixture()
        let requested = try XCTUnwrap(Target(prefix, runtime: runtime, launches: [3]))
        XCTAssertNotEqual(requested, Target(prefix, runtime: runtime, launches: [4]))
        XCTAssertNil(Target(prefix, runtime: nil, launches: []))
        runtime.manifest.kind = "wine"
        XCTAssertNil(Target(prefix, runtime: runtime, launches: []))
        prefix.metadata.runnerTarget = nil
        XCTAssertNil(Target(prefix, runtime: requested.runtime, launches: []))
        let menu = FEXUpscalingMenu(lookup: { _ in XCTFail("ambiguous id"); return nil })
        await menu.load([requested, requested])
        XCTAssertTrue(menu.readings.isEmpty)
    }

    private final class Display: @unchecked Sendable {
        private let lock = NSLock()
        private var launch = UUID(), enabled = true, calls = 0
        private let acknowledge: Bool
        init(acknowledge: Bool = true) { self.acknowledge = acknowledge }
        var id: UUID { lock.withLock { launch } }
        var sent: Int { lock.withLock { calls } }
        func restart() { lock.withLock { launch = UUID() } }
        func read(_ session: UUID) -> Bool? { lock.withLock { session == launch ? enabled : nil } }
        func write(_ on: Bool, _ session: UUID) -> Bool {
            lock.withLock {
                calls += 1
                guard session == launch else { return false }
                if acknowledge { enabled = on }
                return true
            }
        }
    }

    @MainActor func testToggleNeverAssumesDeliveryOrWritesStartupPreferences() async throws {
        let (prefix, runtime) = fixture()
        let request = try XCTUnwrap(Target(prefix, runtime: runtime, launches: [12]))
        for acknowledged in [true, false] {
            let display = Display(acknowledge: acknowledged)
            let menu = FEXUpscalingMenu(lookup: { _ in display.id }, current: { display.read($0) },
                                        send: { display.write($0, $1) })
            await menu.load([request])
            let shown = try XCTUnwrap(menu.readings[prefix.id])
            XCTAssertTrue(shown.enabled)
            XCTAssertFalse(request.prefix.metadata.settings.metalFXUpscaling)
            await menu.toggle(shown, target: request)
            XCTAssertEqual(display.sent, 1)
            XCTAssertEqual(menu.readings[prefix.id]?.enabled, !acknowledged)
            XCTAssertTrue(menu.pending.isEmpty)
            XCTAssertEqual(request.prefix, prefix)
            await menu.load([])
            XCTAssertTrue(menu.readings.isEmpty)
        }
    }

    @MainActor func testChangedOrRetiredDisplayCannotBeToggledFromAStaleRow() async throws {
        let (prefix, runtime) = fixture()
        let request = try XCTUnwrap(Target(prefix, runtime: runtime, launches: [12]))
        let display = Display()
        let menu = FEXUpscalingMenu(lookup: { _ in display.id }, current: { display.read($0) },
                                    send: { display.write($0, $1) })
        await menu.load([request])
        let old = try XCTUnwrap(menu.readings[prefix.id])
        XCTAssertTrue(display.write(false, old.session))
        await menu.toggle(old, target: request)
        let updated = try XCTUnwrap(menu.readings[prefix.id])
        XCTAssertFalse(updated.enabled)
        display.restart()
        await menu.toggle(updated, target: request)
        XCTAssertNil(menu.readings[prefix.id])
        await menu.load([request])
        await menu.toggle(updated, target: request)
        XCTAssertEqual(menu.readings[prefix.id]?.session, display.id)
        XCTAssertEqual(display.sent, 1)
    }
}
