// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class PrefixRuntimePolicyTests: XCTestCase {
    private let fexID = RuntimeStore.fexRunnerID
    private let sandbox = Sandbox()
    private let recorder = RecordingRunner()
    private lazy var service: PrefixService = {
        let wine = sandbox.makeRuntime(manifest: RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12"))
        return PrefixService(paths: sandbox.paths, runner: recorder,
                             runtimes: RuntimeStore(paths: sandbox.paths, bundledRoot: wine))
    }()

    private func prefix(_ id: String?, target: String? = nil) throws -> Prefix {
        var prefix = try service.prefixes.create(name: UUID().uuidString, runtimeID: id)
        prefix.metadata.runnerTarget = target
        try service.prefixes.save(prefix)
        return prefix
    }

    private func installFEX() -> FakeRunner {
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1"]}"#)
        fake.install(in: sandbox, id: fexID)
        return fake
    }

    func testPickerReservesTheIDWithoutProbingOrTreatingAnX64TargetAsFEX() throws {
        let fake = installFEX()
        let vm = FakeRunner(in: sandbox)
        vm.install(in: sandbox)
        let runtimes = service.runtimes.list()
        let fex = try XCTUnwrap(runtimes.first { $0.id == fexID })
        var impostor = try XCTUnwrap(service.runtimes.bundled)
        impostor.manifest.id = fexID
        let guest = PrefixRuntimePolicy(try prefix(fexID, target: "x64").metadata)
        XCTAssertEqual(runtimes.filter(guest.includes), [fex])
        XCTAssertTrue(guest.allows(fexID, in: runtimes))
        XCTAssertFalse(guest.includes(impostor))
        XCTAssertFalse(guest.allows(fexID, in: [impostor]))
        XCTAssertFalse(guest.allows(fexID, in: []))
        for id in [nil, "wine", "missing", "seemless"] as [String?] {
            XCTAssertFalse(guest.allows(id, in: runtimes))
            let other = PrefixRuntimePolicy(try prefix(id, target: "x64").metadata)
            XCTAssertEqual(Set(runtimes.filter(other.includes).map(\.id)), ["wine", "seemless"])
            XCTAssertFalse(other.includes(impostor))
            XCTAssertFalse(other.allows(fexID, in: runtimes))
            XCTAssertFalse(other.allows(fexID, in: []))
            XCTAssertTrue(other.allows("wine", in: runtimes))
            XCTAssertTrue(other.allows("seemless", in: runtimes))
        }
        XCTAssertTrue(fake.calls().isEmpty)
        XCTAssertTrue(vm.calls().isEmpty)
    }

    func testPreflightAndBothCoreEntryPointsRejectCrossingWithoutSideEffects() throws {
        let fake = installFEX()
        let runtimes = service.runtimes.list()
        for (original, destination) in [(try prefix("wine"), fexID), (try prefix("wine", target: "x64"), fexID),
                                        (try prefix(fexID, target: "x64"), "wine")] {
            let file = original.directory.appendingPathComponent(PrefixStore.metadataName)
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try service.validateSettingsSelection(destination, for: original, in: runtimes))
            var draft = original
            draft.metadata.runtimeID = destination
            draft.metadata.settings.metalHUD.toggle()
            for target in [nil, "x64"] as [String?] {
                draft.metadata.runnerTarget = target
                XCTAssertThrowsError(try service.saveSettings(draft))
                XCTAssertThrowsError(try service.applySettings(to: draft))
            }
            XCTAssertEqual(try Data(contentsOf: file), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.driveC.path))
        }
        XCTAssertTrue(fake.calls().isEmpty)
        XCTAssertTrue(recorder.ran.isEmpty)
        XCTAssertTrue(recorder.started.isEmpty)
    }

    func testMissingWrongTargetOrImpersonatingRunnerCannotRewriteFEX() throws {
        let original = try prefix(fexID, target: "x64")
        var draft = original
        draft.metadata.settings.fastX87.toggle()
        XCTAssertThrowsError(try service.validateSettingsSelection("wine", for: original, in: service.runtimes.list()))
        XCTAssertThrowsError(try service.saveSettings(draft))
        for hello in [#"{"protocol":1,"runner":"other","features":["fex.darwin.v1"]}"#,
                      #"{"protocol":1,"runner":"fex-darwin-x64","features":[]}"#] {
            FakeRunner(in: sandbox, hello: hello).install(in: sandbox, id: fexID)
            XCTAssertThrowsError(try service.saveSettings(draft))
            XCTAssertThrowsError(try service.applySettings(to: draft))
        }
        _ = installFEX()
        for target in [nil, "wrong"] as [String?] {
            let invalid = try prefix(fexID, target: target)
            XCTAssertThrowsError(try service.validateSettingsSelection(fexID, for: invalid, in: service.runtimes.list()))
            XCTAssertThrowsError(try service.saveSettings(invalid))
            XCTAssertEqual(service.prefixes.load(directory: invalid.directory)?.metadata.runnerTarget, target)
        }
        XCTAssertEqual(service.prefixes.load(directory: original.directory)?.metadata, original.metadata)
        XCTAssertTrue(recorder.ran.isEmpty)
    }

    func testRechecksDiskAfterPreflightAndAfterWineReturns() throws {
        let original = try prefix("wine")
        try service.validateSettingsSelection("wine", for: original, in: service.runtimes.list())
        let store = service.prefixes
        var changed = original
        changed.metadata.runtimeID = fexID // Deliberately missing a target; still never Wine.
        try store.save(changed)
        XCTAssertThrowsError(try service.saveSettings(original))
        XCTAssertThrowsError(try service.applySettings(to: original))
        XCTAssertTrue(recorder.ran.isEmpty)
        try store.save(original)
        recorder.onRun = { _ in
            do { try store.save(changed) } catch { XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try service.applySettings(to: original))
        XCTAssertEqual(recorder.ran.count, 1)
        XCTAssertEqual(store.load(directory: original.directory)?.metadata.runtimeID, fexID)
    }

    func testStaleTargetReplacedPrefixAndUnreadableMetadataFailClosed() throws {
        let original = try prefix("wine", target: "x64")
        let file = original.directory.appendingPathComponent(PrefixStore.metadataName)
        var stale = original
        stale.metadata.runnerTarget = nil
        XCTAssertThrowsError(try service.saveSettings(stale))
        XCTAssertEqual(service.prefixes.load(directory: original.directory)?.metadata.runnerTarget, "x64")
        var replacement = original
        replacement.metadata.id = UUID()
        try service.prefixes.save(replacement)
        XCTAssertThrowsError(try service.saveSettings(original))
        XCTAssertEqual(service.prefixes.load(directory: original.directory)?.id, replacement.id)
        let damaged = Data(#"{"runtimeID":"fex-darwin-x64"}"#.utf8)
        try damaged.write(to: file)
        XCTAssertThrowsError(try service.applySettings(to: original))
        XCTAssertThrowsError(try service.saveSettings(original))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        XCTAssertTrue(recorder.ran.isEmpty)
    }

    func testWineSwitchAndSameRunnerEditsRemainAvailable() throws {
        let other = sandbox.makeRuntime(manifest: RuntimeManifest(id: "other", name: "Other", version: "2", wineVersion: "12"))
        try service.runtimes.installManaged(from: other)
        var wine = try prefix("wine")
        try service.validateSettingsSelection("other", for: wine, in: service.runtimes.list())
        wine.metadata.runtimeID = "other"
        try service.saveSettings(wine)
        _ = try service.applySettings(to: wine)
        XCTAssertEqual(service.prefixes.load(directory: wine.directory)?.metadata.runtimeID, "other")
        XCTAssertEqual(recorder.ran.count, 1)

        _ = installFEX()
        FakeRunner(in: sandbox).install(in: sandbox)
        for id in [fexID, "seemless"] {
            var guest = try prefix(id, target: "x64")
            guest.metadata.settings.metalHUD.toggle()
            try service.validateSettingsSelection(id, for: guest, in: service.runtimes.list())
            try service.saveSettings(guest)
            XCTAssertEqual(try service.applySettings(to: guest), guest)
            XCTAssertEqual(service.prefixes.load(directory: guest.directory)?.metadata, guest.metadata)
        }
        XCTAssertEqual(recorder.ran.count, 1)
    }
}
