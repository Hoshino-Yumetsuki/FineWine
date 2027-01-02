// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXShaderCachesTests: XCTestCase {
    private let fm = FileManager.default
    private var temp: URL!
    private var prefix: Prefix!
    private var caches: DarwinFEXShaderCaches!
    private var root: URL { temp.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin") }
    private var state: URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var database: URL { state.appendingPathComponent("dxmt-cache/shaders_310.db") }
    private var archive: URL { state.appendingPathComponent("dxmt-pipelines/123-456-1.mtlarchive") }
    private var mesa: URL { state.appendingPathComponent("home/.cache/mesa", isDirectory: true) }
    private var shader: URL { mesa.appendingPathComponent("mesa_shader_cache/ab/1234") }

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.appendingPathComponent("FEX Cache \(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var info = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        prefix = Prefix(metadata: info, directory: temp.appendingPathComponent("容器 Game", isDirectory: true))
        caches = try DarwinFEXShaderCaches(environment: ["HOME": temp.path], home: temp, isolated: false)
        try write(metadata, data: JSONEncoder().encode(info))
    }

    override func tearDownWithError() throws {
        if let temp { try fm.removeItem(at: temp) }
    }

    private func write(_ url: URL, data: Data = Data(repeating: 7, count: 5011)) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func claim() throws {
        let path = prefix.directory.path
        try write(owner, data: Data(((path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" : "") + path).utf8))
    }

    private func seed() throws {
        try claim()
        try write(database)
        try write(archive)
    }

    private func refused(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try caches.entries(for: prefix), file: file, line: line)
        XCTAssertThrowsError(try caches.clear(for: prefix), file: file, line: line)
        XCTAssertTrue(fm.fileExists(atPath: database.path), file: file, line: line)
    }

    func testMissingStateIsNotClaimedOrCreated() throws {
        XCTAssertTrue(try caches.entries(for: prefix).isEmpty)
        XCTAssertTrue(try caches.clear(for: prefix).isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try write(database)
        refused()
        XCTAssertFalse(fm.fileExists(atPath: owner.path))
    }

    func testPrivateAllocatedBytesAndIdempotentClearLeaveEverythingElseAlone() throws {
        try seed()
        let nested = state.appendingPathComponent("dxmt-cache/com.apple.metal/1/functions.data")
        let index = mesa.appendingPathComponent("mesa_shader_cache/index")
        for file in [nested, shader, index] { try write(file) }
        let kept = [state.appendingPathComponent("home/prefix/drive_c/game.exe"), state.appendingPathComponent("exit-code"),
                    state.appendingPathComponent("home/.cache/mesa-old/index"), state.appendingPathComponent("home/.cache/keep"),
                    temp.appendingPathComponent(".cache/mesa/index"),
                    ShaderCaches.mesaDirectory(inPrefix: prefix.directory).appendingPathComponent("index"),
                    root.appendingPathComponent("\(UUID().uuidString.lowercased())/dxmt-cache/shaders_310.db"),
                    ShaderCaches.dxmtArchiveDirectory(inPrefix: prefix.directory).appendingPathComponent("old.mtlarchive"),
                    ShaderPreparation.recipesDirectory(inPrefix: prefix.directory).appendingPathComponent("records.jsonl"),
                    temp.appendingPathComponent("Library/Caches/org.finewine.game/com.apple.metal/functions.data")]
        for file in kept { try write(file) }
        let sibling = state.appendingPathComponent("home/.cache/unrelated")
        try fm.createSymbolicLink(at: sibling, withDestinationURL: prefix.directory)
        func allocated(_ url: URL) -> Int64 {
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            return Int64(DEV_BSIZE) * info.st_blocks
        }
        let entries = try caches.entries(for: prefix)
        XCTAssertEqual(entries.map { $0.url.lastPathComponent }, ["dxmt-cache", "com.apple.metal", "dxmt-pipelines", "mesa"])
        XCTAssertEqual(entries.map(\.kind), [.dxmtShaders, .metal, .dxmtPipelines, .mesa])
        XCTAssertTrue(entries.allSatisfy { !$0.shared })
        XCTAssertEqual(entries.map(\.bytes), [allocated(database), allocated(nested), allocated(archive),
                                             allocated(shader) + allocated(index)])
        XCTAssertEqual(try caches.clear(for: prefix), entries.map(\.url))
        XCTAssertTrue(try caches.entries(for: prefix).isEmpty)
        XCTAssertTrue(try caches.clear(for: prefix).isEmpty)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: sibling.path), prefix.directory.path)
        for url in kept + [metadata, owner] { XCTAssertTrue(fm.fileExists(atPath: url.path), url.path) }
        for url in entries.map(\.url) { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
    }

    func testPrivateMetalSubtreesAndRecoveryAreNotPartOfTheTranslationDatabase() throws {
        try claim()
        let cache = database.deletingLastPathComponent()
        let recovery = cache.appendingPathComponent(".game-input-source.plist")
        let saved = Data(repeating: 9, count: 4096)
        try write(recovery, data: saved)
        XCTAssertTrue(try caches.entries(for: prefix).isEmpty)
        XCTAssertTrue(try caches.clear(for: prefix).isEmpty)
        for folder in ShaderCaches.metalFolders {
            try write(cache.appendingPathComponent(folder + "/content"))
        }
        try write(state.appendingPathComponent("dxmt-recipes/test.metallib"))
        var entries = try caches.entries(for: prefix)
        XCTAssertEqual(entries.map(\.kind), [.metal, .metal, .metal, .dxmtRecipes])
        XCTAssertEqual(entries.dropLast().map { $0.url.lastPathComponent }, ShaderCaches.metalFolders.sorted())
        XCTAssertTrue(entries.allSatisfy { !$0.shared && $0.bytes > 0 })
        try write(database)
        entries = try caches.entries(for: prefix)
        XCTAssertEqual(entries.first?.kind, .dxmtShaders)
        XCTAssertEqual(entries.first?.bytes, entries.last?.bytes)
        XCTAssertEqual(try caches.clear(for: prefix), entries.map(\.url))
        XCTAssertFalse(fm.fileExists(atPath: database.path))
        XCTAssertTrue(try caches.clear(for: prefix).isEmpty)
        XCTAssertEqual(try Data(contentsOf: recovery), saved)
    }

    func testUnsafeNestedMetalFileFailsBeforeClearingOtherTrees() throws {
        try seed()
        let metal = state.appendingPathComponent("dxmt-cache/com.apple.metal")
        try fm.createSymbolicLink(at: metal, withDestinationURL: temp)
        refused()
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
    }

    func testMesaOnlyDoesNotCreateOrRemoveItsParents() throws {
        try claim()
        let parent = mesa.deletingLastPathComponent()
        for missing in [parent.deletingLastPathComponent(), parent, mesa] {
            XCTAssertTrue(try caches.entries(for: prefix).isEmpty)
            XCTAssertTrue(try caches.clear(for: prefix).isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: missing.path))
            try fm.createDirectory(at: missing, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        XCTAssertTrue(try caches.entries(for: prefix).isEmpty)
        try write(shader)
        let expected = caches.root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("home/.cache/mesa", isDirectory: true)
        XCTAssertEqual(try caches.entries(for: prefix).map(\.url), [expected])
        XCTAssertEqual(try caches.clear(for: prefix), [expected])
        XCTAssertFalse(fm.fileExists(atPath: mesa.path))
        XCTAssertTrue(fm.fileExists(atPath: parent.path))
    }

    func testMovedGuestUsesOnlyTheReceiptedLiveTree() throws {
        try seed()
        try write(shader) // A leftover in the local UUID anchor is not the moved cache.
        let entry = try DarwinFEXLocalDirectory(prefix.directory)
        let guest = try DarwinFEXPlacement.guest(in: entry, id: prefix.id, create: true)
        let receipt = try DarwinFEXPlacement.receipt(id: prefix.id, entry: entry, state: guest)
        try entry.create(DarwinFEXPlacement.marker, data: receipt)
        try guest.create("runner.owner", data: receipt)
        try write(owner, data: receipt)
        let moved = prefix.directory.appendingPathComponent(DarwinFEXShaderCaches.statePath)
            .appendingPathComponent(prefix.id.uuidString.lowercased())
        let live = moved.appendingPathComponent("home/.cache/mesa", isDirectory: true)
        let snapshot = temp.appendingPathComponent("snapshot/FEX/home/.cache/mesa/index")
        let index = live.appendingPathComponent("index")
        try write(index)
        try write(snapshot)
        for marker in [prefix.directory.appendingPathComponent(DarwinFEXSnapshot.sentinel),
                       moved.appendingPathComponent(DarwinFEXRestoreTransaction.marker),
                       state.appendingPathComponent(DarwinFEXPlacement.journal)] {
            try write(marker)
            refused()
            XCTAssertTrue(fm.fileExists(atPath: index.path))
            try fm.removeItem(at: marker)
        }
        XCTAssertEqual(try caches.entries(for: prefix).map(\.url), [live])
        XCTAssertEqual(try caches.clear(for: prefix), [live])
        XCTAssertFalse(fm.fileExists(atPath: live.path))
        for file in [snapshot, shader, database, owner, moved.appendingPathComponent("runner.owner")] {
            XCTAssertTrue(fm.fileExists(atPath: file.path), file.path)
        }
    }

    func testOnlyTheClaimedPrefixAndCurrentDedicatedMetadataAreAccepted() throws {
        try seed()
        let claimed = try Data(contentsOf: owner)
        for invalid in [Data(), claimed + Data([10]), Data(temp.path.utf8)] {
            try write(owner, data: invalid)
            refused()
        }
        try write(owner, data: claimed)
        let saved = try Data(contentsOf: metadata)
        var changed = prefix.metadata
        changed.id = UUID()
        try write(metadata, data: JSONEncoder().encode(changed))
        refused()
        changed = prefix.metadata
        changed.runnerTarget = "other"
        try write(metadata, data: JSONEncoder().encode(changed))
        refused()
        changed = prefix.metadata
        changed.runtimeID = "wine"
        try write(metadata, data: JSONEncoder().encode(changed))
        refused()
        try write(metadata, data: saved)
        try write(prefix.directory.appendingPathComponent("system.reg"))
        refused()
    }

    func testCopiedPrefixCannotUseAnotherOwnersUUIDOrBorrowTheWineTarget() throws {
        try seed()
        prefix.directory = temp.appendingPathComponent("copy", isDirectory: true)
        try write(metadata, data: JSONEncoder().encode(prefix.metadata))
        refused()
        prefix.directory = temp.appendingPathComponent("容器 Game", isDirectory: true)
        prefix.metadata.runnerTarget = nil
        refused()
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.runtimeID = "wine"
        refused()
    }

    func testRunnerDirectoryLockForbidsClearButNotLiveSizes() throws {
        try seed()
        try write(shader)
        let fd = open(state.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(try caches.entries(for: prefix).count, 3)
        XCTAssertThrowsError(try caches.clear(for: prefix)) {
            XCTAssertEqual($0 as? DarwinFEXShaderCaches.Failure, .busy)
        }
        XCTAssertTrue(fm.fileExists(atPath: database.path))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
        XCTAssertTrue(fm.fileExists(atPath: shader.path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(try caches.clear(for: prefix).count, 3)
    }

    func testUnsafeMesaFailsBeforeClearingAnyTree() throws {
        try seed()
        let parent = mesa.deletingLastPathComponent()
        let ordinaryFile = parent.appendingPathComponent("mesa", isDirectory: false)
        try write(ordinaryFile, data: Data("keep".utf8))
        refused()
        XCTAssertEqual(try Data(contentsOf: ordinaryFile), Data("keep".utf8))
        try fm.removeItem(at: ordinaryFile)

        try write(shader)
        for url in [parent.deletingLastPathComponent(), parent, mesa, shader.deletingLastPathComponent(), shader] {
            let original = temp.appendingPathComponent("original")
            try fm.moveItem(at: url, to: original)
            try fm.createSymbolicLink(at: url, withDestinationURL: original)
            refused()
            try fm.removeItem(at: url)
            try fm.moveItem(at: original, to: url)
            try fm.setAttributes([.posixPermissions: url == mesa ? 0o755 : 0o777], ofItemAtPath: url.path)
            refused()
            try fm.setAttributes([.posixPermissions: url == shader ? 0o600 : 0o700], ofItemAtPath: url.path)
        }
        let link = parent.appendingPathComponent("outside")
        try fm.linkItem(at: shader, to: link)
        refused()
        try fm.removeItem(at: link)
        XCTAssertEqual(mkfifo(mesa.appendingPathComponent("pipe").path, 0o600), 0)
        refused()
        XCTAssertTrue(fm.fileExists(atPath: shader.path))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
    }

    func testNeverFollowRedirectsInAncestorsRecordsOrEitherTree() throws {
        try seed()
        for url in [root.deletingLastPathComponent(), root, state, owner, prefix.directory, metadata,
                    database.deletingLastPathComponent(), archive.deletingLastPathComponent(), archive] {
            let original = temp.appendingPathComponent("original")
            try fm.moveItem(at: url, to: original)
            try fm.createSymbolicLink(at: url, withDestinationURL: original)
            refused()
            try fm.removeItem(at: url)
            try fm.moveItem(at: original, to: url)
        }
        let link = state.appendingPathComponent("dxmt-pipelines/nested/link")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: link, withDestinationURL: prefix.directory)
        refused()
        XCTAssertTrue(fm.fileExists(atPath: metadata.path))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
    }

    func testUnsafePermissionsHardLinksAndFIFOsFailBeforeAnyRemoval() throws {
        try seed()
        for url in [root, state, owner, archive.deletingLastPathComponent()] {
            let mode = try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            refused()
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        let outside = temp.appendingPathComponent("extra-link")
        for url in [owner, metadata, archive] {
            try fm.linkItem(at: url, to: outside)
            refused()
            try fm.removeItem(at: outside)
        }
        XCTAssertEqual(mkfifo(state.appendingPathComponent("dxmt-pipelines/not-a-cache").path, 0o600), 0)
        refused()
    }

    func testHomeSelectionMatchesDevelopmentAndIsolatedLaunches() throws {
        try seed()
        let other = temp.appendingPathComponent("other")
        let override = try DarwinFEXShaderCaches(environment: [FineWinePaths.homeOverrideVariable: temp.path, "HOME": other.path],
                                                 home: other, isolated: true)
        XCTAssertEqual(try override.entries(for: prefix).count, 2)
        let isolated = try DarwinFEXShaderCaches(environment: ["HOME": temp.path], home: other, isolated: true)
        XCTAssertTrue(try isolated.clear(for: prefix).isEmpty)
        XCTAssertEqual(try caches.entries(for: prefix).count, 2)
    }

    func testLocalCaptureRequiresTheMatchingRunnerAndBackgroundPreference() throws {
        let domain = "FEXCaptureTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let saved = ShaderPreparation.defaults
        ShaderPreparation.defaults = defaults
        defer { ShaderPreparation.defaults = saved; defaults.removePersistentDomain(forName: domain) }
        let key = DarwinFEXGraphics.prepareVariable
        let source = [key: "1", "FW_DXMT_RECIPES_DIR": "/untrusted"]
        let full = ["fex.darwin.v1", "fex.pipeline-archive.v1", "fex.dxmt-recipes.v1"]
        for features in [full, Array(full.dropLast()), [full[0], full[2]]] {
            let box = Sandbox()
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features)
            let runner = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
            let client = RunnerClient(executable: runner.executable, runtimeID: RuntimeStore.fexRunnerID)
            defaults.set(true, forKey: ShaderPreparation.iCloudKey)
            defaults.set(false, forKey: ShaderPreparation.prepareKey)
            XCTAssertNil(client.startEnvironment(for: "launch", from: source)[key])
            defaults.set(true, forKey: ShaderPreparation.prepareKey)
            for command in ["hello", "running", "launch", "run-file", "tool"] {
                let env = client.startEnvironment(for: command, from: source)
                let optedIn = features == full && ["launch", "run-file", "tool"].contains(command)
                XCTAssertEqual(env[key], optedIn ? "1" : nil)
                XCTAssertNil(env["FW_DXMT_RECIPES_DIR"])
            }
        }
    }

    func testGlobalApplyReachesTheNextPlanWithoutReplacingManualLimits() throws {
        let domain = "FEXShaderCachesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let saved = ShaderPreparation.defaults
        ShaderPreparation.defaults = defaults
        defer { ShaderPreparation.defaults = saved; defaults.removePersistentDomain(forName: domain) }
        let sandbox = Sandbox()
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.pipeline-archive.v1"])
        let runner = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let client = RunnerClient(executable: runner.executable, runtimeID: RuntimeStore.fexRunnerID)
        let key = DarwinFEXGraphics.globalArchiveVariable
        let source = [key: "999"]
        XCTAssertNil(client.startEnvironment(for: "running", from: source, isolated: false)[key])
        var settings = PrefixSettings()
        func launch() throws -> Int? {
            let env = client.startEnvironment(for: "launch", from: source, isolated: false)
            let global = try XCTUnwrap(env[key])
            return try DarwinFEXGraphics(settings: settings, globalArchiveGiB: global).pipelineArchiveMiB
        }
        var limits = ShaderCacheLimits()
        limits.archive = ShaderCacheLimit(gib: 17)
        ShaderPreparation.cacheLimits = limits
        XCTAssertEqual(try launch(), 17408)
        settings.pipelineArchiveLimit = ShaderCacheLimit(gib: 4)
        limits.archive.unlimited = true
        ShaderPreparation.cacheLimits = limits
        XCTAssertEqual(try launch(), 4096)
        settings.useGlobalPipelineArchiveLimit = true
        XCTAssertEqual(try launch(), 0)
        XCTAssertEqual(settings.pipelineArchiveLimit.gib, 4)
        settings.metalPipelineArchive = false
        XCTAssertNil(try launch())
    }
}
