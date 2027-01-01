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
    private var records: URL { state.appendingPathComponent("dxmt-recipes", isDirectory: true) }
    private var archive: URL { state.appendingPathComponent("dxmt-pipelines", isDirectory: true) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var receipt: URL { records.appendingPathComponent(".prepared-v1") }

    override func setUpWithError() throws {
        sandbox = Sandbox()
        caches = try DarwinFEXShaderCaches(environment: [:], home: sandbox.root, isolated: false)
        var info = PrefixMetadata(name: "Local", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        info.settings.pipelineArchiveLimit = ShaderCacheLimit(gib: 1)
        prefix = Prefix(metadata: info, directory: sandbox.root.appendingPathComponent("Game", isDirectory: true))
        state = sandbox.root.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin/" + prefix.id.uuidString.lowercased())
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
