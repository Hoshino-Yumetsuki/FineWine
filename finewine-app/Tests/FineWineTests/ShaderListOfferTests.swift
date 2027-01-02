import FineWineCore
import XCTest
@testable import FineWine

final class ShaderListOfferTests: XCTestCase {
    func testLocalPickerIsIndependentOfSharingAndNeverUsesAnotherHomeOrRunner() {
        let root = URL(fileURLWithPath: "/fixture/DualDev/Support/Prefixes", isDirectory: true)
        var info = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        let local = Prefix(metadata: info, directory: root.appendingPathComponent("Game", isDirectory: true))
        let wine = Prefix(metadata: PrefixMetadata(name: "Wine"), directory: root.appendingPathComponent("Wine"))
        var manifest = RuntimeManifest(id: RuntimeStore.fexRunnerID, name: "Fixture", version: "1", wineVersion: "")
        manifest.kind = "runner"
        let runtime = WineRuntime(manifest: manifest, root: root, kind: .bundled)
        for scope in [ShaderPreparationScope.standard, .isolatedFEX] {
            XCTAssertFalse(scope.showsSharedOptions(in: [local]))
            XCTAssertFalse(scope.shouldSync(false))
            XCTAssertEqual(scope.localRuntime(for: local, localRoot: root) { _ in runtime }, runtime)
            XCTAssertNil(scope.localRuntime(for: local, localRoot: root) { _ in nil })
            var wrong = runtime
            wrong.manifest.id = "other"
            XCTAssertNil(scope.localRuntime(for: local, localRoot: root) { _ in wrong })
            wrong = runtime
            wrong.manifest.kind = nil
            XCTAssertNil(scope.localRuntime(for: local, localRoot: root) { _ in wrong })
            var moved = local, disabled = local, software = local
            moved.place = .customFolder(root)
            disabled.metadata.settings.metalPipelineArchive = false
            software.metadata.settings.graphicsBackend = .wined3d
            for rejected in [wine, moved, disabled, software] {
                XCTAssertNil(scope.localRuntime(for: rejected, localRoot: root) { _ in XCTFail(); return runtime })
            }
            XCTAssertNil(scope.localRuntime(for: local, localRoot: root.deletingLastPathComponent()) { _ in XCTFail(); return runtime })
        }
        XCTAssertFalse(ShaderPreparationScope.isolatedFEX.showsSharedOptions(in: [wine, local]))
        XCTAssertTrue(ShaderPreparationScope.standard.showsSharedOptions(in: [wine, local]))
    }

    func testLegacyMarksMigrateWithoutRenotifyingAndEqualCountsAreNotAnIdentity() throws {
        let domain = "ShaderListOfferTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer { defaults.removePersistentDomain(forName: domain); try? FileManager.default.removeItem(at: root) }
        let id = UUID(), other = UUID(), key = "ShaderListOffersShown"
        defaults.set([id.uuidString: "45-1", other.uuidString: "old"], forKey: key)
        let sync = ShaderListSync(cloudRoot: root)
        let game = root.appendingPathComponent("game")
        let local = ShaderRecipeStore(root: root.appendingPathComponent("target"))
        let source = ShaderRecipeStore(root: game)
        try FileManager.default.createDirectory(at: source.listsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.libsDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: source.libsDirectory.appendingPathComponent("lib.msl.z"))
        func offer(_ pipeline: String) throws -> ShaderListSync.Offer {
            let text = """
            {"header":1,"machine":"sender","name":"private-name","kk":"build","time":45}
            {"t":"c","k":"\(pipeline)","cache":"metal","lib":"lib"}
            """
            try text.write(to: source.listsDirectory.appendingPathComponent("sender-1.jsonl"), atomically: true, encoding: .utf8)
            return try XCTUnwrap(sync.offer(for: local, game: game, machine: "here", driver: "build"))
        }
        let first = try offer("a")
        XCTAssertFalse(first.firstPresentation(for: id, defaults: defaults))
        XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: String], [id.uuidString: first.mark, other.uuidString: "old"])
        XCTAssertFalse(first.firstPresentation(for: id, defaults: defaults))
        XCTAssertTrue(first.firstPresentation(for: other, defaults: defaults))
        let next = try offer("b")
        XCTAssertNotEqual(first.mark, next.mark)
        XCTAssertTrue(next.firstPresentation(for: id, defaults: defaults))
        XCTAssertFalse(next.firstPresentation(for: id, defaults: defaults))
        XCTAssertFalse(next.mark.contains(first.fromName))
        XCTAssertFalse(next.mark.contains(root.path))
    }
}
