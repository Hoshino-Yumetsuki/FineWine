import FineWineCore
import XCTest
@testable import FineWine

final class WinebootPresentationTests: XCTestCase {
    private func runtime(_ id: String, runner: Bool = false) -> WineRuntime {
        var manifest = RuntimeManifest(id: id, name: id, version: "1", wineVersion: "")
        if runner { manifest.kind = "runner" }
        return WineRuntime(manifest: manifest, root: URL(fileURLWithPath: "/example/\(id)"),
                           kind: runner ? .external : .bundled)
    }

    private func prefix(_ id: String?, target: String? = nil) -> Prefix {
        var metadata = PrefixMetadata(name: "Game", runtimeID: id)
        metadata.runnerTarget = target
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/game"))
    }

    func testWineAndBundledFallbackRemainAvailableUnlessBusy() {
        let installed = [runtime("wine")]
        for wine in [prefix("wine"), prefix(nil), prefix("older-wine")] {
            XCTAssertEqual(wine.winebootTarget(current: wine, runtimes: installed, busy: false), wine)
            XCTAssertNil(wine.winebootTarget(current: wine, runtimes: installed, busy: true))
        }
    }

    func testMixedRestartSkipsInstalledAndMissingRunnersEvenWithWineAvailable() {
        let wine = prefix("wine")
        let installed = [runtime("wine"), runtime("vm", runner: true)]
        var keyed = prefix("removed")
        keyed.metadata.programs = [Program(name: "App", windowsPath: "", runnerKey: "app")]
        let targets = [wine, prefix("vm"), prefix("removed", target: "Windows"), keyed,
                       prefix(nil, target: "Windows"), prefix(RuntimeStore.fexRunnerID, target: "x64"),
                       prefix(RuntimeStore.fexRunnerID)]
        XCTAssertEqual(targets.compactMap { $0.winebootTarget(current: $0, runtimes: installed, busy: false) }, [wine])
        let fex = prefix(RuntimeStore.fexRunnerID)
        for runner in [true, false] {
            let sameID = runtime(RuntimeStore.fexRunnerID, runner: runner)
            XCTAssertNil(fex.winebootTarget(current: fex, runtimes: [sameID], busy: false))
        }
    }

    func testQueuedRestartCannotFollowAMovedOrRetargetedPrefix() {
        let wine = prefix("wine"), installed = [runtime("wine")]
        var moved = wine, switched = wine, renamed = wine
        moved.directory = URL(fileURLWithPath: "/example/other")
        switched.metadata.runtimeID = RuntimeStore.fexRunnerID
        renamed.metadata.name = "New name"
        for current in [nil, moved, switched, prefix("wine")] as [Prefix?] {
            XCTAssertNil(wine.winebootTarget(current: current, runtimes: installed, busy: false))
        }
        XCTAssertEqual(wine.winebootTarget(current: renamed, runtimes: installed, busy: false), renamed)
    }
}
