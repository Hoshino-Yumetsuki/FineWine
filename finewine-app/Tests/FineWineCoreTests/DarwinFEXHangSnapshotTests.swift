// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXHangSnapshotTests: XCTestCase {
    private typealias Capture = DarwinFEXHangSnapshot
    private let box = Sandbox()
    private let engine = "/test/runtime/bin/fexdarwin-run"
    private let session = Capture.Session(runner: 200, launch: UUID())
    private let date = Date()
    private var folder: URL { box.paths.logs.appendingPathComponent("Example/Hang snapshots", isDirectory: true) }
    private var input: Prefix {
        var metadata = PrefixMetadata(name: "PRIVATE", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = "x64"
        return Prefix(metadata: metadata, directory: box.paths.prefixes.appendingPathComponent("Example"))
    }

    private func task(_ pid: Int32, _ parent: Int32, group: Int32 = 210, birth: UInt64 = 1, rss: UInt64 = 10) -> Capture.Activity {
        let identity = Capture.ProcessIdentity(pid: pid, parent: parent, group: group, birthSeconds: birth, birthMicros: 1)
        return Capture.Activity(process: identity, rss: rss, user: 30, system: 40, threads: 5, running: 1, switches: 77)
    }

    private func fixture() -> Capture {
        let tasks = [task(200, getpid(), group: 200), task(210, 200), task(220, 210),
                     task(221, 210, rss: 500), task(222, 210, group: 999, rss: 500),
                     task(223, 220, rss: 100), task(224, 223, rss: 25), task(225, 777, rss: 501)]
        return Capture(enginePath: engine, activity: { pid in tasks.first { $0.process.pid == pid } },
                       executable: { [engine] in $0 == 221 ? "/other/fexdarwin-run" : engine },
                       children: { [200: [210], 210: [220, 221, 222, 225], 220: [223], 223: [224]][$0] ?? [] },
                       pause: {})
    }

    private func sample(_ pid: Int32, _ seconds: Int, _ url: URL) {
        XCTAssertEqual(pid, 223)
        XCTAssertEqual(seconds, HangSnapshot.macSampleSeconds)
        box.write("""
        Analysis of sampling fexdarwin-run (pid \(pid)) every 1 millisecond
        Path: /Users/PRIVATE/Game
        Call graph:
            51 Thread_456   DispatchQueue_2: PRIVATE
              51 start  (in dyld) + 558  [0x134567890]
                51 ???  (in fexdarwin-run)  load address 0x012345
                  51 nanosleep  (in libsystem_c.dylib) + 11 [0x987654321]
        Binary Images:
            51 PRIVATE  (in dyld) + 678 [0x444]
        """, to: url)
    }

    func testNativeActivityAndCleanGraphAreCollectedWithoutPrimingGuestOrWritingThePrefix() throws {
        var pauses = 0, checks = 0, pending = fixture()
        pending.pause = { pauses += 1 }
        let files = try pending.capture(in: folder, at: date, session: { checks += 1; return session }, sample: sample)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(pauses, HangSnapshot.samples - 1)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(LogCollector(paths: box.paths, userName: "PRIVATE", diagnosticReports: nil)
            .hangSnapshots(for: input).map(\.lastPathComponent)), Set(files.map(\.lastPathComponent)))
        let summary = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertEqual(summary.split(separator: "\n").filter { $0.hasSuffix(" 100 5 1 30 40 77") }.count, HangSnapshot.samples)
        let graph = try String(contentsOf: files[1], encoding: .utf8)
        XCTAssertTrue(graph.contains("51 start  (in dyld) + 558"))
        XCTAssertTrue(graph.contains("nanosleep"))
        for bad in ["PRIVATE", "0x", "Thread_", "/Users", "Path:"] { XCTAssertFalse((summary + graph).contains(bad)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: input.directory.path))
        XCTAssertThrowsError(try pending.capture(in: folder, at: date, session: { session }, sample: sample))
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), summary)
    }

    func testMissingOrForeignHostSampleLeavesOnlyTheNativeActivityReport() throws {
        let files = try fixture().capture(in: folder, at: date, session: { session }) { _, _, url in
            self.box.write("Analysis of sampling other (pid 123) every 1 millisecond\nCall graph:\n    42 test  (in dyld)", to: url)
        }
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(try String(contentsOf: files[0], encoding: .utf8).contains("macOS call graph unavailable"))
    }

    func testOnlyTrackedCurrentChildAndOneBackendGroupWithAnExactEnginePathAreEligible() throws {
        var c = fixture()
        XCTAssertEqual(try c.select(runner: 200).engine.pid, 223)
        for pid: Int32 in [-1, 0, 1, 210, 220, 225] { XCTAssertThrowsError(try c.select(runner: pid)) }
        c.executable = { _ in "/different/runtime/bin/fexdarwin-run" }
        XCTAssertThrowsError(try c.select(runner: 200))
        c = fixture()
        let previous = c.activity
        c.children = { $0 == 200 ? [210, 230] : [220] }
        c.activity = { $0 == 230 ? self.task(230, 200, group: 230) : previous($0) }
        XCTAssertThrowsError(try c.select(runner: 200))
    }

    func testExitRestartReusedProcessAndReplacedDirectoryNeverPublish() throws {
        var c = fixture(), reused = false
        let read = c.activity
        c.pause = { reused = true }
        c.activity = { reused && $0 == 223 ? self.task(223, 220, birth: 2) : read($0) }
        XCTAssertThrowsError(try c.capture(in: folder, at: date, session: { session }, sample: { _, _, _ in XCTFail() }))
        for replaceAt in [2, 3] {
            var checks = 0
            XCTAssertThrowsError(try fixture().capture(in: folder, at: date, session: {
                checks += 1
                return checks == replaceAt ? Capture.Session(runner: 200, launch: UUID()) : session
            }, sample: sample))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let fm = FileManager.default
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder, withDestinationURL: box.root)
        XCTAssertThrowsError(try fixture().capture(in: folder, at: date, session: { session }, sample: sample))
        XCTAssertFalse(fm.fileExists(atPath: box.root.appendingPathComponent(HangSnapshot.fileNames(at: date).report).path))
    }

    func testRunningReplyMustReferToOneCurrentUUIDAndAFineWineStartedSupervisor() throws {
        let prefix = input, directory = prefix.directory
        let tool = box.root.appendingPathComponent("runner")
        box.write("#!/bin/sh\n[ \"$1\" = running ] && /bin/cat reply\n", to: tool)
        XCTAssertEqual(chmod(tool.path, 0o700), 0)
        let metadata = directory.appendingPathComponent(PrefixStore.metadataName)
        box.write(try JSONEncoder().encode(prefix.metadata), to: metadata)
        let client = RunnerClient(executable: tool, runtimeID: RuntimeStore.fexRunnerID)
        let running = RunnerProcesses.shared
        func lookup() throws -> Capture.Session { try Capture.session(prefix: prefix, client: client) }
        func reply(_ ids: [String]) throws {
            let rows = ids.map { ["name": "PRIVATE", "launch": $0, "pid": 333] as [String: Any] }
            box.write(try JSONSerialization.data(withJSONObject: ["running": rows]), to: directory.appendingPathComponent("reply"))
        }
        let key = session.launch.uuidString.lowercased()
        try reply([key]); XCTAssertThrowsError(try lookup())
        running.add(200, name: "PRIVATE", prefix: directory)
        defer { for pid: Int32 in [200, 201] { running.remove(pid, prefix: directory) } }
        XCTAssertEqual(try lookup(), session)
        for ids in [[], [key, key], ["not-a-uuid"], ["00000000-0000-0000-0000-000000000001"]] {
            try reply(ids); XCTAssertThrowsError(try lookup())
        }
        try reply([key]); running.add(201, name: "second", prefix: directory); XCTAssertThrowsError(try lookup())
        running.remove(201, prefix: directory)
        box.write(try JSONEncoder().encode(input.metadata), to: metadata)
        XCTAssertThrowsError(try lookup())
    }
}

extension DarwinFEXHangSnapshotTests {
    /// Isolate even the runner's HOME. Use the packaged engine itself, not a
    /// matching basename from another launch. No games or user prefixes involved.
    func testPackagedGuestHostSampleAndPerLayerLogs() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FINEWINE_RUN_FEX_DIAGNOSTICS_TESTS"] == "1", let source = env["FINEWINE_TEST_FEX_X64"] else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_DIAGNOSTICS_TESTS=1 and FINEWINE_TEST_FEX_X64 for the packaged guest test")
        }
        #if arch(arm64)
        let fm = FileManager.default
        let base = URL(fileURLWithPath: source).standardizedFileURL
        let root = base.lastPathComponent == RuntimeStore.manifestName ? base.deletingLastPathComponent() : base
        let info = try XCTUnwrap(RuntimeStore.readManifest(in: root))
        guard info.id == RuntimeStore.fexRunnerID, info.isRunner, info.runnerProtocol == 1,
              info.runner == "runner.py", info.formatVersion == 3 else { return XCTFail("Expected the FEX Darwin runner") }
        let runner = box.root.appendingPathComponent("test-runner")
        let home = box.root.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home.appendingPathComponent("tmp"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(at: box.root.appendingPathComponent("guest"), withDestinationURL: root)
        box.write(#"""
        #!/bin/sh
        set -eu
        export HOME="${0%/*}/home" TMPDIR="${0%/*}/home/tmp"
        exec "${0%/*}/guest/runner.py" "$@"
        """#, to: runner)
        XCTAssertEqual(chmod(runner.path, 0o700), 0)
        let client = RunnerClient(executable: runner, runtimeID: RuntimeStore.fexRunnerID)
        guard try client.hello().isDarwinFEX else { return XCTFail("Unknown runner") }
        var prefix = input
        prefix.metadata.settings.debugLogging = true
        // Use the automatic debug preset; do not force a channel for the test.
        box.write(try JSONEncoder().encode(prefix.metadata), to: prefix.directory.appendingPathComponent(PrefixStore.metadataName))
        let cmd = RunnerClient.LaunchItem.path(#"C:\windows\system32\cmd.exe"#)
        func arguments(_ command: [String], _ result: URL) -> [String] {
            RunnerClient.launchArguments(prefix: prefix.directory, target: "x64", program: cmd,
                                         arguments: ["/d", "/c"] + command, result: result)
        }
        let boot = box.root.appendingPathComponent("boot.result.json")
        let output = try client.query(arguments(["exit", "0"], boot), in: prefix.directory, timeout: 120)
        guard output.status == 0, RunnerResult.read(from: boot)?.exitCode == 0 else { return XCTFail("Isolated boot failed") }
        let state = home.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin/\(prefix.id.uuidString.lowercased())")
        let drive = state.appendingPathComponent("home/prefix/drive_c")
        guard try Data(contentsOf: state.appendingPathComponent("runner.owner")) == Data(prefix.directory.path.utf8)
        else { return XCTFail("Unexpected disposable guest owner") }
        _ = try DarwinFEXLocalDirectory(drive)
        let probe = box.root.appendingPathComponent("wait.c")
        box.write(#"""
        #include <windows.h>
        int main(void) {
            HANDLE f = CreateFileW(L"C:\\ready", GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
            if (f == INVALID_HANDLE_VALUE) return 1;
            CloseHandle(f);
            for (int n = 0; n < 900; ++n) {
                if (GetFileAttributesW(L"C:\\done") != INVALID_FILE_ATTRIBUTES) return 0;
                Sleep(50);
            }
            return 2;
        }
        """#, to: probe)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compiler.arguments = ["x86_64-w64-mingw32-gcc", "-s", probe.path, "-o", drive.appendingPathComponent("Probe.exe").path]
        try compiler.run(); compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { return XCTFail("Failed to compile AMD64 test") }
        let log = folder.deletingLastPathComponent().appendingPathComponent("2027-01-01 01.02.03 Probe.log")
        let result = box.root.appendingPathComponent("run.result.json")
        let audit = try XCTUnwrap(DarwinFEXLaunchLog(prefix: prefix, log: log, logsRoot: box.paths.logs))
        let ended = LockedBox<Int32?>(nil)
        let pid = try client.start(arguments([#"C:\Probe.exe"#], result), in: prefix.directory, log: log, notes: audit.notes,
                                   result: result, onLine: { audit.record($0) }, onExit: { audit.finish($0); ended.set($0.status) })
        RunnerProcesses.shared.add(pid, name: "fixture", prefix: prefix.directory)
        func wait(_ seconds: TimeInterval, _ predicate: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if predicate() { return true }; Thread.sleep(forTimeInterval: 0.1) }
            return predicate()
        }
        defer {
            if ended.get() == nil {
                _ = try? client.stop(prefix: prefix.directory, target: "x64", force: true)
                _ = wait(15) { ended.get() != nil }
            }
            RunnerProcesses.shared.remove(pid, prefix: prefix.directory)
        }
        guard wait(45, { fm.fileExists(atPath: drive.appendingPathComponent("ready").path) || ended.get() != nil }),
              ended.get() == nil else { return XCTFail("AMD64 fixture failed to signal readiness") }
        let capture = Capture(enginePath: try DarwinFEXLocalDirectory.path(root.appendingPathComponent("bin/fexdarwin-run")))
        let files = try capture.capture(in: folder, at: Date(), session: {
            try Capture.session(prefix: prefix, client: client)
        }, sample: { HangSnapshotSystem.sample($0, seconds: $1, into: $2) })
        XCTAssertEqual(files.count, 2, "Expected both native activity and a validated macOS stack sample")
        XCTAssertNil(ended.get(), "Capturing should not terminate a running program")
        let collector = LogCollector(paths: box.paths, userName: "fixture", diagnosticReports: nil)
        let live = Set(collector.debugFolderItems(for: prefix).map { $0.source.lastPathComponent })
        XCTAssertTrue(live.contains("fex-wine.log"), "Missing live Wine events: \(live)")
        XCTAssertFalse(live.contains("fex-session.log"))
        try Data("done".utf8).write(to: drive.appendingPathComponent("done"))
        XCTAssertTrue(wait(30) { ended.get() != nil })
        XCTAssertEqual(ended.get(), 0)
        XCTAssertEqual(RunnerResult.read(from: result)?.exitCode, 0)
        XCTAssertTrue(collector.debugFolderItems(for: prefix).contains { $0.source.lastPathComponent == "fex-session.log" })
        XCTAssertThrowsError(try Capture.session(prefix: prefix, client: client))
        print("FEX diagnostics: \(files.count) snapshot files, active layers=\(live.sorted()), probe exited after capture")
        #else
        throw XCTSkip("The packaged FEX Darwin runner requires native arm64")
        #endif
    }
}
