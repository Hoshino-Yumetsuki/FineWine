import XCTest
@testable import FineWineCore

/// startMacHelper only writes its log inside the logs root, however the two paths are spelled.
final class SteamMacHelperLogTests: XCTestCase {
    func testTheLogMustBeInsideTheLogsRoot() throws {
        // Spelled with /private, as a sandbox under /var/folders is once its symlink is resolved.
        let base = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
            .appendingPathComponent("helper-log-\(UUID().uuidString)", isDirectory: true)
        let logs = base.appendingPathComponent("Logs", isDirectory: true)
        let outside = base.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent("Link"), withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: base) }

        let cases: [(name: String, log: URL, allowed: Bool)] = [
            ("folder not made yet", logs.appendingPathComponent("New Prefix/a.send.log"), true),
            ("folder that exists", logs.appendingPathComponent("a.send.log"), true),
            ("dot-dot out of the root", logs.appendingPathComponent("../Elsewhere/a.send.log"), false),
            ("symlink out of the root", logs.appendingPathComponent("Link/a.send.log"), false),
        ]
        for c in cases {
            let ended = expectation(description: c.name)
            ended.isInverted = !c.allowed
            do {
                _ = try PrefixService.startMacHelper(URL(fileURLWithPath: "/usr/bin/true"), arguments: [], environment: [:],
                                                     directory: base, log: c.log, logsRoot: logs) { _ in ended.fulfill() }
                XCTAssertTrue(c.allowed, c.name)
            } catch {
                XCTAssertFalse(c.allowed, "\(c.name): \(error)")
            }
            wait(for: [ended], timeout: c.allowed ? 5 : 0.2)
        }
    }
}
