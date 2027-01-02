// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import XCTest
@testable import FineWineCore

/// No Metal device, real prefix, driver, cloud discovery or account preferences.
/// Inject only the compilation step; exercise the real state/receipt/publish code.
final class DarwinFEXShaderPreparationTests: XCTestCase {
    private let fm = FileManager.default
    private let driver = String(repeating: "a", count: 32)
    private var sandbox: Sandbox!
    private var caches: DarwinFEXShaderCaches!
    private var prefix: Prefix!
    private var state: URL!
    private var localRoot: URL!
    private var listRuntime: WineRuntime!
    private var records: URL { state.appendingPathComponent("dxmt-recipes", isDirectory: true) }
    private var archive: URL { state.appendingPathComponent("dxmt-pipelines", isDirectory: true) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var receipt: URL { records.appendingPathComponent(".prepared-v1") }

    override func setUpWithError() throws {
        sandbox = Sandbox()
        try makePrefix(isolated: false)
    }

    private func makePrefix(isolated: Bool) throws {
        caches = try DarwinFEXShaderCaches(environment: [:], home: sandbox.root, isolated: isolated)
        localRoot = FineWinePaths.standard(environment: [:], home: sandbox.root, isolated: isolated).prefixes
        var info = PrefixMetadata(name: "Local", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        info.settings.pipelineArchiveLimit = ShaderCacheLimit(gib: 1)
        prefix = Prefix(metadata: info, directory: localRoot.appendingPathComponent("Game", isDirectory: true))
        state = caches.root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true)
        for folder in [records, archive, prefix.directory] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try write(Data(prefix.directory.path.utf8), to: owner)
        try save()
        try record("first")
    }

    override func tearDown() { sandbox = nil }

    private func save() throws { try write(JSONEncoder().encode(prefix.metadata), to: metadata) }

    private func write(_ data: Data, to path: URL) throws {
        try data.write(to: path)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    private func record(_ name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "driver": driver, "kind": "compute",
            "function": ["name": name, "library": String(repeating: "b", count: 64)], "icb": false,
            "multiple": true, "buffers": 0], options: .sortedKeys)
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try write(data, to: records.appendingPathComponent(key + ".dxmtrecipe"))
    }

    private func pending(_ stamp: String = "local") throws -> DarwinFEXShaderPreparation? {
        try DarwinFEXShaderPreparation.pending(for: prefix, runtime: sandbox.root, driver: driver, stamp: stamp, caches: caches)
    }

    private func stage() throws -> URL {
        let file = records.appendingPathComponent(UUID().uuidString + ".mtlarchive")
        try write(Data(repeating: 42, count: 4096), to: file)
        return file
    }

    func testPublicationReceiptInvalidationAndManualClear() throws {
        let work = try XCTUnwrap(pending())
        XCTAssertEqual(work.count, 1)
        let sent = try JSONEncoder().encode(work)
        XCTAssertFalse(String(decoding: sent, as: UTF8.self).contains("dxmt-pipelines"))
        let job = try JSONDecoder().decode(DarwinFEXShaderPreparation.self, from: sent)
        let result = try job.perform(caches: caches, stop: { false }) { directory, files, cancelled, publish in
            XCTAssertEqual(directory, records)
            XCTAssertTrue(files.isEmpty)
            XCTAssertFalse(cancelled())
            let staged = try stage()
            try publish(staged)
            XCTAssertFalse(fm.fileExists(atPath: staged.path))
            XCTAssertTrue(fm.fileExists(atPath: archive.appendingPathComponent(staged.lastPathComponent).path))
            var result = ShaderPreparer.Result(); result.built = 1; return result
        }
        XCTAssertEqual(result.built, 1)
        XCTAssertTrue(fm.fileExists(atPath: receipt.path))
        XCTAssertNil(try pending())
        XCTAssertNotNil(try pending("new-os-or-gpu"))
        try record("second")
        XCTAssertEqual(try pending()?.count, 2)
        XCTAssertEqual(try caches.entries(for: prefix).map { $0.url.lastPathComponent }, ["dxmt-pipelines", "dxmt-recipes"])
        XCTAssertEqual(try caches.clear(for: prefix).count, 2)
        XCTAssertNil(try pending())
        XCTAssertTrue(fm.fileExists(atPath: owner.path))
    }

    func testExistingArchiveHitsNeedNoNewChunkAndRejectAStaleJob() throws {
        let chunk = archive.appendingPathComponent("existing.mtlarchive")
        try write(Data([1]), to: chunk)
        let job = try XCTUnwrap(pending())
        _ = try job.perform(caches: caches, stop: { false }) { _, files, _, _ in
            XCTAssertEqual(files, [chunk])
            var result = ShaderPreparer.Result(); result.skipped = 1; return result
        }
        XCTAssertNil(try pending())
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, _ in
            XCTFail("prepared by another process"); return .init()
        })
        try fm.removeItem(at: chunk)
        XCTAssertNotNil(try pending())
    }

    func testFailureAndInterruptionNeverMarkWarm() throws {
        let job = try XCTUnwrap(pending())
        for stopped in [true, false] {
            _ = try job.perform(caches: caches, stop: { false }) { _, _, _, _ in
                var result = ShaderPreparer.Result()
                result.stopped = stopped
                result.failed = stopped ? 0 : 1
                return result
            }
            XCTAssertFalse(fm.fileExists(atPath: receipt.path))
            XCTAssertNotNil(try pending())
        }
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { true }) { _, _, _, _ in
            XCTFail("cancelled work must not enter Metal"); return .init()
        })
    }

    func testRunnerAndDuplicatePreparationDoNotRacePublication() throws {
        let job = try XCTUnwrap(pending())
        let lock = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(try pending())
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, _ in
            XCTFail("game holds the lock"); return .init()
        })
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, publish in
            XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, _ in
                XCTFail("already preparing"); return .init()
            })
            XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0, "no game lock during compilation")
            try publish(stage())
            return .init()
        })
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: archive.path).isEmpty)
    }

    func testClearOrNewLaunchInvalidatesBackgroundWork() throws {
        let job = try XCTUnwrap(pending())
        _ = try job.perform(caches: caches, stop: { false }) { _, _, cancelled, _ in
            try write(Data([1]), to: state.appendingPathComponent("exit-code"))
            XCTAssertTrue(cancelled())
            var result = ShaderPreparer.Result(); result.stopped = true; return result
        }
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, publish in
            let file = try stage()
            _ = try caches.clear(for: prefix)
            try publish(file)
            return .init()
        })
        XCTAssertFalse(fm.fileExists(atPath: archive.path))
        XCTAssertFalse(fm.fileExists(atPath: records.path))
    }

    func testInsufficientBudgetDoesNotEvictAnExistingGameChunk() throws {
        let old = archive.appendingPathComponent("existing.mtlarchive")
        try write(Data([1]), to: old)
        // A sparse fixture exercises the logical byte limit without a large write.
        XCTAssertEqual(truncate(old.path, (1 << 30) - 1), 0)
        let job = try XCTUnwrap(pending())
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, files, _, publish in
            XCTAssertEqual(files, [old])
            try publish(stage())
            return .init()
        })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: archive.path), ["existing.mtlarchive"])
        XCTAssertFalse(fm.fileExists(atPath: receipt.path))
        XCTAssertEqual(truncate(old.path, 1 << 30), 0)
        XCTAssertNil(try pending())
        prefix.metadata.settings.pipelineArchiveLimit.unlimited = true
        try save()
        XCTAssertNotNil(try pending())
    }

    func testChangedOwnerOrLinkedInputCannotBePrepared() throws {
        let job = try XCTUnwrap(pending())
        try write(Data("another prefix".utf8), to: owner)
        XCTAssertThrowsError(try job.perform(caches: caches, stop: { false }) { _, _, _, _ in
            XCTFail("wrong owner"); return .init()
        })
        try write(Data(prefix.directory.path.utf8), to: owner)
        let link = archive.appendingPathComponent("redirect.mtlarchive")
        try fm.createSymbolicLink(at: link, withDestinationURL: metadata)
        XCTAssertThrowsError(try pending())
        try fm.removeItem(at: link)
        try fm.moveItem(at: records, to: sandbox.root.appendingPathComponent("real"))
        try fm.createSymbolicLink(at: records, withDestinationURL: sandbox.root.appendingPathComponent("real"))
        XCTAssertThrowsError(try pending())
    }

    func testCapabilitiesAreNotInferredFromAnArchiveOrShaderOverlay() {
        let features = ["fex.darwin.v1", "fex.pipeline-archive.v1", "fex.dxmt-recipes.v1"]
        func supports(_ names: [String], id: String = RuntimeStore.fexRunnerID, version: Int = 1) -> Bool {
            DarwinFEXShaderPreparation.supports(RunnerHello(protocol: version, runner: id, features: names))
        }
        XCTAssertTrue(supports(features))
        XCTAssertFalse(supports(features, id: "other-runner"))
        XCTAssertFalse(supports(features, version: 2))
        for missing in features {
            XCTAssertFalse(supports(features.filter { $0 != missing } + ["fex.shader-overlay.v1"]))
        }
    }

    func testLocalOnlyAndDriverScopedPolicy() throws {
        for blocked in ["Library/Mobile Documents/test", "Library/CloudStorage/provider/test", "Library/../other"] {
            XCTAssertFalse(ShaderPreparation.isLocalShaderPath(sandbox.root.appendingPathComponent(blocked)))
        }
        XCTAssertNil(try DarwinFEXShaderPreparation.pending(for: prefix, runtime: sandbox.root,
                     driver: String(repeating: "e", count: 32), stamp: "local", caches: caches))
        prefix.metadata.settings.metalPipelineArchive = false
        try save()
        XCTAssertThrowsError(try pending())
    }
}

// A selection consists of the native recorder's files, not a collection of downloaded libraries.
extension DarwinFEXShaderPreparationTests {
    private var selection: URL { sandbox.root.appendingPathComponent("Selection", isDirectory: true) }

    private final class OfflineDefaults: UserDefaults, @unchecked Sendable {
        override func bool(forKey key: String) -> Bool {
            XCTAssertNotEqual(key, ShaderPreparation.iCloudKey, "a local selection must not consult sharing")
            return super.bool(forKey: key)
        }
    }

    private func enableLists() throws {
        let domain = "FEXShaderLists-" + UUID().uuidString
        let old = ShaderPreparation.defaults
        let prefs = try XCTUnwrap(OfflineDefaults(suiteName: domain))
        ShaderPreparation.defaults = prefs
        addTeardownBlock { ShaderPreparation.defaults = old; prefs.removePersistentDomain(forName: domain) }
        prefs.set(true, forKey: ShaderPreparation.prepareKey)
        listRuntime = try fixtureRuntime()
        try fm.createDirectory(at: selection, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    private func fixtureRuntime(features: [String] = ["fex.darwin.v1", "fex.pipeline-archive.v1", "fex.dxmt-recipes.v1"]) throws -> WineRuntime {
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features)
        let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: hello.runner).utf8))
        let runtime = WineRuntime(manifest: manifest, root: fake.root, kind: .external)
        writeDriver(in: runtime, uuidByte: 0xaa)
        return runtime
    }

    private func writeDriver(in runtime: WineRuntime, uuidByte: UInt8) {
        let image = runtime.root.appendingPathComponent("graphics/dxmt-native.framework/Versions/A/dxmt-native")
        var bytes = Data(repeating: 0, count: 56)
        bytes.replaceSubrange(0..<4, with: [0xcf, 0xfa, 0xed, 0xfe])
        bytes[16] = 1; bytes[32] = 0x1b; bytes[36] = 24
        bytes.replaceSubrange(40..<56, with: repeatElement(uuidByte, count: 16))
        sandbox.write(bytes + Data(DXMTShaderRecipes.directoryVariable.utf8), to: image)
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func library(_ name: String, in folder: URL) throws -> String {
        let bytes = Data("MTLB-\(name)".utf8), key = hash(bytes)
        try write(bytes, to: folder.appendingPathComponent(key + ".metallib"))
        return key
    }

    private func descriptor(_ name: String, library: String, changes: [String: Any] = [:]) throws -> URL {
        var fields: [String: Any] = ["version": 1, "driver": driver, "kind": "compute", "buffers": 0,
                                     "icb": false, "multiple": true, "function": ["name": name, "library": library]]
        if changes["render"] != nil { fields.removeValue(forKey: "multiple") }
        fields.merge(changes) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        let url = selection.appendingPathComponent(hash(data) + ".dxmtrecipe")
        try write(data, to: url)
        return url
    }

    private func review(_ files: [URL], accepting: DarwinFEXShaderList? = nil) throws -> DarwinFEXShaderList? {
        try DarwinFEXShaderList.review(files, for: prefix, runtime: listRuntime, localRoot: localRoot,
                                       caches: caches, accepting: accepting)
    }

    func testOfflineListUsesOnlyLocalLibrariesAndNeedsAnExactAcceptance() throws {
        try enableLists()
        let local = try library("local", in: records)
        let remote = try library("remote", in: selection)
        let first = try descriptor("one", library: local), second = try descriptor("two", library: local)
        let missing = try descriptor("missing", library: remote)
        let old = try descriptor("old", library: local, changes: ["driver": String(repeating: "e", count: 32)])
        let future = try descriptor("future", library: local, changes: ["version": 2])
        let extra = try descriptor("extra", library: local, changes: ["cache": "/other", "binary": "payload"])
        let before = try fm.contentsOfDirectory(atPath: records.path).sorted()
        let offer = try XCTUnwrap(review([first, old, first, second, missing, extra, future]))
        XCTAssertEqual(offer.pipelines, 2)
        XCTAssertEqual(try review([second, first]), offer)
        XCTAssertNotEqual(try review([first]), try review([second]))
        XCTAssertNil(try review([first], accepting: offer))
        writeDriver(in: listRuntime, uuidByte: 0xee)
        XCTAssertNil(try review([first, second], accepting: offer))
        writeDriver(in: listRuntime, uuidByte: 0xaa)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: records.path).sorted(), before)
        let job = try XCTUnwrap(pending())
        _ = try job.perform(caches: caches, stop: { false }) { _, _, _, _ in .init() }
        XCTAssertNil(try pending())
        XCTAssertEqual(try review([first, second], accepting: offer), offer)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: records.path).sorted(),
                       (before + [first.lastPathComponent, second.lastPathComponent, ".prepared-v1"]).sorted())
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: archive.path).isEmpty)
        XCTAssertEqual(try pending()?.count, 3, "the normal worker, not list acceptance, owns replay and warmth")
        XCTAssertNil(try review([first, second, missing]))
        XCTAssertNil(try review([first, second], accepting: offer))
    }

    func testOfflineListRenderRequiresBothLibrariesAndAValidDescriptor() throws {
        try enableLists()
        let vertex = try library("vertex", in: records), pixel = try library("pixel", in: selection)
        let color: [String: Any] = ["format": 0, "mask": 15, "blend": false, "rgb": 0, "alpha": 0,
                                    "srcRGB": 1, "dstRGB": 0, "srcAlpha": 1, "dstAlpha": 0]
        var render: [String: Any] = ["colors": Array(repeating: color, count: 8), "fragmentBuffers": 0,
                                     "depth": 0, "stencil": 0, "samples": 1, "coverage": false, "rasterize": true,
                                     "topology": 3, "partition": 0, "step": 0, "winding": 0, "factor": 16]
        func file() throws -> URL {
            try descriptor("vs", library: vertex, changes: ["kind": "render", "render": render,
                                                           "fragment": ["name": "fs", "library": pixel]])
        }
        let good = try file()
        XCTAssertNil(try review([good]))
        _ = try library("pixel", in: records)
        render["samples"] = 3
        let bad = try file()
        let offer = try XCTUnwrap(review([good, bad]))
        XCTAssertEqual(offer.pipelines, 1)
        try write(Data("MTLB-edited".utf8), to: records.appendingPathComponent(pixel + ".metallib"))
        XCTAssertNil(try review([good], accepting: offer))
        XCTAssertFalse(fm.fileExists(atPath: records.appendingPathComponent(good.lastPathComponent).path))
    }

    func testIsolatedManualSelectionWithSharingOffOnlyTouchesItsOwnPrivateState() throws {
        let ordinary = records, ordinaryRoot = localRoot!
        try makePrefix(isolated: true)
        try enableLists()
        let file = try descriptor("local", library: library("isolated", in: records))
        let prefs = ShaderPreparation.defaults
        XCTAssertNil(prefs.object(forKey: ShaderPreparation.iCloudKey))
        XCTAssertNil(try DarwinFEXShaderList.review([file], for: prefix, runtime: listRuntime,
                                                   localRoot: ordinaryRoot, caches: caches))
        let offer = try XCTUnwrap(review([file]))
        let target = records.appendingPathComponent(file.lastPathComponent)
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        prefs.set(true, forKey: ShaderPreparation.iCloudKey)
        XCTAssertEqual(try review([file]), offer)
        prefs.set(false, forKey: ShaderPreparation.iCloudKey)
        XCTAssertEqual(try review([file], accepting: offer), offer)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: file))
        XCTAssertFalse(fm.fileExists(atPath: ordinary.appendingPathComponent(file.lastPathComponent).path))
        XCTAssertNil(prefs.object(forKey: "ShaderListOffersShown"))
        XCTAssertEqual(prefs.object(forKey: ShaderPreparation.iCloudKey) as? Bool, false)
        XCTAssertNil(try review([file]))
    }

    func testOfflineListRequiresMatchingLoadedRuntimeAndPrivateCache() throws {
        try enableLists()
        let file = try descriptor("one", library: library("local", in: records))
        let original = listRuntime!
        let offer = try XCTUnwrap(review([file]))
        for missing in ["fex.pipeline-archive.v1", "fex.dxmt-recipes.v1"] {
            listRuntime = try fixtureRuntime(features: ["fex.darwin.v1", missing])
            XCTAssertNil(try review([file]))
        }
        listRuntime = try fixtureRuntime()
        XCTAssertNil(try review([file], accepting: offer), "a different installation cannot inherit confirmation")
        listRuntime = original
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: records.path)
        XCTAssertThrowsError(try review([file], accepting: offer))
        XCTAssertFalse(fm.fileExists(atPath: records.appendingPathComponent(file.lastPathComponent).path))
    }

    func testOfflineSelectionCannotBypassSettingsBusyOwnerOrRevocation() throws {
        try enableLists()
        let file = try descriptor("one", library: library("local", in: records))
        let offer = try XCTUnwrap(review([file]))
        ShaderPreparation.defaults.set(true, forKey: ShaderPreparation.iCloudKey)
        ShaderPreparation.defaults.set(false, forKey: ShaderPreparation.prepareKey)
        XCTAssertNil(try review([file]))
        XCTAssertNil(try review([file], accepting: offer))
        ShaderPreparation.defaults.set(true, forKey: ShaderPreparation.prepareKey)
        for folder in [state!, records] {
            let locked = try DarwinFEXLocalDirectory(folder)
            XCTAssertEqual(flock(locked.fd, LOCK_EX | LOCK_NB), 0)
            XCTAssertNil(try review([file], accepting: offer))
            XCTAssertEqual(flock(locked.fd, LOCK_UN), 0)
        }
        prefix.metadata.settings.metalPipelineArchive = false
        XCTAssertNil(try review([file], accepting: offer))
        prefix.metadata.settings.metalPipelineArchive = true
        prefix.metadata.runtimeID = "wine"
        XCTAssertNil(try review([file], accepting: offer))
        prefix.metadata.runtimeID = RuntimeStore.fexRunnerID
        try write(Data("stale owner".utf8), to: owner)
        XCTAssertThrowsError(try review([file], accepting: offer))
        XCTAssertFalse(fm.fileExists(atPath: records.appendingPathComponent(file.lastPathComponent).path))
    }

    func testOfflineSelectionRejectsChangedLinkedAndNonLocalInputsWithoutImportingASubset() throws {
        try enableLists()
        let key = try library("local", in: records)
        let a = try descriptor("a", library: key), b = try descriptor("b", library: key)
        let offer = try XCTUnwrap(review([a, b]))
        let before = try fm.contentsOfDirectory(atPath: records.path).sorted()
        for path in ["Library/CloudStorage/Provider", "Library/Mobile Documents/account"] {
            XCTAssertNil(try review([sandbox.root.appendingPathComponent(path + "/" + a.lastPathComponent)]))
        }
        for ext in ["jsonl", "msl.z", "metallib", "mtlarchive"] {
            XCTAssertNil(try review([selection.appendingPathComponent("other." + ext)]))
        }
        XCTAssertNil(try review(Array(repeating: a, count: 257)))
        let original = sandbox.root.appendingPathComponent("original")
        try fm.moveItem(at: b, to: original)
        try fm.createSymbolicLink(at: b, withDestinationURL: original)
        XCTAssertNil(try review([a, b], accepting: offer))
        try fm.removeItem(at: b)
        try fm.linkItem(at: original, to: b)
        XCTAssertNil(try review([a, b], accepting: offer))
        try fm.removeItem(at: b)
        try write(Data(contentsOf: a), to: b)
        XCTAssertNil(try review([a, b], accepting: offer))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: records.path).sorted(), before)
    }
}
