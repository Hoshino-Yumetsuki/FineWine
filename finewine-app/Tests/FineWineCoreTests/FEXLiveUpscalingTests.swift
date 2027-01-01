// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
import notify
@testable import FineWineCore

final class FEXLiveUpscalingTests: XCTestCase {
    private let sandbox = Sandbox()
    private let supported = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: [
        "fex.darwin.v1", "fex.display.v1", "fex.metalfx.v1", "fex.live-metalfx.v1"
    ])

    private func runner(hello: RunnerHello? = nil) throws -> (WineRuntime, FakeRunner) {
        let data = try JSONEncoder().encode(hello ?? supported)
        let fake = FakeRunner(in: sandbox, hello: String(decoding: data, as: UTF8.self))
        let script = FakeRunner.script.replacingOccurrences(of: #"echo '{"running":[]}'"#,
                                                            with: #"cat "$prefix/running.json""#)
        sandbox.write(script, to: fake.executable)
        let json = fake.manifestJSON(id: RuntimeStore.fexRunnerID)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(json.utf8))
        return (WineRuntime(manifest: manifest, root: fake.root, kind: .external), fake)
    }

    private func makePrefix(launches: [String]) throws -> Prefix {
        var metadata = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = "x64"
        let directory = sandbox.root.appendingPathComponent(metadata.id.uuidString, isDirectory: true)
        let running = launches.map { ["launch": $0, "name": "Game.exe"] }
        sandbox.write(try JSONEncoder().encode(["running": running]), to: directory.appendingPathComponent("running.json"))
        return Prefix(metadata: metadata, directory: directory)
    }

    func testSameNameWithoutPIDResolvesOnlyWithinRequestedPrefix() async throws {
        let (runtime, fake) = try runner()
        let a = UUID(), b = UUID()
        let first = try makePrefix(launches: [a.uuidString.lowercased()])
        let second = try makePrefix(launches: [b.uuidString.lowercased()])
        XCTAssertEqual(try LiveUpscaling.fexSession(runtime: runtime, prefix: first), a)
        XCTAssertEqual(try LiveUpscaling.fexSession(runtime: runtime, prefix: second), b)
        XCTAssertEqual(fake.calls("running"), [["running", "--prefix", first.directory.path],
                                                ["running", "--prefix", second.directory.path]])
    }

    func testOldOrUnverifiedHelloNeverQueriesRunning() async throws {
        let prefix = try makePrefix(launches: [UUID().uuidString.lowercased()])
        var wrongID = supported, wrongProtocol = supported
        wrongID.runner = "other"
        wrongProtocol.protocol = 2
        var rejected = [wrongID, wrongProtocol]
        for feature in supported.features {
            var hello = supported
            hello.features.removeAll { $0 == feature }
            rejected.append(hello)
        }
        for hello in rejected {
            let (runtime, fake) = try runner(hello: hello)
            XCTAssertNil(try LiveUpscaling.fexSession(runtime: runtime, prefix: prefix), "\(hello)")
            XCTAssertTrue(fake.calls("running").isEmpty)
        }
    }

    func testWrongPrefixOrRuntimeNeverQueriesRunner() async throws {
        let (runtime, fake) = try runner()
        let prefix = try makePrefix(launches: [UUID().uuidString.lowercased()])
        var wine = prefix, wrongTarget = prefix
        wine.metadata.runtimeID = "wine"
        wrongTarget.metadata.runnerTarget = "arm64"
        XCTAssertNil(try LiveUpscaling.fexSession(runtime: runtime, prefix: wine))
        XCTAssertNil(try LiveUpscaling.fexSession(runtime: runtime, prefix: wrongTarget))
        var other = runtime, incompatible = runtime
        other.manifest.id = "other"
        incompatible.manifest.runnerProtocol = 2
        XCTAssertNil(try LiveUpscaling.fexSession(runtime: other, prefix: prefix))
        XCTAssertNil(try LiveUpscaling.fexSession(runtime: incompatible, prefix: prefix))
        XCTAssertTrue(fake.calls().isEmpty)
    }

    func testRequiresExactlyOneCanonicalUUIDv4AndPropagatesQueryErrors() async throws {
        let (runtime, _) = try runner()
        let valid = "b2c65e39-e78a-450e-9bc9-4e81108d3cdb"
        let other = UUID().uuidString.lowercased()
        let invalid: [[String]] = [[], [valid, other], [valid, valid], [valid, "bad"], ["bad"], [valid.uppercased()],
                                   ["b2c65e39-e78a-150e-9bc9-4e81108d3cdb"], ["b2c65e39-e78a-450e-7bc9-4e81108d3cdb"]]
        for launches in invalid {
            let prefix = try makePrefix(launches: launches)
            XCTAssertNil(try LiveUpscaling.fexSession(runtime: runtime, prefix: prefix), "\(launches)")
        }
        let broken = try makePrefix(launches: [valid])
        sandbox.write("not JSON", to: broken.directory.appendingPathComponent("running.json"))
        XCTAssertThrowsError(try LiveUpscaling.fexSession(runtime: runtime, prefix: broken))
    }

    private func command(_ session: UUID) -> String {
        "finewine.metalfx.fex.\(session.uuidString.lowercased())"
    }

    private func hold(_ name: String) -> Int32 {
        var token: Int32 = 0
        XCTAssertEqual(notify_register_check(name, &token), UInt32(NOTIFY_STATUS_OK))
        addTeardownBlock { [token] in _ = notify_cancel(token) }
        return token
    }

    func testMissingOrInvalidAckDoesNotWriteOrPost() {
        let session = UUID()
        XCTAssertNil(LiveUpscaling.current(session: session))
        XCTAssertFalse(LiveUpscaling.set(true, session: session))

        let listener = hold(command(session))
        var posted: Int32 = 0
        // The first check always reports a post, even for a new name.
        XCTAssertEqual(notify_check(listener, &posted), UInt32(NOTIFY_STATUS_OK))
        let ack = hold(command(session) + ".applied")
        for value in [0, 3, UInt64.max] {
            XCTAssertEqual(notify_set_state(ack, value), UInt32(NOTIFY_STATUS_OK))
            XCTAssertNil(LiveUpscaling.current(session: session))
            XCTAssertFalse(LiveUpscaling.set(true, session: session))
        }
        var state: UInt64 = 0
        XCTAssertEqual(notify_get_state(listener, &state), UInt32(NOTIFY_STATUS_OK))
        XCTAssertEqual(state, 0)
        XCTAssertEqual(notify_check(listener, &posted), UInt32(NOTIFY_STATUS_OK))
        XCTAssertEqual(posted, 0)
    }

    private func listen(_ session: UUID, expecting state: UInt64) -> XCTestExpectation {
        let received = expectation(description: command(session))
        var token: Int32 = 0
        let status = notify_register_dispatch(command(session), &token, DispatchQueue.global()) { token in
            var value: UInt64 = 0
            XCTAssertEqual(notify_get_state(token, &value), UInt32(NOTIFY_STATUS_OK))
            XCTAssertEqual(value, state)
            received.fulfill()
        }
        XCTAssertEqual(status, UInt32(NOTIFY_STATUS_OK))
        addTeardownBlock { [token] in _ = notify_cancel(token) }
        return received
    }

    func testCommandsAndAppliedStatesAreIndependentPerSession() {
        let a = UUID(), b = UUID()
        let turnOn = listen(a, expecting: 1), turnOff = listen(b, expecting: 2)
        let ackA = hold(command(a) + ".applied"), ackB = hold(command(b) + ".applied")
        XCTAssertEqual(notify_set_state(ackA, 2), UInt32(NOTIFY_STATUS_OK))
        XCTAssertEqual(notify_set_state(ackB, 1), UInt32(NOTIFY_STATUS_OK))

        XCTAssertTrue(LiveUpscaling.set(true, session: a))
        wait(for: [turnOn], timeout: 2)
        XCTAssertEqual(LiveUpscaling.current(session: a), false)
        XCTAssertEqual(LiveUpscaling.current(session: b), true)
        XCTAssertEqual(notify_set_state(ackA, 1), UInt32(NOTIFY_STATUS_OK))
        XCTAssertEqual(LiveUpscaling.current(session: a), true)

        XCTAssertTrue(LiveUpscaling.set(false, session: b))
        wait(for: [turnOff], timeout: 2)
        XCTAssertEqual(LiveUpscaling.current(session: b), true)
        XCTAssertEqual(notify_set_state(ackB, 2), UInt32(NOTIFY_STATUS_OK))
        XCTAssertEqual(LiveUpscaling.current(session: b), false)
        XCTAssertEqual(LiveUpscaling.current(session: a), true)
    }
}
