import XCTest
@testable import FineWineCore

final class LaunchLogLimitTests: XCTestCase {
    private let sandbox = Sandbox()
    private let limit = LaunchLogLimit(bytes: 100_000)
    private var log: URL { sandbox.paths.logs.appendingPathComponent("Game-1234/2026-12-20 10.00.00 Game.log") }

    func testALogOverTheLimitKeepsItsStartAndItsEnd() throws {
        let lines = (0..<20_000).map { "line \($0)\n" }.joined()
        sandbox.write(lines, to: log)
        limit.apply(to: sandbox.paths.logs)

        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(String(lines.prefix(50_000)) + "\nFineWine: "))
        XCTAssertTrue(text.hasSuffix("\n" + String(lines.suffix(10_000))))
        XCTAssertLessThan(text.utf8.count, 61_000)
    }

    func testOnlyLaunchLogsOverTheLimitAreShortened() throws {
        let long = String(repeating: "x", count: 100_001)
        let layer = log.deletingLastPathComponent().appendingPathComponent("vkd3d-proton.log")
        let outside = sandbox.root.appendingPathComponent("outside.log")
        sandbox.write(String(long.dropLast()), to: log)
        sandbox.write(long, to: layer)
        sandbox.write(long, to: outside)
        try FileManager.default.createSymbolicLink(
            at: log.deletingLastPathComponent().appendingPathComponent("2026-12-20 11.00.00 Link.log"), withDestinationURL: outside)
        limit.apply(to: sandbox.paths.logs)
        XCTAssertEqual(try Data(contentsOf: log).count, 100_000)
        XCTAssertEqual(try Data(contentsOf: layer).count, 100_001)
        XCTAssertEqual(try Data(contentsOf: outside).count, 100_001)
    }

    func testProgramsGoOnWritingToALogThatIsShortened() throws {
        let plan = LaunchPlan(executable: URL(fileURLWithPath: "/bin/sh"),
                              arguments: ["-c", "echo first; (yes child | head -n 200000) & yes parent | head -n 200000; wait; echo last"],
                              environment: [:], workingDirectory: sandbox.root)
        let ended = LockedBox(false)
        _ = try SystemProcessRunner().start(plan, logFile: log) { _ in ended.set(true) }
        let deadline = Date().addingTimeInterval(30)
        while !ended.get(), Date() < deadline { limit.apply(to: sandbox.paths.logs) }
        XCTAssertTrue(ended.get())
        limit.apply(to: sandbox.paths.logs)

        let data = try Data(contentsOf: log)
        XCTAssertLessThanOrEqual(data.count, 100_000)
        XCTAssertFalse(data.contains(0), "a hole where the log was cut")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("first\n"))
        XCTAssertTrue(text.contains("FineWine: this log passed its size limit"))
        XCTAssertTrue(text.hasSuffix("last\n"))
    }

    func testTheUsersLimit() throws {
        let suite = "finewine-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LaunchLogLimit(defaults: defaults)?.bytes, 100 << 20)
        defaults.set(250, forKey: LaunchLogLimit.sizeKey)
        XCTAssertEqual(LaunchLogLimit(defaults: defaults)?.bytes, 250 << 20)
        defaults.set(-1, forKey: LaunchLogLimit.sizeKey)
        XCTAssertEqual(LaunchLogLimit(defaults: defaults)?.bytes, 1 << 20)
        defaults.set(Int.max, forKey: LaunchLogLimit.sizeKey)
        XCTAssertEqual(LaunchLogLimit(defaults: defaults)?.bytes, 1 << 40)
        defaults.set(true, forKey: LaunchLogLimit.unlimitedKey)
        XCTAssertNil(LaunchLogLimit(defaults: defaults))
    }
}
