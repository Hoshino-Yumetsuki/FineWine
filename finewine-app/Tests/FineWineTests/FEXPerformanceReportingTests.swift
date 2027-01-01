// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
import FineWineCore
@testable import FineWine

final class FEXPerformanceReportingTests: XCTestCase {
    private typealias Target = FEXPerformanceTarget
    private typealias Capture = FEXPerformanceCapture

    private func fixture(at folder: URL = URL(fileURLWithPath: "/example/private", isDirectory: true)) -> (Prefix, WineRuntime) {
        let id = RuntimeStore.fexRunnerID
        var metadata = PrefixMetadata(name: "Private prefix /Users/private", runtimeID: id)
        metadata.settings.graphicsBackend = .dxvk
        metadata.runnerTarget = "x64"
        var manifest = RuntimeManifest(id: id, name: "Private runtime", version: "1", wineVersion: "",
                                       formatVersion: 3, root: folder.path)
        manifest.kind = "runner"
        manifest.runnerProtocol = 1
        manifest.runner = "runner"
        return (Prefix(metadata: metadata, directory: folder), WineRuntime(manifest: manifest, root: folder, kind: .external))
    }

    private func target() throws -> Target {
        let (prefix, runtime) = fixture()
        return try XCTUnwrap(Target(prefix, runtime: runtime))
    }

    func testOnlyDedicatedSavedX64PrefixAndFEXRunnerQualify() {
        var (prefix, runtime) = fixture()
        XCTAssertNotNil(Target(prefix, runtime: runtime))
        XCTAssertNil(Target(prefix, runtime: nil))
        prefix.metadata.runtimeID = "wine"
        XCTAssertNil(Target(prefix, runtime: runtime))
        prefix.metadata.runtimeID = RuntimeStore.fexRunnerID
        prefix.metadata.runnerTarget = nil
        XCTAssertNil(Target(prefix, runtime: runtime))
        prefix.metadata.runnerTarget = "x64"
        runtime.manifest.kind = "wine"
        XCTAssertNil(Target(prefix, runtime: runtime))
        runtime.manifest.kind = "runner"
        runtime.manifest.id = "another-runner"
        XCTAssertNil(Target(prefix, runtime: runtime))
    }

    func testSessionRequiresOneCanonicalLaunchNotNameOrPID() throws {
        func read(_ launches: [String]) throws -> UUID? {
            let rows = launches.map { ["launch": $0, "name": "C:\\private\\name.exe", "pid": 42] as [String: Any] }
            let data = try JSONSerialization.data(withJSONObject: rows)
            return try Target.session(in: JSONDecoder().decode([RunnerClient.RunningLaunch].self, from: data))
        }
        let valid = "f443d781-70d6-4f8e-8274-09dc84b00cf2"
        XCTAssertNil(try read([]))
        XCTAssertEqual(try read([valid]), UUID(uuidString: valid))
        for invalid in [[valid, valid], [valid, UUID().uuidString.lowercased()], [""], ["42"], [valid.uppercased()],
                        [valid.replacingOccurrences(of: "-4f", with: "-1f")], [valid.replacingOccurrences(of: "-82", with: "-02")]] {
            XCTAssertThrowsError(try read(invalid))
        }
    }

    func testRunnerQueryChecksHelloCurrentFolderAndLaunchWithoutDisplayOrDebugLog() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let (prefix, runtime) = fixture(at: folder)
        let target = try XCTUnwrap(Target(prefix, runtime: runtime))
        let metadata = folder.appendingPathComponent(PrefixStore.metadataName)
        try JSONEncoder().encode(prefix.metadata).write(to: metadata)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
        let runner = folder.appendingPathComponent("runner")
        let answers = folder.appendingPathComponent("running.json")
        let session = UUID()
        let script = #"""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1"]}' ;;
          running) [ "$2" = --prefix ] && [ "$3" -ef . ] && /bin/cat running.json ;;
          *) exit 125 ;;
        esac
        """#
        try Data(script.utf8).write(to: runner)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        try Data(#"{"running":[{"launch":"\#(session.uuidString.lowercased())","name":"private.exe","pid":null}]}"#.utf8)
            .write(to: answers)
        let active = try await target.session()
        XCTAssertEqual(active, session)
        try Data(#"{"running":[]}"#.utf8).write(to: answers)
        let idle = try await target.session()
        XCTAssertNil(idle)
        try Data("not JSON".utf8).write(to: answers)
        do { _ = try await target.session(); XCTFail("A failed lookup is not an exit") } catch {}
        try Data(#"{"running":[]}"#.utf8).write(to: answers)
        let (replacement, _) = fixture(at: folder)
        try JSONEncoder().encode(replacement.metadata).write(to: metadata)
        do { _ = try await target.session(); XCTFail("Folder now belongs to another UUID") } catch {}
        try JSONEncoder().encode(prefix.metadata).write(to: metadata)
        try Data(script.replacingOccurrences(of: "fex.darwin.v1", with: "fex.darwin.v10").utf8).write(to: runner)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        do { _ = try await target.session(); XCTFail("An unrelated hello is not a session") } catch {}
    }

    @MainActor func testObservedEarlyExitIsLocalAnonymousAndNotAnARMReport() async throws {
        let target = try target(), launch = UUID()
        var current = SuspendingClock.now
        var answers: [UUID?] = [launch, launch, nil]
        var sent = [PerformanceReport]()
        let capture = Capture(lookup: { _ in answers.removeFirst() }, now: { current },
                              pause: { current += .seconds(7) }, send: { report, _ in sent.append(report) })
        await capture.start(target)?.value
        XCTAssertEqual(capture.phase, .review)
        XCTAssertTrue(capture.ended)
        let report = try XCTUnwrap(capture.report)
        XCTAssertEqual(report.durationSeconds, 7, "Do not count the unconfirmed interval before exit")
        XCTAssertEqual(report.game, "unavailable")
        XCTAssertEqual(report.graphicsDriver, "unavailable")
        XCTAssertEqual(report.d3dLevel, "unavailable")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["schemaVersion", "fineWineVersion", "game", "macModel", "cpu", "gpu", "ramGB",
                                       "avgFps", "graphicsDriver", "d3dLevel", "durationSeconds"])
        XCTAssertTrue(json["avgFps"] is NSNull)
        for forbidden in ["private", "DXVK", "DX12", "D3D12", target.id.uuidString, launch.uuidString, target.directory.path] {
            XCTAssertFalse(report.json.localizedCaseInsensitiveContains(forbidden))
        }
        XCTAssertNil(PerformanceReportStore.load(for: target.id))
        XCTAssertFalse(capture.consent)
        XCTAssertTrue(sent.isEmpty)
        capture.title = "Public Title"
        capture.consent = true
        answers = [nil]
        await capture.submit(target)?.value
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.game, "Public Title")
        XCTAssertEqual(capture.phase, .sent)
        XCTAssertNil(capture.report)
    }

    @MainActor func testIdleZeroDurationFailureAndRestartNeverBecomeSuccess() async throws {
        let target = try target(), launch = UUID()
        for (samples, phase): ([UUID?], Capture.Phase) in [([nil], .notRunning), ([launch, nil], .unverified),
                ([launch, launch, UUID()], .unverified), ([launch, launch], .unverified)] {
            var answers = samples, current = SuspendingClock.now
            let capture = Capture(lookup: { _ in
                guard !answers.isEmpty else { throw FineWineError("private runner output") }
                return answers.removeFirst()
            }, now: { current }, pause: { current += .seconds(2) }, send: { _, _ in XCTFail("unexpected upload") })
            await capture.start(target)?.value
            XCTAssertEqual(capture.phase, phase)
            XCTAssertNil(capture.report)
            XCTAssertNil(capture.submit(target))
        }
    }

    @MainActor func testConsentIsForOneExactPreviewAndOneAttempt() async throws {
        let target = try target(), other = try self.target(), launch = UUID()
        var current = SuspendingClock.now
        var sent = [PerformanceReport]()
        let capture = Capture(lookup: { _ in launch }, now: { current }, pause: { current += .seconds(61) },
                              send: { report, endpoint in
            XCTAssertEqual(endpoint, PerformanceReporting.endpoint)
            sent.append(report)
            if sent.count == 1 { throw FineWineError("private transport detail") }
        })
        await capture.start(target)?.value
        XCTAssertEqual(capture.report?.durationSeconds, 60)
        XCTAssertFalse(capture.ended)
        for privateTitle in ["", "/Users/private", "C:\\private", "name.exe", "a@b", "x\ny", "a\u{202e}b",
                             launch.uuidString, String(repeating: "a", count: 129)] {
            capture.title = privateTitle
            capture.consent = true
            XCTAssertNil(capture.submit(target))
            XCTAssertEqual(capture.report?.game, "unavailable")
        }
        capture.title = "Public Title"
        XCTAssertNil(capture.submit(target))
        capture.consent = true
        capture.title = "公开名称 2"
        XCTAssertFalse(capture.consent)
        XCTAssertNil(capture.submit(target))
        capture.consent = true
        XCTAssertNil(capture.submit(other))
        XCTAssertTrue(sent.isEmpty)
        let preview = try XCTUnwrap(capture.report)
        let first = try XCTUnwrap(capture.submit(target))
        XCTAssertNil(capture.submit(target))
        await first.value
        XCTAssertEqual(capture.phase, .failed)
        XCTAssertEqual(sent, [preview])
        XCTAssertNil(capture.submit(target), "Retry needs fresh consent")
        capture.consent = true
        await capture.submit(target)?.value
        XCTAssertEqual(sent, [preview, preview])
        XCTAssertNil(capture.submit(target))
    }

    @MainActor func testChangedSessionAtSubmitInvalidatesReviewEvenWithSamePrefix() async throws {
        let target = try target()
        var current = SuspendingClock.now, launch = UUID()
        let capture = Capture(lookup: { _ in launch }, now: { current }, pause: { current += .seconds(60) },
                              send: { _, _ in XCTFail("consent belongs to the previous session") })
        await capture.start(target)?.value
        capture.title = "Public Title"
        capture.consent = true
        launch = UUID()
        await capture.submit(target)?.value
        XCTAssertEqual(capture.phase, .unverified)
        XCTAssertNil(capture.report)
        XCTAssertFalse(capture.consent)
        XCTAssertTrue(capture.title.isEmpty)
    }

    @MainActor func testExistingWineReportIsNeitherRestoredNorOverwrittenByFEX() async throws {
        let (prefix, runtime) = fixture()
        let target = try XCTUnwrap(Target(prefix, runtime: runtime))
        let settings = prefix.metadata.settings
        let wine = PerformanceMachineInfo.report(game: prefix.name, settings: settings, durationSeconds: 49, avgFps: 51.5)
        XCTAssertEqual(wine.graphicsDriver, settings.graphicsBackend.displayName)
        XCTAssertEqual(wine.avgFps, 51.5)
        PerformanceReportStore.save(wine, for: prefix.id)
        defer { UserDefaults.standard.removeObject(forKey: "FineWine.performance-report.\(prefix.id.uuidString)") }
        let launch = UUID()
        var current = SuspendingClock.now
        let capture = Capture(lookup: { _ in launch }, now: { current }, pause: { current += .seconds(60) },
                              send: { _, _ in XCTFail("local preview only") })
        XCTAssertNil(capture.report)
        await capture.start(target)?.value
        XCTAssertEqual(capture.report?.game, "unavailable")
        XCTAssertNil(capture.report?.avgFps)
        XCTAssertEqual(PerformanceReportStore.load(for: prefix.id), wine)
    }

    @MainActor func testCancelledObservationCannotFinishOverAReplacementCapture() async throws {
        let old = try target(), new = try target(), launch = UUID()
        var current = SuspendingClock.now
        var pending: CheckedContinuation<UUID?, Never>?
        let started = expectation(description: "old observation waiting for its last sample")
        var calls = 0
        let capture = Capture(lookup: { target in
            if target == old {
                calls += 1
                if calls == 2 { return await withCheckedContinuation { pending = $0; started.fulfill() } }
            }
            return launch
        }, now: { current }, pause: { current += .seconds(60) }, send: { _, _ in XCTFail("local preview only") })
        let previous = try XCTUnwrap(capture.start(old))
        await fulfillment(of: [started], timeout: 2)
        XCTAssertNil(capture.start(new))
        capture.reset()
        await capture.start(new)?.value
        capture.title = "New Title"
        capture.consent = true
        pending?.resume(returning: nil)
        await previous.value
        XCTAssertEqual(capture.phase, .review)
        XCTAssertEqual(capture.report?.game, "New Title")
        XCTAssertTrue(capture.canSubmit)
    }

    @MainActor func testSwitchWhileAwaitingOldQueryCannotPublishOrSubmit() async throws {
        let old = try target(), new = try target(), launch = UUID()
        var current = SuspendingClock.now
        var pending: CheckedContinuation<UUID?, Never>?
        let started = expectation(description: "old session preflight")
        var deferNext = false
        let capture = Capture(lookup: { target in
            if target == old && deferNext {
                return await withCheckedContinuation { pending = $0; started.fulfill() }
            }
            return launch
        }, now: { current }, pause: { current += .seconds(60) }, send: { _, _ in XCTFail("cancelled preflight") })
        await capture.start(old)?.value
        capture.title = "Old Title"
        capture.consent = true
        deferNext = true
        let previous = try XCTUnwrap(capture.submit(old))
        await fulfillment(of: [started], timeout: 2)
        capture.reset()
        await capture.start(new)?.value
        pending?.resume(returning: launch)
        await previous.value
        XCTAssertEqual(capture.phase, .review)
        XCTAssertEqual(capture.report?.game, "unavailable")
        XCTAssertFalse(capture.consent)
        capture.reset()
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.report)
    }
}
