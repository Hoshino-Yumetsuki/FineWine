// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXLaunchLogTests: XCTestCase {
    private var root: URL!
    private var prefix: Prefix!
    private let fm = FileManager.default
    private var paths: FineWinePaths { FineWinePaths(root: root, shortcuts: root.appendingPathComponent("Shortcuts")) }
    private var folder: URL { paths.logs.appendingPathComponent("Guest", isDirectory: true) }
    private var outcome: RunnerOutcome {
        RunnerOutcome(status: 1, result: RunnerResult(status: "exited", exitCode: 42), finalLine: "synthetic secret")
    }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var metadata = PrefixMetadata(name: "Example", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = "x64"
        prefix = Prefix(metadata: metadata, directory: root.appendingPathComponent("Guest", isDirectory: true))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws { if let root { try fm.removeItem(at: root) } }

    private func log(_ second: Int = 0) -> URL {
        folder.appendingPathComponent(String(format: "2026-12-31 12.34.%02d Demo.log", second))
    }
    private func debug(_ second: Int = 0) -> URL {
        folder.appendingPathComponent(log(second).deletingPathExtension().lastPathComponent + " debug", isDirectory: true)
    }
    private func attachment(_ second: Int = 0) -> URL { debug(second).appendingPathComponent("fex-session.log") }
    private func session(_ second: Int = 0, limit: LaunchLogLimit? = nil) throws -> DarwinFEXLaunchLog {
        try XCTUnwrap(DarwinFEXLaunchLog(prefix: prefix, log: log(second), logsRoot: paths.logs, limit: limit))
    }

    func testDefaultPreservesPrimaryLogAndNeverWritesAttachmentsOrRawArguments() throws {
        XCTAssertEqual(DarwinFEXLaunchLog.header(for: "launch"), "FineWine: Darwin FEX x64 launch")
        XCTAssertEqual(DarwinFEXLaunchLog.header(for: "private-input"), "FineWine: Darwin FEX x64 request")
        let audit = try session()
        XCTAssertEqual(audit.notes, [])
        let original = Data(repeating: 120, count: 5000)
        try original.write(to: log())
        audit.record("wsd: private-input")
        audit.finish(outcome)
        XCTAssertEqual(try Data(contentsOf: log()), original)
        XCTAssertFalse(fm.fileExists(atPath: debug().path))
        func unexpectedRead() -> LaunchLogLimit? { XCTFail("Unexpected settings read outside x64"); return nil }
        prefix.metadata.runnerTarget = "other"
        XCTAssertNil(DarwinFEXLaunchLog(prefix: prefix, log: log(), logsRoot: paths.logs, limit: unexpectedRead()))
        prefix.metadata.runnerTarget = "x64"
        prefix.metadata.runtimeID = "vm"
        XCTAssertNil(DarwinFEXLaunchLog(prefix: prefix, log: log(), logsRoot: paths.logs, limit: unexpectedRead()))
    }

    func testDebugCollectorGetsBoundedCountersNotRawDiagnostics() throws {
        prefix.metadata.settings.debugLogging = true
        let audit = try session(limit: LaunchLogLimit(bytes: 4096))
        XCTAssertTrue(audit.notes.joined().contains("FineWine: debug logging is on"))
        try Data(audit.notes.joined().utf8).write(to: log())
        for sample in ["[FEXCore E] NoExec instruction in entry block: PRIVATE", "wsd: PRIVATE",
                       "neptune unixlib wsi (wsd): alive: PRIVATE", "123:err:example:PRIVATE", "PRIVATE"] {
            audit.record(sample)
        }
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in audit.record("lkd: PRIVATE") }
        audit.finish(outcome)
        audit.record("lkd: PRIVATE")
        audit.finish(outcome)
        let body = try String(contentsOf: attachment(), encoding: .utf8)
        for item in ["core.noexec=1", "display=1", "wsi.heartbeat=1", "wine.error=1", "other=1", "lkd=1000",
                     "runner.status=1", "guest.exit=42"] { XCTAssertTrue(body.contains(item + "\n"), item) }
        XCTAssertFalse(body.contains("PRIVATE"))
        XCTAssertFalse(body.contains("secret"))
        XCTAssertLessThanOrEqual(body.utf8.count, 4096)
        let main = try String(contentsOf: log(), encoding: .utf8)
        XCTAssertEqual(main.components(separatedBy: PrefixService.debugLoggingExitLine + " 42").count, 2)
        let collector = LogCollector(paths: paths, userName: "fixture", diagnosticReports: nil)
        XCTAssertEqual(collector.debugFolderItems(for: prefix).map { $0.source.lastPathComponent }, ["fex-session.log"])
    }

    func testFinalLimitKeepsHeadAndTailAndNeverShortensTheProtocolResult() throws {
        let original = "start" + String(repeating: "x", count: 9000) + "end"
        let result = log().deletingPathExtension().appendingPathExtension("result.json")
        try Data(original.utf8).write(to: log())
        try Data(original.utf8).write(to: result)
        try session(limit: LaunchLogLimit(bytes: 2048)).finish(outcome)
        let text = try String(contentsOf: log(), encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("start") && text.hasSuffix("end"))
        XCTAssertLessThanOrEqual(text.utf8.count, 2048)
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), original)
    }

    func testFailureIsNotAGuestExitAndRotationOnlyRemovesOwnedAttachments() throws {
        prefix.metadata.settings.debugLogging = true
        try fm.createDirectory(at: debug(0), withIntermediateDirectories: false)
        let unrelated = Data("not an FEX attachment".utf8)
        try unrelated.write(to: attachment(0))
        let failure = RunnerOutcome(status: 126, result: RunnerResult(status: "failed", failure: "PRIVATE"), finalLine: nil)
        for i in 1...12 {
            try Data("fixture".utf8).write(to: log(i))
            try session(i).finish(failure)
        }
        XCTAssertEqual(try Data(contentsOf: attachment(0)), unrelated)
        XCTAssertEqual((1...12).filter { fm.fileExists(atPath: attachment($0).path) }.count, PrefixService.debugLogFoldersKept)
        XCTAssertFalse(try String(contentsOf: log(12), encoding: .utf8).contains(PrefixService.debugLoggingExitLine))
        let text = try String(contentsOf: attachment(12), encoding: .utf8)
        XCTAssertTrue(text.contains("outcome=failed"))
        XCTAssertFalse(text.contains("PRIVATE"))
    }

    func testRunnerTerminationIsNotAProgramExitEvenWithAReservedExitCode() throws {
        prefix.metadata.settings.debugLogging = true
        for (number, status, expected) in [(1, Int32(137), "forced"), (2, Int32(143), "terminated")] {
            try Data("start".utf8).write(to: log(number))
            try session(number).finish(RunnerOutcome(status: status, result: RunnerResult(status: "terminated"), finalLine: nil))
            let summary = try String(contentsOf: attachment(number), encoding: .utf8)
            XCTAssertTrue(summary.contains("outcome=\(expected)\n"))
            XCTAssertFalse(summary.contains("guest.exit="))
            XCTAssertFalse(try String(contentsOf: log(number), encoding: .utf8).contains(PrefixService.debugLoggingExitLine))
        }
        try Data("start".utf8).write(to: log(3))
        let exited = RunnerResult(status: "exited", exitCode: 137)
        try session(3).finish(RunnerOutcome(status: 137, result: exited, finalLine: nil))
        let summary = try String(contentsOf: attachment(3), encoding: .utf8)
        XCTAssertTrue(summary.contains("outcome=exited\nguest.exit=137\n"))
    }

    func testUnconfirmedWrapperStatusAndRawFinalLineCannotClaimGuestExit() throws {
        prefix.metadata.settings.debugLogging = true
        try Data("start".utf8).write(to: log())
        try session().finish(RunnerOutcome(status: 1, result: nil, finalLine: "private: exit 999"))
        let text = try String(contentsOf: attachment(), encoding: .utf8)
        XCTAssertTrue(text.contains("runner.status=1\noutcome=unconfirmed\n"))
        XCTAssertFalse(text.contains("guest.exit="))
        XCTAssertFalse(text.contains("private"))
        XCTAssertEqual(try String(contentsOf: log(), encoding: .utf8), "start")
    }

    func testUnlimitedLogStillBoundsAttachmentsAndNeverReplacesAnotherWritersFile() throws {
        prefix.metadata.settings.debugLogging = true
        let raw = Data(repeating: 0x78, count: 16_384)
        try raw.write(to: log())
        let audit = try session(limit: nil)
        audit.record(String(repeating: "private", count: 8_192))
        audit.finish(outcome)
        let first = try Data(contentsOf: attachment())
        XCTAssertLessThanOrEqual(first.count, 4096)
        XCTAssertTrue(try Data(contentsOf: log()).starts(with: raw))
        try session(limit: nil).finish(RunnerOutcome(status: 126, result: nil, finalLine: nil))
        XCTAssertEqual(try Data(contentsOf: attachment()), first)
        var info = stat()
        XCTAssertEqual(lstat(attachment().path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testInvalidPathsAndLinksNeverReceiveWrites() throws {
        prefix.metadata.settings.debugLogging = true
        let external = root.appendingPathComponent("external.log")
        let bytes = Data(repeating: 97, count: 8192)
        try bytes.write(to: external)
        XCTAssertNil(DarwinFEXLaunchLog(prefix: prefix, log: external, logsRoot: paths.logs, limit: nil))
        try fm.createSymbolicLink(at: log(1), withDestinationURL: external)
        try fm.linkItem(at: external, to: log(2))
        for n in 1...2 {
            try session(n, limit: LaunchLogLimit(bytes: 1024)).finish(outcome)
            XCTAssertFalse(fm.fileExists(atPath: debug(n).path))
        }
        XCTAssertEqual(try Data(contentsOf: external), bytes)
        try Data("fixture".utf8).write(to: log(3))
        try fm.createSymbolicLink(at: debug(3), withDestinationURL: root)
        try session(3).finish(outcome)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("fex-session.log").path))
        try session(4).finish(outcome)
        XCTAssertFalse(fm.fileExists(atPath: debug(4).path))
    }
}
