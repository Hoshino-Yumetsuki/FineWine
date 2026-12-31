import XCTest
@testable import FineWineCore

final class ShaderOverlayTests: XCTestCase {
    private var suite: UserDefaults!
    private var saved: UserDefaults!

    override func setUp() {
        saved = ShaderOverlay.defaults
        let name = "ShaderOverlayTests-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: name)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        ShaderOverlay.defaults = suite
    }

    override func tearDown() {
        ShaderOverlay.defaults = saved
    }

    func testCompactUntilChosen() {
        XCTAssertEqual(ShaderOverlay.detail, .compact)
        XCTAssertEqual(ShaderOverlay.environment, ["FINEWINE_SHADER_OVERLAY": "compact"])
    }

    func testChoiceIsKeptAndStartsPrograms() {
        ShaderOverlay.detail = .detailed
        XCTAssertEqual(ShaderOverlay.detail, .detailed)
        XCTAssertEqual(ShaderOverlay.environment["FINEWINE_SHADER_OVERLAY"], "detailed")
        ShaderOverlay.detail = .off
        XCTAssertEqual(ShaderOverlay.environment["FINEWINE_SHADER_OVERLAY"], "off")
    }

    func testUnknownStoredValueMeansCompact() {
        suite.set("loud", forKey: ShaderOverlay.defaultsKey)
        XCTAssertEqual(ShaderOverlay.detail, .compact)
    }

    private func fexRunner(_ sandbox: Sandbox, features: [String], id: String = RuntimeStore.fexRunnerID,
                           version: Int = 1) throws -> FakeRunner {
        let hello = RunnerHello(protocol: version, runner: id, features: features)
        return FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
    }

    func testDarwinFEXOnlyGetsTheAppChoiceOnRunCommands() throws {
        let sandbox = Sandbox()
        let fake = try fexRunner(sandbox, features: ["fex.darwin.v1", "fex.display.v1", "fex.shader-overlay.v1"])
        let client = RunnerClient(executable: fake.executable, runtimeID: RuntimeStore.fexRunnerID)
        for (command, detail) in zip(["launch", "run-file", "tool"], ShaderOverlayDetail.allCases) {
            ShaderOverlay.detail = detail
            let status = LockedBox<Int32?>(nil)
            _ = try client.start([command], in: sandbox.root, log: sandbox.root.appendingPathComponent("test.log"),
                                 result: nil, onExit: { status.set($0.status) })
            XCTAssertTrue(waitUntil { status.get() != nil })
            XCTAssertEqual(status.get(), 0)
            let env = fake.environment(of: command)
            XCTAssertEqual(env["FINEWINE_SHADER_OVERLAY"], detail.rawValue)
            XCTAssertEqual(env["FINEWINE_SHADER_NOTIFY"], ShaderOverlay.notificationName)
            XCTAssertEqual(Set(env.keys).subtracting(RunnerClient.inheritedVariables),
                           ["FINEWINE_SHADER_OVERLAY", "FINEWINE_SHADER_NOTIFY"])
        }
        _ = try client.targets()
        for command in ["hello", "targets"] {
            let env = fake.environment(of: command)
            XCTAssertFalse(env.isEmpty)
            XCTAssertTrue(Set(env.keys).isSubset(of: RunnerClient.inheritedVariables))
        }
        XCTAssertEqual(fake.calls("hello").count, 1)
    }

    func testDarwinFEXIgnoresShellValuesAndSelectsOnlyItsOwnLiveChannel() throws {
        let sandbox = Sandbox()
        let fake = try fexRunner(sandbox, features: ["fex.darwin.v1", "fex.display.v1", "fex.shader-overlay.v1"])
        let client = RunnerClient(executable: fake.executable, runtimeID: RuntimeStore.fexRunnerID)
        let source = ["FINEWINE_SHADER_OVERLAY": "detailed", "FINEWINE_SHADER_NOTIFY": "other.app",
                      "FINEWINE_PROGRAM_NAME": "fake", "FINEWINE_HOME": "/test/home", "WINEPREFIX": "/other"]
        suite.set("invalid", forKey: ShaderOverlay.defaultsKey)
        for (isolated, channel) in [(false, "finewine.shaderoverlay"), (true, "finewine.shaderoverlay.DualDev")] {
            let env = client.startEnvironment(for: "launch", from: source, isolated: isolated)
            XCTAssertEqual(env, ["HOME": "/test/home", "FINEWINE_SHADER_OVERLAY": "compact",
                                 "FINEWINE_SHADER_NOTIFY": channel])
            for command in ["hello", "check", "targets", "programs", "running", "stop", "play", "channel"] {
                XCTAssertEqual(client.startEnvironment(for: command, from: source, isolated: isolated), ["HOME": "/test/home"])
            }
        }
        XCTAssertEqual(ShaderOverlay.notificationName,
                       FineWinePaths.isIsolatedDevelopment ? "finewine.shaderoverlay.DualDev" : "finewine.shaderoverlay")
        XCTAssertEqual(ShaderOverlay.environment, ["FINEWINE_SHADER_OVERLAY": "compact"])
        let other = RunnerClient(executable: fake.executable, runtimeID: "third-party")
        XCTAssertEqual(other.startEnvironment(for: "launch", from: source), [:])
    }

    func testDarwinFEXRequiresExactIdentityProtocolAndDisplayFeatures() throws {
        let sandbox = Sandbox()
        let id = RuntimeStore.fexRunnerID
        let base = ["fex.darwin.v1", "fex.display.v1"]
        let overlay = "fex.shader-overlay.v1"
        let source = ["FINEWINE_SHADER_OVERLAY": "off", "FINEWINE_SHADER_NOTIFY": "finewine.shaderoverlay"]
        for (runnerID, version, features) in [(id, 1, base), (id, 1, base + [overlay + "0", "fex.metalfx.v1"]),
                                              (id, 1, [base[0], overlay]), (id, 1, [base[1], overlay]),
                                              (id, 2, base + [overlay]), ("other", 1, base + [overlay])] {
            let fake = try fexRunner(sandbox, features: features, id: runnerID, version: version)
            let client = RunnerClient(executable: fake.executable, runtimeID: id)
            XCTAssertEqual(client.startEnvironment(for: "launch", from: source, isolated: false), [:])
        }
    }

    /// The values the overlay in winemac reads (cocoa_shaderoverlay.m: 1 off, 2 compact, 3 detailed).
    func testLiveSwitchStates() {
        XCTAssertEqual(ShaderOverlayDetail.off.notifyState, 1)
        XCTAssertEqual(ShaderOverlayDetail.compact.notifyState, 2)
        XCTAssertEqual(ShaderOverlayDetail.detailed.notifyState, 3)
    }

    func testPublishReachesTheNotification() {
        let scope = "finewine.tests.\(UUID().uuidString)."
        let normal = ShaderOverlay.LiveChannel(name: scope + ShaderOverlay.notificationName(isolated: false))
        let isolated = ShaderOverlay.LiveChannel(name: scope + ShaderOverlay.notificationName(isolated: true))
        ShaderOverlay.detail = .detailed
        XCTAssertTrue(normal.publish())
        ShaderOverlay.detail = .off
        XCTAssertTrue(isolated.publish())
        XCTAssertEqual(isolated.publishedState(), 1)
        XCTAssertEqual(normal.publishedState(), 3)
        ShaderOverlay.detail = .compact
        XCTAssertTrue(isolated.publish())
        XCTAssertEqual(isolated.publishedState(), 2)
        XCTAssertEqual(normal.publishedState(), 3)
    }

    func testTurningItOnAgainKeepsTheLastLevel() {
        XCTAssertEqual(ShaderOverlay.lastShown, .compact)
        ShaderOverlay.detail = .detailed
        ShaderOverlay.detail = .off
        XCTAssertEqual(ShaderOverlay.lastShown, .detailed)
    }
}
