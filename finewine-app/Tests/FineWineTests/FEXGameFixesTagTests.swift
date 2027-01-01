import XCTest
@testable import FineWine
@testable import FineWineCore

final class FEXGameFixesTagTests: XCTestCase {
    private let launch = RunnerSettings.fexSettings([.launchPolicy])
    private let limit = KnownGameFix(kind: .processorLimit, detail: "8", source: "Proton")
    private let unreal = KnownGameFix(kind: .unrealEngine, detail: "r.Test=0", source: "FineWine")

    func testOnlyNegotiatedKindsKeepTheirExactDetailAndSource() throws {
        let other = KnownGameFix(kind: .processorLimit, detail: "4", source: "Siliconium")
        let known = [limit, unreal, other, KnownGameFix(kind: .startupDialogs, source: "Proton")]
        let changes = GameFixChanges(off: [.unrealEngine, .startupDialogs], added: [.kosmicKrispFakeDepthBounds])
        let list = try XCTUnwrap(FEXGameFixList(known: known, changes: changes, runner: launch))
        XCTAssertEqual(list.known, [limit, other])
        XCTAssertTrue(list.changed.isEmpty)
        XCTAssertTrue(list.usesKnown(limit, enabled: true))
        XCTAssertFalse(list.usesKnown(limit, enabled: false))
        let ini = try XCTUnwrap(FEXGameFixList(known: known, changes: changes, runner: .fexSettings([.unrealSettings])))
        XCTAssertEqual(ini.known, [unreal])
        XCTAssertEqual(ini.changed, [.unrealEngine])
        XCTAssertFalse(ini.usesKnown(unreal, enabled: true))
        XCTAssertEqual(ini.changeSummary(.unrealEngine), GameFixKind.unrealEngine.offSummary)
        for runner in [RunnerSettings.standard, .unconfirmedFEX, .fex] {
            XCTAssertNil(FEXGameFixList(known: known, changes: changes, runner: runner))
        }
    }

    func testOverridesKeepTheOriginalAndMatchPickerPrecedence() throws {
        let changes = GameFixChanges(off: [.processorLimit, .heapDelayFree, .launchArguments],
                                     added: [.heapDelayFree], processorLimit: 2)
        let list = try XCTUnwrap(FEXGameFixList(known: [limit], changes: changes, runner: launch))
        XCTAssertEqual(list.known, [limit])
        XCTAssertFalse(list.usesKnown(limit, enabled: true))
        XCTAssertEqual(Set(list.changed), [.processorLimit, .heapDelayFree, .launchArguments])
        XCTAssertEqual(list.changeSummary(.processorLimit), tr("profile.change_other_value", GameFixKind.processorLimit.summary("2")))
        XCTAssertEqual(list.changeSummary(.heapDelayFree), tr("profile.change_on", FEXLaunchControls.title(.heapDelayFree)))
        XCTAssertEqual(list.changeSummary(.launchArguments), GameFixKind.launchArguments.offSummary)
    }

    func testEmptyLookupNeverInventsKnownFixesOrCountsWineOnlyChanges() throws {
        XCTAssertNil(FEXGameFixList(known: [], changes: GameFixChanges(), runner: launch))
        let changes = GameFixChanges(off: [.startupDialogs], added: [.kosmicKrispFakeDepthBounds])
        XCTAssertNil(FEXGameFixList(known: [], changes: changes, runner: launch))
        let list = try XCTUnwrap(FEXGameFixList(known: [], changes: .init(processorLimit: 4), runner: launch))
        XCTAssertTrue(list.known.isEmpty)
        XCTAssertEqual(list.changed, [.processorLimit])
    }

    func testLookupInvalidatesOnRestartReceiptAndSamePathProgramChanges() {
        var metadata = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID,
                                      programs: [Program(name: "Game", windowsPath: #"C:\Game.exe"#)])
        metadata.runnerTarget = RuntimeStore.fexTarget
        let prefix = Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/prefix", isDirectory: true))
        var manifest = RuntimeManifest(id: RuntimeStore.fexRunnerID, name: "FEX", version: "1", wineVersion: "", formatVersion: 3)
        manifest.kind = "runner"
        var runtime = WineRuntime(manifest: manifest, root: URL(fileURLWithPath: "/example/runtime"), kind: .external)
        func request(_ prefix: Prefix, busy: Bool = false, running: Bool = false,
                     launches: Set<Int32> = [], revision: Int = 0) -> FEXGameFixRequest {
            FEXGameFixRequest(prefix: prefix, runtime: runtime, busy: busy, running: running,
                              launches: launches, runtimeRevision: revision)
        }
        let original = request(prefix)
        XCTAssertTrue(original.canLoad)
        XCTAssertFalse(request(prefix, busy: true).canLoad)
        XCTAssertNotEqual(original, request(prefix, running: true))
        XCTAssertNotEqual(request(prefix, running: true, launches: [1]), request(prefix, running: true, launches: [2]))
        XCTAssertNotEqual(original, request(prefix, revision: 1))
        var changed = prefix
        changed.metadata.programs[0].isCommand = true
        XCTAssertNotEqual(original, request(changed))
        changed = prefix
        changed.metadata.programs[0].runnerKey = "different"
        XCTAssertNotEqual(original, request(changed))
        changed = prefix
        changed.metadata.steamAppID = "123"
        XCTAssertNotEqual(original, request(changed))
        changed = prefix
        changed.directory.appendPathComponent("moved")
        XCTAssertNotEqual(original, request(changed))
        changed = prefix
        changed.metadata.runnerTarget = nil
        XCTAssertFalse(request(changed).canLoad)
        changed = prefix
        changed.metadata.runtimeID = nil
        XCTAssertFalse(request(changed).canLoad)
        runtime.folder.appendPathComponent("replacement")
        XCTAssertNotEqual(original, request(prefix))
        runtime.manifest.kind = "wine"
        XCTAssertFalse(request(prefix).canLoad)
    }
}
