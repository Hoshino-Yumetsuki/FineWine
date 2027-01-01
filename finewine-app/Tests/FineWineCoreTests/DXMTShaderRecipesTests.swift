// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import XCTest
@testable import FineWineCore

/// All fixtures are private local data. No device, actual shader cache, system
/// cloud locator, machine identity or cloud account is needed by these tests.
final class DXMTShaderRecipesTests: XCTestCase {
    private let driver = String(repeating: "a", count: 32)
    private let other = String(repeating: "b", count: 32)
    private let fm = FileManager.default
    private var workspace: Sandbox!
    private var directory: URL!
    private var recipes: DXMTShaderRecipes!

    override func setUpWithError() throws {
        workspace = Sandbox()
        directory = workspace.root.appendingPathComponent("dxmt-local", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        recipes = try DXMTShaderRecipes(directory: directory, driver: driver)
    }

    override func tearDown() { workspace = nil }

    @discardableResult
    private func write(_ data: Data, ext: String) throws -> URL {
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(key + ext)
        try data.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    @discardableResult
    private func compute(_ key: String, driver: String? = nil, version: Int = 1) throws -> URL {
        let record: [String: Any] = ["version": version, "driver": driver ?? self.driver, "kind": "compute",
            "function": ["name": "cs_main", "library": key], "icb": false, "multiple": true, "buffers": 3 << 29]
        return try write(JSONSerialization.data(withJSONObject: record, options: .sortedKeys), ext: ".dxmtrecipe")
    }

    func testOnlyMatchingCompleteContentIsOfferedForLocalReplay() throws {
        let bytes = Data("MTLB-fixture".utf8)
        let file = try write(bytes, ext: ".metallib"), key = file.deletingPathExtension().lastPathComponent
        try compute(key)
        try compute(key) // Same input has only one recipe.
        try compute(key, driver: other)
        try compute(key, version: 2)
        try compute("../../something")
        try write(Data("not a recipe".utf8), ext: ".jsonl")
        try write(Data("not a recipe".utf8), ext: ".mtlarchive")
        let results = try recipes.visit(stop: { false }) { item, read in
            XCTAssertEqual(item.function.name, "cs_main")
            XCTAssertEqual(item.buffers, 3 << 29)
            XCTAssertEqual(item.multiple, true)
            XCTAssertEqual(try read(item.function.library), bytes)
            return true
        }
        XCTAssertEqual(results.built, 1)
        XCTAssertEqual(results.skipped, 1)
        XCTAssertEqual(results.failed, 2)
        let cancelled = try recipes.visit(stop: { true }) { _, _ in XCTFail(); return true }
        XCTAssertTrue(cancelled.stopped)
        XCTAssertEqual(cancelled.built, 0)
        XCTAssertTrue(ShaderRecipeStore(root: directory).listFiles().isEmpty)
    }

    func testIncompleteOrUnsafeLibrariesAreNeverConsumed() throws {
        let library = try write(Data("MTLB-local".utf8), ext: ".metallib")
        try compute(library.deletingPathExtension().lastPathComponent)
        func refused() throws {
            let result = try recipes.visit(stop: { false }) { item, read in
                _ = try read(item.function.library)
                XCTFail("accepted unsafe library")
                return true
            }
            XCTAssertEqual(result.failed, 1)
            XCTAssertEqual(result.built, 0)
        }
        let outside = workspace.root.appendingPathComponent("other")
        try fm.moveItem(at: library, to: outside)
        try refused()
        try fm.createSymbolicLink(at: library, withDestinationURL: outside)
        try refused()
        try fm.removeItem(at: library)
        try fm.linkItem(at: outside, to: library)
        try refused()
        try fm.removeItem(at: library)
        try Data("MTLB-edits".utf8).write(to: library)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: library.path)
        try refused()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try recipes.visit(stop: { false }) { _, _ in true })
        XCTAssertThrowsError(try DXMTShaderRecipes(directory: directory, driver: "?"))
    }

    func testSharingAloneNeverEnablesLocalBinaryCaptureOrAnUnverifiedBackend() throws {
        let domain = "DXMTShaderRecipesTests-\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        let old = ShaderPreparation.defaults
        ShaderPreparation.defaults = prefs
        defer { ShaderPreparation.defaults = old; prefs.removePersistentDomain(forName: domain) }
        var settings = PrefixSettings()
        prefs.set(true, forKey: ShaderPreparation.iCloudKey)
        XCTAssertTrue(ShaderPreparation.records) // Existing KK MSL capture policy.
        XCTAssertFalse(ShaderPreparation.recordsDXMT(for: settings, localReplayAvailable: true))
        prefs.set(true, forKey: ShaderPreparation.prepareKey)
        XCTAssertFalse(ShaderPreparation.recordsDXMT(for: settings, localReplayAvailable: false))
        XCTAssertTrue(ShaderPreparation.recordsDXMT(for: settings, localReplayAvailable: true))
        settings.metalPipelineArchive = false
        XCTAssertFalse(ShaderPreparation.recordsDXMT(for: settings, localReplayAvailable: true))
    }

    func testStaleKKDirectoryCannotQualifyARunnerOrMoltenVK() throws {
        var prefix = Prefix(metadata: PrefixMetadata(name: "Fixture"), directory: workspace.root)
        let manifest = RuntimeManifest(id: "fixture", name: "Local", version: "1", wineVersion: "12")
        var runtime = WineRuntime(manifest: manifest, root: workspace.root, kind: .managed)
        let library = runtime.root.appendingPathComponent(WineRuntime.kosmicKrispFixedPath)
        // Minimal local LC_UUID fixture, never loaded as a dynamic library.
        var bytes = Data(repeating: 0, count: 56)
        bytes.replaceSubrange(0..<4, with: [0xcf, 0xfa, 0xed, 0xfe])
        bytes[16] = 1; bytes[32] = 0x1b; bytes[36] = 24
        bytes.replaceSubrange(40..<56, with: repeatElement(UInt8(0xaa), count: 16))
        workspace.write(bytes, to: library)
        prefix.metadata.settings.vulkanDriver = .kosmickrisp
        func qualified() -> String? { ShaderPreparation.kosmicKrispRecipeDriver(for: prefix, runtime: runtime) }
        XCTAssertNil(qualified()) // Driver without the recipe producer.
        workspace.write(bytes + Data(ShaderPreparation.recipesVariable.utf8), to: library)
        XCTAssertEqual(qualified(), driver)
        prefix.metadata.settings.vulkanDriver = .moltenvk
        XCTAssertNil(qualified())
        prefix.metadata.settings.vulkanDriver = .kosmickrisp
        runtime.manifest.kind = "runner"
        XCTAssertNil(qualified())
        runtime.manifest.kind = nil
        prefix.metadata.runtimeID = RuntimeStore.fexRunnerID
        XCTAssertNil(qualified())
    }

    func testLocalListExchangeOnlyOffersTheMatchingKKBuildAndDeduplicatesAfterAcceptance() throws {
        let exchange = ShaderListSync(cloudRoot: workspace.root.appendingPathComponent("offline-fixture"))
        let incoming = ShaderRecipeStore(root: workspace.root.appendingPathComponent("from"))
        let local = ShaderRecipeStore(root: workspace.root.appendingPathComponent("to"))
        let destination = exchange.cloudRoot.appendingPathComponent("fixture")
        for (i, build) in [driver, other].enumerated() {
            let header = #"{"header":1,"kk":"\#(build)","name":"fixture","machine":"sender","time":\#(i)}"#
            let line = #"{"cache":"dxmt/test/com.apple.metal","t":"c","lib":"lib\#(i)","k":"key\#(i)"}"#
            workspace.write(header + "\n" + line + "\n", to: incoming.listsDirectory.appendingPathComponent("sender-\(i).jsonl"))
            workspace.write("test-only", to: incoming.libsDirectory.appendingPathComponent("lib\(i).msl.z"))
        }
        XCTAssertEqual(exchange.upload(from: incoming, game: destination, machine: "sender", driver: driver), 2)
        XCTAssertNil(exchange.offer(for: local, game: destination, machine: "local", driver: other))
        XCTAssertEqual(exchange.upload(from: incoming, game: destination, machine: "sender"), 2)
        XCTAssertNil(exchange.offer(for: local, game: destination, machine: "local", driver: "unrelated"))
        let offer = try XCTUnwrap(exchange.offer(for: local, game: destination, machine: "local", driver: driver))
        XCTAssertEqual(offer.pipelines, 1)
        XCTAssertEqual(exchange.take(offer, into: local, game: destination), 1)
        XCTAssertEqual(local.recipes().map(\.key), ["key0"])
        XCTAssertNil(exchange.offer(for: local, game: destination, machine: "local", driver: driver))
        XCTAssertEqual(exchange.upload(from: local, game: destination, machine: "local"), 0)
    }
}
