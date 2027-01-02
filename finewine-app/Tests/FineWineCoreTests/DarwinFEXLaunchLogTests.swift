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
        XCTAssertEqual(Set(collector.debugFolderItems(for: prefix).map { $0.source.lastPathComponent }),
                       ["fex-session.log", "fex-wsd.log", "fex-fexcore.log", "fex-neptune.log", "fex-lkd.log", "fex-wine.log"])
    }

    private func report(_ lines: [String], at index: Int = 0, limit: LaunchLogLimit? = nil) throws -> String {
        prefix.metadata.settings.debugLogging = true
        let audit = try session(index, limit: limit)
        try Data("ordinary log".utf8).write(to: log(index))
        for line in lines { audit.record(line) }
        audit.finish(outcome)
        return try String(contentsOf: attachment(index), encoding: .utf8)
    }

    func testLayerEventsUseStderrOrderAndOnlyLocalNumbers() throws {
        prefix.metadata.settings.debugLogging = true
        let audit = try session()
        // Exercise the existing line reader, including CRLF and an unterminated last line.
        let input = [
            "wsd: listening on /Users/PRIVATE/wsd.sock (pid 81672, device PRIVATE, max 165 Hz)",
            "  7.941:af90:abce:trace:loaddll:build_module Loaded L\"C:\\PRIVATE.dll\" at 0xdeadbeef: native",
            "dxmt-archive: enabled at /Users/PRIVATE/cache (9987 existing chunks)",
            "neptune unixlib wsi (wsd): initialized for wsd window 65626 (3 images, 640x480, swapchain 9281)",
            "wsd: window 764 shown by macOS",
            "dxmt-archive: first Metal lookup hit",
            "neptune unixlib wsi (wsd): fence of present 9471 not signaled after 1 s (image 387)",
            "a private stderr message",
            "[FEXCore E] NoExec instruction in entry block: 0xabcdef01",
            "0100:0104:err:module:import_dll Library PRIVATE.dll not found",
            "neptune unixlib wsi (wsd): fence of present 9532 not signaled after 1 s (image 412)",
            "lkd: pid 81932 dies of signal 11 in tid 8871: fault at 0x888888 (si_code 375)",
            "wsd: client 81932 disconnected",
        ].joined(separator: "\r\n")
        try Data(input.utf8).write(to: log())
        let handle = try FileHandle(forReadingFrom: log())
        defer { try? handle.close() }
        RunnerClient.readLines(from: handle, record: { _ in }, onLine: audit.record)
        audit.finish(outcome)
        let text = try String(contentsOf: attachment(), encoding: .utf8)
        XCTAssertEqual(text, """
        FineWine Darwin FEX session v1
        runner.status=1
        outcome=exited
        guest.exit=42
        core.noexec=1
        display=3
        dxmt.archive=2
        lkd=1
        other=1
        wine.error=1
        wine.trace=1
        wsi=3
        stderr.lines=13
        event.wsd.listening=1 first=1 last=1
        event.wsd.window_shown=1 first=5 last=5
        event.wsd.disconnected=1 first=13 last=13
        event.dxmt.archive_enabled=1 first=3 last=3
        event.dxmt.lookup_hit=1 first=6 last=6
        event.neptune.wsi_ready=1 first=4 last=4
        event.neptune.fence_timeout=2 first=7 last=11
        event.fexcore.noexec=1 first=9 last=9
        event.lkd.signal_exit=1 first=12 last=12
        event.wine.dll_loaded=1 first=2 last=2
        event.wine.import_error=1 first=10 last=10

        """)
        XCTAssertTrue(try String(contentsOf: log(), encoding: .utf8).hasPrefix(input))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: debug().path)),
                       ["fex-session.log", "fex-wsd.log", "fex-fexcore.log", "fex-neptune.log", "fex-lkd.log", "fex-wine.log", "fex-dxmt.log"])
    }

    func testEventLogsExistWhileRunningAndNeverCopyUntrustedText() throws {
        prefix.metadata.settings.debugLogging = true
        let audit = try session(limit: LaunchLogLimit(bytes: 256))
        try Data("start".utf8).write(to: log())
        for _ in 0..<100 { audit.record("0112:trace:service:PRIVATE") }
        audit.record("wsd: window 13: no frame shown for 15 PRIVATE")
        audit.record("warn:  PRIVATE device lost")
        audit.record("wsd: window 13: frames shown again after 15 PRIVATE")
        XCTAssertFalse(fm.fileExists(atPath: attachment().path))
        let wine = try String(contentsOf: debug().appendingPathComponent("fex-wine.log"), encoding: .utf8)
        XCTAssertLessThanOrEqual(wine.utf8.count, 256)
        XCTAssertTrue(wine.contains("stderr=1 event=wine.trace\n"))
        XCTAssertTrue(wine.hasSuffix("events.truncated=1\n"))
        let host = debug().appendingPathComponent("fex-wsd.log")
        let before = try String(contentsOf: host, encoding: .utf8)
        XCTAssertTrue(before.contains("stderr=101 event=wsd.frames_stalled\n"))
        XCTAssertTrue(before.contains("stderr=103 event=wsd.frames_resumed\n"))
        XCTAssertFalse((before + wine).contains("PRIVATE"))
        XCTAssertFalse(fm.fileExists(atPath: debug().appendingPathComponent("fex-dxmt.log").path))
        audit.finish(outcome)
        audit.record("wsd: PRIVATE")
        XCTAssertEqual(try String(contentsOf: host, encoding: .utf8), before)
    }

    func testLayerRotationKeepsUnknownFilesAndDoesNotReopenStaleFolders() throws {
        prefix.metadata.settings.debugLogging = true
        try fm.createDirectory(at: debug(0), withIntermediateDirectories: false)
        let stale = debug(0).appendingPathComponent("fex-wine.log")
        try Data("unrelated".utf8).write(to: stale)
        for i in 0...(PrefixService.debugLogFoldersKept + 1) {
            try Data("start".utf8).write(to: log(i))
            let audit = try session(i)
            audit.record("wsd: listening on PRIVATE")
            audit.finish(outcome)
        }
        XCTAssertEqual(try String(contentsOf: stale, encoding: .utf8), "unrelated")
        XCTAssertFalse(fm.fileExists(atPath: debug(0).appendingPathComponent("fex-wsd.log").path))
        XCTAssertFalse(fm.fileExists(atPath: debug(1).path))
        XCTAssertTrue(fm.fileExists(atPath: debug(2).appendingPathComponent("fex-wsd.log").path))
    }

    func testNoAttributionFromQuotedMessagesOrGenericRendererSeverity() throws {
        let body = try report([
            "warn:  PRIVATE dxmt-archive: first Metal lookup hit", "err:  PRIVATE device lost",
            "title='wsd: window 778899 shown by macOS'", "C:\\PRIVATE:err:module:import_dll PRIVATE",
            "abc123:not-a-thread:warn:game:PRIVATE", "PRIVATE [FEXCore E] NoExec instruction",
            "wsd: client PRIVATE: request 123456 failed with -88", "lkd: PRIVATE:err:host:PRIVATE",
            "wsd: window 778899 [show]: screen=':err:module:import_dll PRIVATE'",
            "dxmt-archive: enabled at /PRIVATE/serialize failed: first Metal lookup hit",
            "[fexdarwin]   host pid 992344, thread \"PRIVATE\", host pc=0xfeedface",
            "neptune unixlib wsi (wsd): image 778899 -> buffer 0xdeadbeef (PRIVATE)",
            "err:   D3D11Fence: Invalid device handle in PRIVATE", "warn:  Failed to open D3DKMT adapter: PRIVATE",
            "neptune unixlib wsi (wsd): alive: PRIVATE", "wsd: window 778899 not shown by macOS: its frames wait",
            "guest.exit=992344\nevent.wine.import_error=999", String(repeating: "\u{301}", count: 100_000) + ":err:PRIVATE",
        ])
        XCTAssertTrue(body.contains("layer.warning_or_error=4\n"))
        XCTAssertEqual(body.split(separator: "\n").filter { $0.hasPrefix("event.") },
                       ["event.dxmt.archive_enabled=1 first=10 last=10"])
        for unexpected in ["PRIVATE", "778899", "feedface", "deadbeef", "992344", "wine.error", "wine.warning", "\u{301}"] {
            XCTAssertFalse(body.contains(unexpected), unexpected)
        }
    }

    func testDisplayAndRendererReportsAreNotFrameCountsOrDeviceIdentifiers() throws {
        let wsi = "neptune unixlib wsi (wsd): "
        let records = [
            ("wsd: client 123456 hello version 57423", "wsd.client_hello"),
            ("wsd: window 76543 pid 123456: 120 shown, queue 1.3 ms, acquire 0.2 ms", "wsd.frames_reported"),
            ("wsd: window 76543: no frame shown for 11.7 s, pointer and cursor given back", "wsd.frames_stalled"),
            ("wsd: window 76543: frames shown again after 12.2 s", "wsd.frames_resumed"),
            ("wsd: client 123456: request 1180106754 failed with -16", "wsd.request_failed"),
            ("wsd: client 123456 output backlog over 8 MiB, dropping it", "wsd.backlog_drop"),
            ("dxmt-archive: wrote 18762-123456-5.mtlarchive (733 pipelines, hits=45678, misses=324)", "dxmt.archive_written"),
            ("dxmt-archive: removed incompatible chunk /Users/PRIVATE/123456.mtlarchive", "dxmt.incompatible_chunk"),
            ("warn:  Failed to open D3DKMT adapter", "dxmt.adapter_warning"),
            ("err:   D3D12CreateDevice: Not a DXMT adapter", "dxmt.device_error"),
            ("err:   D3D11Fence: Invalid device handle", "dxmt.shared_fence_error"),
            (wsi + "alive: 123456 presents, 98654 shown events, 389 drains, in flight 2, window 76543", "neptune.heartbeat"),
            (wsi + "wineobelisk.so is not loaded (/Users/PRIVATE/driver)", "neptune.driver_unavailable"),
            (wsi + "no wsd window supplied", "neptune.no_window"),
            (wsi + "no free swapchain state (8764 in use)", "neptune.no_free_swapchain"),
            (wsi + "present of image 7531 for unknown swapchain 34567 ignored", "neptune.present_ignored"),
            (wsi + "123456 presents (0 shown events), last 60: interval avg 11.1 ms", "neptune.report_zero_shown"),
            (wsi + "234567 presents (98654 shown events), last 60: interval avg 12.3 ms", "neptune.report_with_shown"),
        ]
        let body = try report(records.map(\.0))
        for (offset, item) in records.enumerated() {
            XCTAssertTrue(body.contains("event.\(item.1)=1 first=\(offset + 1) last=\(offset + 1)\n"), item.1)
        }
        XCTAssertEqual(body.split(separator: "\n").filter { $0.hasPrefix("event.") }.count, records.count)
        XCTAssertNil(body.range(of: #"[0-9]{3,}|PRIVATE|/|mtlarchive|D3D"#, options: .regularExpression))
        XCTAssertFalse(body.contains("event.dxmt.lookup_hit"), "Writing a chunk does not demonstrate a Metal lookup hit")
    }

    func testUntrustedPayloadChangesDoNotChangeTheCompanion() throws {
        func samples(_ id: String, _ payload: String) -> [String] {
            ["[fexdarwin] lkd_init failed \(id)", "[fexdarwin] FATAL \(payload): signal \(id)",
             "lkd: exec_image failed with \(id) after the point of no return: killing pid \(id) with SIGSEGV",
             "lkd: mm: cannot reserve the guest window of \(id) bytes: \(id)",
             "lkd: net: socket ioctl 0x\(id) not implemented (-ENOTTY)", "lkd: BUG \(payload):\(id)",
             "\(id).716:\(id):\(id):err:module:loader_init Importing dlls for \(payload) failed, status \(id)",
             "\(id):err:\(payload):\(payload) \(id)", "\(id):warn:threadname:thread_name \(payload)",
             "\(id):trace:service:\(payload) \(payload)", "[FEXCore A] \(payload)",
             "dxmt-archive: serialize failed: \(payload)\0\nrunner.status=\(id)"]
        }
        let first = try report(samples("13579", "SecretGame"))
        let second = try report(samples("24680", "OtherTitle"), at: 1)
        XCTAssertEqual(first, second)
        for key in ["fexdarwin.init_failed", "fexdarwin.fatal", "lkd.exec_failed", "lkd.reserve_failed",
                    "lkd.unsupported_socket_ioctl", "lkd.bug", "wine.loader_error", "wine.other_error",
                    "wine.warning", "fexcore.assert", "dxmt.serialize_failed"] {
            XCTAssertTrue(first.contains("event.\(key)=1 "), key)
        }
        XCTAssertFalse(first.contains("event.wine.dll_loaded"))
        XCTAssertTrue(first.contains("wine.trace=1\n"))
    }

    func testArchiveReportsArePerObservationNotInferredFromMissingOutput() throws {
        let text = try report([
            "dxmt-archive: enabled at /PRIVATE (123 existing chunks)",
            "dxmt-archive: finished hits=0 misses=0",
            "dxmt-archive: finished hits=0 misses=98123",
            "dxmt-archive: finished hits=65321 misses=73321",
            "dxmt-archive: finished hits=0 misses=PRIVATE",
            "dxmt-archive: finished hits=12345 misses=0",
            "dxmt-archive: finished hits=0 misses=98765 PRIVATE",
        ])
        XCTAssertTrue(text.contains("event.dxmt.report_misses_only=1 first=3 last=3\n"))
        XCTAssertTrue(text.contains("event.dxmt.report_with_hits=2 first=4 last=6\n"))
        XCTAssertFalse(text.contains("event.dxmt.lookup_hit"))
        XCTAssertNil(text.range(of: #"[0-9]{3,}|PRIVATE"#, options: .regularExpression))
    }

    func testRepeatedEventsStayBoundedAndCannotDisplaceOtherLayers() throws {
        prefix.metadata.settings.debugLogging = true
        let audit = try session(limit: nil)
        try Data("start".utf8).write(to: log())
        audit.record("wsd: Metal setup failed: PRIVATE")
        DispatchQueue.concurrentPerform(iterations: 10_000) { i in
            audit.record("0020:fixme:channel_\(i):private_\(i) value=\(i)")
        }
        audit.record("[FEXCore ASSERT] PRIVATE")
        audit.finish(outcome)
        audit.record("[FEXCore ASSERT] PRIVATE")
        audit.finish(outcome)
        let text = try String(contentsOf: attachment(), encoding: .utf8)
        XCTAssertTrue(text.contains("event.wsd.metal_failed=1 first=1 last=1\n"))
        XCTAssertTrue(text.contains("event.wine.fixme=10000 first=2 last=10001\n"))
        XCTAssertTrue(text.contains("event.fexcore.assert=1 first=10002 last=10002\n"))
        XCTAssertLessThan(text.utf8.count, 512)
        XCTAssertFalse(text.contains("channel_"))
        XCTAssertFalse(text.contains("private"))
    }

    func testSmallLimitKeepsOutcomeAndWholeRecords() throws {
        let lines = ["wsd: Metal setup failed: PRIVATE", "dxmt-archive: serialize failed: PRIVATE",
                     "neptune unixlib wsi (wsd): BUFFER_ATTACH failed for image 98234",
                     "[FEXCore E] PRIVATE", "lkd: unimplemented syscall 778899 (PRIVATE) -> ENOSYS",
                     "0123:err:seh:call_seh_handlers PRIVATE"]
        let text = try report(lines, limit: LaunchLogLimit(bytes: 256))
        XCTAssertLessThanOrEqual(text.utf8.count, 256)
        XCTAssertTrue(text.contains("outcome=exited\nguest.exit=42\n"))
        XCTAssertTrue(text.hasSuffix("summary.truncated=1\n"))
        let unlimited = try report(lines, at: 1)
        XCTAssertTrue(unlimited.hasPrefix(String(text.dropLast("summary.truncated=1\n".count))))
        XCTAssertFalse(unlimited.contains("summary.truncated"))
        for event in ["wsd.metal_failed", "dxmt.serialize_failed", "neptune.attach_failed", "fexcore.error",
                      "lkd.unimplemented_syscall", "wine.seh_error"] {
            XCTAssertTrue(unlimited.contains("event.\(event)=1 "), event)
        }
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
        let main = "wsd: Metal setup failed: private stdout"
        try Data(main.utf8).write(to: log())
        let audit = try session()
        audit.record("lkd: pid 90432 dies of signal 11 in tid 88345 (si_code 12)")
        audit.record("fex-darwin-x64: exit 999 (0x000003e7)")
        audit.finish(RunnerOutcome(status: 1, result: nil, finalLine: "private: exit 999"))
        let text = try String(contentsOf: attachment(), encoding: .utf8)
        XCTAssertTrue(text.contains("runner.status=1\noutcome=unconfirmed\n"))
        XCTAssertTrue(text.contains("event.lkd.signal_exit=1 first=1 last=1\n"))
        XCTAssertFalse(text.contains("wsd.metal_failed"), "Do not rescan the combined log or attribute stdout")
        XCTAssertFalse(text.contains("guest.exit="))
        XCTAssertFalse(text.contains("private"))
        XCTAssertEqual(try String(contentsOf: log(), encoding: .utf8), main)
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

extension DarwinFEXLaunchLogTests {
    private var dx11: String {
        "neptune: guest swapchain: created api=D3D11 pid=0x0020 exe=launcher.exe hwnd=0x1004e size=128x80 fmt=28 buffers=1"
    }
    private var dx12: String {
        "neptune: guest swapchain12: created api=D3D12 pid=0x0128 exe=Game-Win64.exe hwnd=0x2004a size=144x96 fmt=28 buffers=2"
    }
    private func writeLaunch(_ lines: [String], at index: Int, command: String = "launch") throws {
        let text = (["FineWine: runner fex-darwin-x64", DarwinFEXLaunchLog.header(for: command)] + lines).joined(separator: "\r\n")
        try Data(text.utf8).write(to: log(index))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index) + 1000)], ofItemAtPath: log(index).path)
    }

    func testChainCreationIsNotAProbeOrAnErrorAndDoesNotLeakIntoDebugEvents() throws {
        let long = dx12.replacingOccurrences(of: "Game-Win64.exe", with: String(repeating: "X", count: 92) + ".exe")
        let invalid = ["dxmt: D3D12CreateDevice", "loader: " + dx11, dx12 + " injected", dx11 + "\n" + dx12,
                       dx12.replacingOccurrences(of: "D3D12", with: "D3D11"), dx11.replacingOccurrences(of: "0020", with: "0000"),
                       dx11.replacingOccurrences(of: "1004e", with: "0"), dx11.replacingOccurrences(of: "128x", with: "0x"),
                       dx12.replacingOccurrences(of: "Game-", with: "../"), long.replacingOccurrences(of: ".exe", with: "Y.exe")]
        for line in invalid { XCTAssertNil(LogDiagnostics.Swapchain(line[...])) }
        let raw = try report([dx11, long] + invalid)
        let events = try String(contentsOf: debug().appendingPathComponent("fex-neptune.log"), encoding: .utf8)
        for text in [raw, events] {
            XCTAssertTrue(text.contains("neptune.swapchain_d3d11"))
            XCTAssertTrue(text.contains("neptune.swapchain_d3d12"))
            for token in [".exe", "0x", "pid=", "injected", "hwnd="] { XCTAssertFalse(text.contains(token)) }
        }
        XCTAssertTrue(raw.contains("event.neptune.swapchain_d3d12=1 first=2 last=2"))
    }

    func testLatestLaunchDoesNotInheritAPIsFromToolsOldRunsOrOtherRuntimes() throws {
        let collector = LogCollector(paths: paths, diagnosticReports: nil)
        try writeLaunch([dx12], at: 1)
        try writeLaunch(["D3D12CreateDevice probe"], at: 2)
        try writeLaunch([dx12], at: 3, command: "tool")
        XCTAssertTrue(collector.recentDiagnostics(for: prefix).swapchains.isEmpty)
        try writeLaunch([dx11, dx11], at: 4, command: "run-file")
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: log(1).path)
        let run = collector.recentDiagnostics(for: prefix)
        XCTAssertEqual(run.swapchains.map(\.api), [.d3d11]); XCTAssertTrue(run.findings.isEmpty)
        prefix.metadata.runtimeID = "wine"
        XCTAssertTrue(collector.recentDiagnostics(for: prefix).swapchains.isEmpty)
    }

    func testReportsSeparateRequestedBackendFromCreationAndIgnoreMetadataDrive() throws {
        var collector = LogCollector(paths: paths, diagnosticReports: root)
        collector.displays = { [] }
        collector.maximumFileSize = 4096
        let lines = (0..<400).map { "padding for clipped message \($0)" }
        try writeLaunch(lines + [dx11, dx12, dx12] + lines, at: 5)
        prefix.metadata.settings.graphicsBackend = .dxvk
        prefix.metadata.settings.useDefaultD3D9 = false
        prefix.metadata.settings.direct3D9Backend = .wined3d
        prefix.metadata.steamAppID = "123"
        for url in [prefix.driveC.appendingPathComponent("users/Guest/AppData/Local/app.log"),
                    prefix.driveC.appendingPathComponent(PrefixSettings.streamlineLogName),
                    paths.logs.appendingPathComponent("steam-tool.log"), root.appendingPathComponent("wine-crash.ips")] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("unrelated".utf8).write(to: url)
        }
        XCTAssertTrue(collector.programLogs(for: prefix).isEmpty)
        XCTAssertEqual(collector.items(for: prefix).map { $0.source.resolvingSymlinksInPath() }, [log(5).resolvingSymlinksInPath()])
        let runtime = WineRuntime(manifest: RuntimeManifest(id: RuntimeStore.fexRunnerID, name: "runner", version: "1", wineVersion: "12"), root: root, kind: .bundled)
        let folder = root.appendingPathComponent("report")
        try collector.write(for: prefix, runtime: runtime, appVersion: "1", to: folder)
        let summary = try String(contentsOf: folder.appendingPathComponent("summary.txt"), encoding: .utf8)
        for report in [summary, collector.issueSummaryMarkdown(for: prefix, runtime: runtime, appVersion: "1")] {
            XCTAssertTrue(report.contains("FEX x64 request: DXMT / Neptune, D3D9: WineD3D"), report)
            XCTAssertTrue(report.contains("launcher.exe: D3D11; Game-Win64.exe: D3D12"), report)
            XCTAssertTrue(report.contains("NTSync (requested)"), report)
            for token in ["Vulkan in use", "vkd3d", "msync", "unrelated"] { XCTAssertFalse(report.contains(token)) }
        }
        prefix.metadata.settings.syncMode = .standard
        prefix.metadata.settings.graphicsBackend = .wined3d
        try writeLaunch(["D3D12 device created"], at: 6)
        let issue = collector.issueSummaryMarkdown(for: prefix, runtime: runtime, appVersion: "1")
        for token in ["FEX x64 request: WineD3D / Mesa", "standard (requested)", "not observed"] { XCTAssertTrue(issue.contains(token), issue) }
    }
}
