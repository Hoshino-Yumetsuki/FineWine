import FineWineCore
import XCTest
@testable import FineWine

/// Pure in-memory policy tests. No AppModel, defaults, timers, processes, GPU, notifications or cloud.
final class IsolatedShaderPreparationTests: XCTestCase {
    private let local = URL(fileURLWithPath: "/fixture/DualDev/Support/Prefixes", isDirectory: true)
    private let isolated = ShaderPreparationScope.isolatedFEX

    private func prefix(id: String? = RuntimeStore.fexRunnerID, target: String? = "x64",
                        place: PrefixPlace = .thisMac, folder: URL? = nil, archive: Bool = true) -> Prefix {
        var info = PrefixMetadata(name: "Example", runtimeID: id)
        info.runnerTarget = target
        info.settings.metalPipelineArchive = archive
        let directory = folder ?? local.appendingPathComponent(info.id.uuidString, isDirectory: true)
        return Prefix(metadata: info, directory: directory, place: place)
    }

    private func runtime(id: String = RuntimeStore.fexRunnerID, runner: Bool = true) -> WineRuntime {
        var manifest = RuntimeManifest(id: id, name: "Fixture", version: "1", wineVersion: "")
        if runner { manifest.kind = "runner" }
        return WineRuntime(manifest: manifest, root: URL(fileURLWithPath: "/fixture/runtime", isDirectory: true), kind: .bundled)
    }

    func testIsolationNeverConsultsTheSyncPreferenceEvenWhenPreviouslyEnabled() {
        func forbiddenRead() -> Bool {
            XCTFail("The isolated scheduler must not read sharing preferences")
            return true
        }
        XCTAssertFalse(isolated.allowsSharedLists)
        XCTAssertFalse(isolated.shouldSync(forbiddenRead()))
        XCTAssertFalse(isolated.shouldSync(true))
        XCTAssertTrue(ShaderPreparationScope.standard.allowsSharedLists)
        XCTAssertTrue(ShaderPreparationScope.standard.shouldSync(true))
        XCTAssertFalse(ShaderPreparationScope.standard.shouldSync(false))
    }

    func testOnlyLocalDedicatedArchivePrefixesReachRuntimeLookupInOrder() {
        let first = prefix(), last = prefix(), fex = runtime()
        let all = [prefix(id: nil, target: nil), prefix(id: "wine", target: nil), first,
                   prefix(id: "vm", target: "x64"), prefix(target: nil), prefix(target: "arm64"),
                   prefix(archive: false), prefix(place: .drive("fixture")), prefix(place: .customFolder(local)), last]
        var lookedUp: [UUID] = []
        let jobs = isolated.candidates(in: all, localRoot: local) { candidate in
            lookedUp.append(candidate.id)
            return fex
        }
        XCTAssertEqual(lookedUp, [first.id, last.id])
        XCTAssertEqual(jobs.map { $0.0.id }, lookedUp)
        XCTAssertTrue(jobs.allSatisfy { $0.1 == fex })
    }

    func testPlaceTagAloneCannotSelectAnotherHomeOrNestedOrRemoteFolder() throws {
        let folders = [URL(fileURLWithPath: "/fixture/Regular/Support/Prefixes/P", isDirectory: true),
                       URL(fileURLWithPath: "/fixture/Library/Mobile Documents/P", isDirectory: true),
                       local.appendingPathComponent(".moving", isDirectory: true),
                       local.appendingPathComponent("one/two", isDirectory: true),
                       try XCTUnwrap(URL(string: "file://remote.invalid/fixture/DualDev/Support/Prefixes/P/"))]
        let jobs = isolated.candidates(in: folders.map { prefix(folder: $0) }, localRoot: local) { _ in
            XCTFail("Invalid location reached runtime resolution")
            return nil
        }
        XCTAssertTrue(jobs.isEmpty)
    }

    func testMissingOrMismatchedRunnerCannotFallBackToWine() {
        let p = prefix()
        for alternate in [nil, runtime(id: "wine", runner: false), runtime(id: "vm"), runtime(runner: false)] as [WineRuntime?] {
            XCTAssertTrue(isolated.candidates(in: [p], localRoot: local) { _ in alternate }.isEmpty)
        }
    }

    func testStandardScopePreservesOriginalCandidatesAndOptionalRuntime() {
        let all = [prefix(id: "wine", target: nil), prefix(place: .drive("other")), prefix(id: "missing")]
        let wine = runtime(id: "wine", runner: false), fex = runtime()
        let jobs = ShaderPreparationScope.standard.candidates(in: all, localRoot: local) { candidate in
            [wine, fex].first { $0.id == candidate.metadata.runtimeID }
        }
        XCTAssertEqual(jobs.map { $0.0 }, all)
        XCTAssertEqual(jobs.map { $0.1 }, [wine, fex, nil])
    }
}
