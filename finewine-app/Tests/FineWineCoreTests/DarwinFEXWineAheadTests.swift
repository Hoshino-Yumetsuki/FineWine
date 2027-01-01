// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXWineAheadTests: XCTestCase {
    private let box = Sandbox()
    private let id = RuntimeStore.fexRunnerID
    private let feature = "fex.wine-ahead.v1"

    private func fixture(features: [String]? = nil, answer: String = #"{"prepared":true}"#, status: Int = 0) throws
        -> (PrefixService, Prefix, FakeRunner) {
        let hello = RunnerHello(protocol: 1, runner: id, features: features ?? ["fex.darwin.v1", feature])
        let fake = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let prepare = "prepare) echo '\(answer)'; exit \(status);;"
        box.write(FakeRunner.script.replacingOccurrences(of: "targets)", with: prepare + "\n  targets)"), to: fake.executable)
        fake.install(in: box, id: id)
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil)
        var service = PrefixService(paths: box.paths, runner: RecordingRunner(), runtimes: store)
        service.findProcesses = { _ in XCTFail("A runner has no local Wine processes to scan"); return [] }
        let runtime = try XCTUnwrap(store.runtime(id: id))
        var prefix = try service.createPrefix(name: "提前准备 Wine \(UUID().uuidString)", runtime: runtime, runnerTarget: RuntimeStore.fexTarget)
        prefix.metadata.settings.startWineAhead = true
        try service.prefixes.save(prefix)
        return (service, prefix, fake)
    }

    func testOneShotPreparationUsesOnlyTheNegotiatedPrefixAndTarget() throws {
        let (service, prefix, fake) = try fixture()
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let before = try Data(contentsOf: metadata)
        XCTAssertTrue(service.startWineAhead(in: prefix))
        XCTAssertEqual(fake.calls("prepare"), [["prepare", "--prefix", prefix.directory.path, "--target", RuntimeStore.fexTarget]])
        XCTAssertEqual(fake.workingDirectory(of: "prepare"), prefix.directory.path)
        XCTAssertTrue(Set(fake.environment(of: "prepare").keys).isSubset(of: RunnerClient.inheritedVariables))
        XCTAssertTrue(service.runningProgramNames(in: prefix).isEmpty)
        XCTAssertTrue(service.endWineStartedAhead(in: prefix))
        XCTAssertFalse(fake.calls().contains { ["stop", "launch", "tool", "run-file"].contains($0.first ?? "") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.driveC.path))
        XCTAssertEqual(try Data(contentsOf: metadata), before)
    }

    func testDisabledBusySteamAndDriverTracesNeverRequestPreparation() throws {
        let (service, prefix, fake) = try fixture()
        func reject(_ change: (inout PrefixMetadata) -> Void) throws {
            var changed = prefix
            change(&changed.metadata)
            try service.prefixes.save(changed)
            XCTAssertFalse(service.startWineAhead(in: changed))
        }
        try reject { $0.settings.startWineAhead = false }
        XCTAssertFalse(service.startWineAhead(in: prefix), "a stale selection must not re-enable the option")
        try reject { $0.steamAppID = "123" }
        try reject { $0.settings.debugChannels = "-all,+driverinit" }
        try reject { $0.settings.environment = [.init(name: "WINEDEBUG", value: "-all,trace+wdfldr")] }
        try service.prefixes.save(prefix)
        service.wineAheadGate.reserve(prefix.id)
        XCTAssertFalse(service.startWineAhead(in: prefix))
        service.wineAheadGate.release(prefix.id)
        let processes = RunnerProcesses.shared
        processes.add(123, name: "Fixture", prefix: prefix.directory)
        defer { processes.remove(123, prefix: prefix.directory) }
        XCTAssertFalse(service.startWineAhead(in: prefix))
        XCTAssertFalse(service.endWineStartedAhead(in: prefix))
        XCTAssertTrue(fake.calls("prepare").isEmpty)
        XCTAssertTrue(fake.calls("stop").isEmpty)
    }

    func testExactReceiptAndTypedPositiveResponseRequired() throws {
        for features in [[feature], ["fex.darwin.v1"], ["fex.darwin.v1", feature + "0"]] {
            let (service, prefix, fake) = try fixture(features: features)
            XCTAssertFalse(service.startWineAhead(in: prefix))
            XCTAssertTrue(fake.calls("prepare").isEmpty)
        }
        for (answer, status) in [(#"{"prepared":false}"#, 0), (#"{"prepared":1}"#, 0), ("{}", 0), (#"{"prepared":true}"#, 126)] {
            let (service, prefix, fake) = try fixture(answer: answer, status: status)
            XCTAssertFalse(service.startWineAhead(in: prefix))
            XCTAssertEqual(fake.calls("prepare").count, 1)
            XCTAssertTrue(fake.calls("launch").isEmpty)
        }
    }
}
