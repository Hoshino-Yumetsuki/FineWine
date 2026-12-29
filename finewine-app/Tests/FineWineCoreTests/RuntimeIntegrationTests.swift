import XCTest
@testable import FineWineCore

/// Runs FineWine's prefix operations against a real Wine runtime. Skipped unless
/// `FINEWINE_TEST_RUNTIME` names a runtime folder, so the ordinary test run needs no Wine:
///
///     FINEWINE_TEST_RUNTIME=$PWD/../build/finewine-runtime swift test --filter RuntimeIntegrationTests
///
/// Set `FINEWINE_TEST_HOME` to keep the prefixes it makes (for looking at them afterwards).
final class RuntimeIntegrationTests: XCTestCase {
    private var sandbox: Sandbox?

    private func makeService() throws -> (PrefixService, WineRuntime) {
        let env = ProcessInfo.processInfo.environment
        guard let runtimePath = env["FINEWINE_TEST_RUNTIME"], !runtimePath.isEmpty else {
            throw XCTSkip("set FINEWINE_TEST_RUNTIME to a Wine runtime folder to run this")
        }
        let paths: FineWinePaths
        if let home = env["FINEWINE_TEST_HOME"], home.hasPrefix("/") {
            // Keep each test separately. Never clear a caller-supplied directory.
            let root = URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("finewine-test-\(UUID().uuidString)", isDirectory: true)
            paths = FineWinePaths(root: root.appendingPathComponent("Support"), shortcuts: root.appendingPathComponent("Shortcuts"))
        } else {
            let sandbox = Sandbox()
            self.sandbox = sandbox
            paths = sandbox.paths
        }
        let service = PrefixService(paths: paths)
        let runtime = try service.runtimes.addExternal(URL(fileURLWithPath: runtimePath, isDirectory: true))
        return (service, runtime)
    }

    override func tearDown() {
        sandbox = nil
        super.tearDown()
    }

    func testRunCommandInSelectedPrefixWithLog() throws {
        let (service, runtime) = try makeService()
        let prefix = try service.createPrefix(name: "Command", runtime: runtime)
        defer { try? service.stopAll(in: prefix) }
        let file = service.paths.logs.appendingPathComponent("Command output.log")
        let command = try Program.command(#"cmd /c echo %FINEWINE_TEST_VALUE% & echo %FINEWINE_TEST_VALUE% > C:\result.txt & exit 7"#, in: prefix,
                                          environment: [.init(name: "FINEWINE_TEST_VALUE", value: "one run only")])
        let ended = expectation(description: "cmd exits")
        try service.launch(command, in: prefix, commandLog: CommandLog(file: file, extraChannels: "+pid,+console"), onExit: { status in
            XCTAssertEqual(status, 7)
            ended.fulfill()
        })
        wait(for: [ended], timeout: 25)
        let result = try String(contentsOf: prefix.driveC.appendingPathComponent("result.txt"), encoding: .utf8)
        XCTAssertEqual(result.trimmingCharacters(in: .whitespacesAndNewlines), "one run only")
        XCTAssertTrue(try String(decoding: Data(contentsOf: file), as: UTF8.self).contains("one run only"))
        XCTAssertEqual(service.prefixes.prefix(id: prefix.id)?.metadata.programs, [])
    }

    func testFirstCommandCapturesDriverHostInItsOwnLog() throws {
        let (service, runtime) = try makeService()
        var prefix = try service.createPrefix(name: "Driver trace", runtime: runtime)
        defer { try? service.stopAll(in: prefix) }
        try service.stopAll(in: prefix)
        prefix.metadata.settings.startWineAhead = true
        let program = try Program.command(#"cmd /c echo traced & echo traced > C:\trace-result.txt"#, in: prefix)
        let file = service.logFile(for: prefix, name: "Driver trace")
        // start /wait gives cmd a separate console. Trace it as well as the service host.
        let log = CommandLog(file: file, extraChannels: "+timestamp,+pid,trace+wdfldr,trace+driverinit,+console")
        let ended = expectation(description: "diagnostic command exits")
        try service.launch(program, in: prefix, commandLog: log, onExit: { status in
            XCTAssertEqual(status, 0)
            ended.fulfill()
        })
        wait(for: [ended], timeout: 25)
        let text = try String(decoding: Data(contentsOf: file), as: UTF8.self)
        let result = try String(contentsOf: prefix.driveC.appendingPathComponent("trace-result.txt"), encoding: .utf8)
        XCTAssertEqual(result.trimmingCharacters(in: .whitespacesAndNewlines), "traced")
        XCTAssertTrue(text.contains("traced"))
        XCTAssertTrue(text.contains(":trace:driverinit:init_driver Service L\"MountMgr\": calling DriverEntry."))
        XCTAssertTrue(text.contains(":trace:driverinit:init_driver Service L\"MountMgr\": DriverEntry returned status 0."))
        XCTAssertFalse(text.contains("Wine was already running"))
    }

    /// Only the private ARM64 pair built from tests/runtime/driver-wdf-ddi*.c.
    /// Neither the system KMDF mapping nor an installed prefix is involved.
    func testDriverLookupFailureAndRecoveryReachTheCollectedLog() throws {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_DRIVER_DIR"], path.hasPrefix("/") else {
            throw XCTSkip("set FINEWINE_TEST_DRIVER_DIR to the self-built OrchardDdi pair")
        }
        let (service, runtime) = try makeService()
        var prefix = try service.createPrefix(name: "Orchard", runtime: runtime)
        defer { try? service.stopAll(in: prefix) }
        prefix.metadata.settings.startWineAhead = true
        let planner = try service.planner(for: prefix)
        let key = #"HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\OrchardDdi\Versions"#
        func setup(_ arguments: [String]) throws {
            var plan = try planner.plan(for: WineTool.cmd)
            plan.arguments = arguments
            plan.discardsOutput = true // The SCM may outlive this command.
            XCTAssertEqual(try service.runner.run(plan).status, 0, arguments.joined(separator: " "))
        }
        func cold() throws {
            try service.stopAll(in: prefix)
            var plan = try planner.killPlan()
            plan.arguments = ["-w"]
            XCTAssertEqual(try service.runner.run(plan).status, 0)
            XCTAssertTrue(service.findProcesses(prefix.directory).isEmpty)
        }
        func launch(_ name: String, expected: Int32) throws -> URL {
            let file = service.logFile(for: prefix, name: name)
            let command = try Program.command("sc.exe start OrchardDdiClient", in: prefix)
            let log = CommandLog(file: file, extraChannels: "+timestamp,+pid,trace+wdfldr,trace+driverinit")
            let ended = expectation(description: name)
            try service.launch(command, in: prefix, commandLog: log, onExit: { status in
                XCTAssertEqual(status, expected)
                ended.fulfill()
            })
            wait(for: [ended], timeout: 45)
            return file
        }
        for name in ["OrchardDdiClient", "OrchardDdiProvider"] {
            let source = URL(fileURLWithPath: path).appendingPathComponent(name + ".sys")
            let target = prefix.driveC.appendingPathComponent("windows/system32/drivers/\(name).sys")
            try FileManager.default.copyItem(at: source, to: target)
            try setup(["sc", "create", name, "type=", "kernel", "start=", "demand", "group=", "OrchardDdi",
                       "binPath=", #"C:\windows\system32\drivers\"# + name + ".sys"])
        }
        // An existing key without Service gives NAME_NOT_FOUND, not PATH_NOT_FOUND.
        try setup(["reg", "add", key, "/f"])
        try cold()
        let failure = try launch("Unmapped", expected: 2)
        let failed = try String(contentsOf: failure, encoding: .utf8)
        XCTAssertFalse(failed.contains(PrefixService.driverTraceExistingHostNote))
        XCTAssertTrue(failed.contains(#"Component L"OrchardDdi", target 1.25.0, minimum minor 25, 453 functions."#))
        XCTAssertTrue(failed.contains("Service lookup failed, status 0xc0000034."))
        XCTAssertTrue(failed.contains(#"Service L"OrchardDdiClient": DriverEntry returned status 0xc0000034."#))
        XCTAssertFalse(failed.contains("Provider bind status"))

        try setup(["reg", "add", key, "/v", "Service", "/t", "REG_SZ", "/d", "OrchardDdiProvider", "/f"])
        try cold()
        let success = try launch("Mapped", expected: 0)
        let recovered = try String(contentsOf: success, encoding: .utf8)
        XCTAssertTrue(recovered.contains("Provider bind status 0."))
        XCTAssertTrue(recovered.contains("Client unbind status 0."))
        XCTAssertTrue(recovered.contains(#"Service L"OrchardDdiClient": DriverEntry returned status 0."#))
        try cold()
        XCTAssertTrue(service.startWineAhead(in: prefix))
        let before = Set(service.findProcesses(prefix.directory))
        XCTAssertFalse(before.isEmpty)
        let warm = try launch("Existing host", expected: 0)
        let note = try String(contentsOf: warm, encoding: .utf8)
        XCTAssertTrue(note.contains(PrefixService.driverTraceExistingHostNote))
        XCTAssertFalse(note.contains("OrchardDdiClient\": calling DriverEntry"))
        XCTAssertFalse(before.isDisjoint(with: service.findProcesses(prefix.directory)))

        var collector = LogCollector(paths: service.paths, diagnosticReports: nil)
        collector.unifiedLog = false
        collector.displays = { [] }
        let folder = service.paths.root.appendingPathComponent("Driver collection")
        let files = try collector.write(for: prefix, runtime: runtime, appVersion: "test", to: folder)
        // These short logs fit without clipping. Check the actual records, including
        // the SCM's separate PID, rather than just the collector's list of files.
        func observations(_ file: URL) throws -> [Substring] {
            try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).filter {
                $0.contains(":trace:driverinit:") || $0.contains(":trace:wdfldr:") ||
                    $0 == PrefixService.driverTraceExistingHostNote
            }
        }
        for file in [failure, success, warm] {
            let relative = "finewine/" + file.lastPathComponent
            XCTAssertTrue(files.contains(relative))
            XCTAssertEqual(try observations(folder.appendingPathComponent(relative)), try observations(file), relative)
        }
        XCTAssertTrue(failed.split(whereSeparator: \.isNewline).contains {
            $0.contains(#"svcctl_SetServiceStatus Service L"OrchardDdiClient": reported STOPPED, host "#) &&
                $0.hasSuffix(", Win32 2, specific 0.")
        })
        // A directly loaded provider can be running without an SCM host association.
        XCTAssertTrue(recovered.contains(#"Service L"OrchardDdiProvider": reported RUNNING, host 0000, Win32 0, specific 0."#))
        XCTAssertTrue(recovered.split(whereSeparator: \.isNewline).contains {
            $0.contains(#"svcctl_SetServiceStatus Service L"OrchardDdiClient": reported RUNNING, host "#) &&
                !$0.contains("host 0000,") && $0.hasSuffix(", Win32 0, specific 0.")
        })
        let summary = try String(contentsOf: folder.appendingPathComponent("summary.txt"), encoding: .utf8)
        for message in ["WDF service lookup returned 0xc0000034", "DriverEntry (OrchardDdiClient) returned 0xc0000034"] {
            XCTAssertTrue(summary.contains(message))
            let findings = collector.recentDiagnosticFindings(for: prefix).filter { $0.summary == message }
            XCTAssertEqual(findings.map(\.source), ["finewine/" + failure.lastPathComponent])
        }
    }

    func testCreateConfigureAndRestyleAPrefix() throws {
        let (service, runtime) = try makeService()
        let dark = MacAppearance(isDark: true, accentRed: 255, accentGreen: 45, accentBlue: 85)
        let light = MacAppearance(isDark: false, accentRed: 0, accentGreen: 122, accentBlue: 255)

        // Create: Wine sets the prefix up and the settings land in its registry.
        var prefix = try service.createPrefix(name: "Integration", runtime: runtime, appearance: dark)
        defer { try? service.stopAll(in: prefix) }
        XCTAssertTrue(prefix.isInitialized, "wineboot should have written the registry files")
        XCTAssertEqual(prefix.metadata.appliedAppearance, dark)

        // Wine writes its registry files when the server shuts down.
        try service.stopAll(in: prefix)
        var snapshot = PrefixRegistrySnapshot.read(prefix: prefix.directory)
        XCTAssertEqual(snapshot.windowsVersion, "win11")
        XCTAssertEqual(snapshot.windowsBuild, "26100")
        XCTAssertEqual(snapshot.dpi, 192, "automatic scaling on a Retina display")
        XCTAssertEqual(snapshot.retinaMode, true, "high-resolution mode is the default")
        var user = try WineRegistryReader(contentsOf: prefix.directory.appendingPathComponent("user.reg"))
        XCTAssertEqual(user.string(key: #"Control Panel\Colors"#, name: "Hilight"), "255 45 85")
        XCTAssertEqual(user.string(key: #"Control Panel\Colors"#, name: "Window"), "30 30 30")
        XCTAssertEqual(user.string(key: #"Software\Microsoft\Windows\CurrentVersion\ThemeManager"#, name: "ThemeActive"), "0")

        // Change settings, switch to MSync, and restyle for light mode.
        prefix.metadata.settings.automaticDPI = false
        prefix.metadata.settings.dpi = 144
        prefix.metadata.settings.syncMode = .msync
        prefix.metadata.settings.dllOverrides = [DLLOverride(name: "dinput8", order: .nativeThenBuiltin)]
        XCTAssertTrue(service.needsAppearanceRefresh(prefix, current: light))
        prefix = try service.applySettings(to: prefix, appearance: light)
        XCTAssertEqual(try service.planner(for: prefix).environment()["WINEMSYNC"], "1")

        try service.stopAll(in: prefix)
        snapshot = PrefixRegistrySnapshot.read(prefix: prefix.directory)
        XCTAssertEqual(snapshot.dpi, 144)
        XCTAssertEqual(snapshot.dllOverrides["dinput8"], "native,builtin")
        user = try WineRegistryReader(contentsOf: prefix.directory.appendingPathComponent("user.reg"))
        XCTAssertEqual(user.string(key: #"Control Panel\Colors"#, name: "Hilight"), "0 122 255")
        XCTAssertEqual(user.string(key: #"Control Panel\Colors"#, name: "Window"), "255 255 255")
        XCTAssertEqual(user.string(key: #"Software\Microsoft\Windows\CurrentVersion\ThemeManager"#, name: "ThemeActive"), "1")

        // A prefix with nothing changed gets high-resolution mode and the display's DPI.
        let plain = try service.createPrefix(name: "Defaults", runtime: runtime, appearance: light)
        try service.stopAll(in: plain)
        let defaults = PrefixRegistrySnapshot.read(prefix: plain.directory)
        XCTAssertEqual(defaults.retinaMode, true)
        XCTAssertEqual(defaults.dpi, 192)

        // A Windows program runs to completion and its output comes back.
        var plan = try service.planner(for: prefix).plan(for: WineTool.cmd)
        plan.arguments = ["cmd", "/c", "echo", "finewine-ok"]
        let result = try service.runner.run(plan)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("finewine-ok"), result.output)
    }
}
