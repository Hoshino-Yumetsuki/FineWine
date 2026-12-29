import XCTest
@testable import FineWineCore

final class WineAheadTests: XCTestCase {
    private struct Fixture {
        let sandbox = Sandbox()
        let runner = RecordingRunner()
        var service: PrefixService
        let runtime: WineRuntime

        init(processes: [Int32] = []) {
            service = PrefixService(paths: sandbox.paths, runner: runner)
            service.findProcesses = { _ in processes }
            service.commandsOfProcesses = { _ in [] }
            let source = sandbox.makeRuntime(manifest: RuntimeManifest(id: "fw", name: "FineWine", version: "1", wineVersion: "11.21"))
            runtime = try! service.runtimes.installManaged(from: source)
        }
    }

    /// A prefix with the setting on (it is off by default).
    private func warmPrefix(_ f: Fixture, name: String = "P") throws -> Prefix {
        var prefix = try f.service.createPrefix(name: name, runtime: f.runtime)
        prefix.metadata.settings.startWineAhead = true
        try f.service.prefixes.save(prefix)
        return prefix
    }

    func testTheSettingIsOffByDefaultAndKeptInOlderFiles() throws {
        XCTAssertFalse(PrefixSettings().startWineAhead)
        let decoded = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(decoded.startWineAhead)
        var on = PrefixSettings()
        on.startWineAhead = true
        let again = try JSONDecoder().decode(PrefixSettings.self, from: JSONEncoder().encode(on))
        XCTAssertTrue(again.startWineAhead)
    }

    func testStartsTheServerToStayThenWinesBackgroundProcesses() throws {
        let f = Fixture()
        let prefix = try warmPrefix(f)
        f.runner.ran.removeAll()
        f.runner.started.removeAll()
        XCTAssertTrue(f.service.startWineAhead(in: prefix))
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-p\(LaunchPlanner.warmSeconds)"], ["cmd", "/c", "exit"]])
        XCTAssertEqual(f.runner.ran[0].executable.lastPathComponent, "wineserver")
        XCTAssertEqual(f.runner.ran[0].environment["WINEPREFIX"], prefix.directory.path)
        XCTAssertTrue(f.runner.ran[0].discardsOutput, "the server it leaves behind keeps its standard error")
        // run to its end, so that nothing of it is still starting when Wine is ended for a copy
        let boot = f.runner.ran[1]
        XCTAssertTrue(boot.discardsOutput, "the background processes keep its output open")
        XCTAssertTrue(boot.environment["WINEDLLOVERRIDES"]?.hasSuffix(";mscoree=d;mshtml=d") == true)
        XCTAssertTrue(f.runner.started.isEmpty)
    }

    func testNothingIsStartedWhenWineRunsOrIsNotWanted() throws {
        // something runs in the prefix already
        let busy = Fixture(processes: [77])
        let prefix = try warmPrefix(busy)
        busy.runner.ran.removeAll()
        XCTAssertFalse(busy.service.startWineAhead(in: prefix))
        XCTAssertTrue(busy.runner.ran.isEmpty)

        // a server came first: the background processes are its business
        let f = Fixture()
        var other = try warmPrefix(f, name: "Q")
        f.runner.ran.removeAll()
        f.runner.status = { $0.executable.lastPathComponent == "wineserver" ? 2 : 0 }
        XCTAssertFalse(f.service.startWineAhead(in: other))
        XCTAssertEqual(f.runner.ran.count, 1, "no boot after the server's")

        // the setting is off, or Steam made the prefix
        f.runner.status = { _ in 0 }
        f.runner.ran.removeAll()
        other.metadata.settings.startWineAhead = false
        XCTAssertFalse(f.service.startWineAhead(in: other))
        other.metadata.settings.startWineAhead = true
        other.metadata.steamAppID = "311210"
        XCTAssertFalse(f.service.startWineAhead(in: other))
        XCTAssertTrue(f.runner.ran.isEmpty)
    }

    func testALaunchLeavesWineReadyAfterTheProgram() throws {
        let f = Fixture()
        var prefix = try warmPrefix(f)
        f.sandbox.write("MZ", to: prefix.driveC.appendingPathComponent("Game/Game.exe"))
        prefix = try f.service.addProgram(Program(name: "Game", windowsPath: #"C:\Game\Game.exe"#), to: prefix)
        f.runner.ran.removeAll()
        _ = try f.service.launch(programID: prefix.metadata.programs[0].id, in: prefix)
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-p\(LaunchPlanner.warmSeconds)"]])
        XCTAssertEqual(f.runner.started.last?.plan.arguments, [#"C:\Game\Game.exe"#])

        prefix.metadata.settings.startWineAhead = false
        f.runner.ran.removeAll()
        _ = try f.service.launch(programID: prefix.metadata.programs[0].id, in: prefix)
        XCTAssertTrue(f.runner.ran.isEmpty)
    }

    func testWineStartedAheadIsEndedOnlyWhenNoProgramRuns() throws {
        var f = Fixture(processes: [10, 11])
        let prefix = try f.service.createPrefix(name: "P", runtime: f.runtime)
        f.service.commandsOfProcesses = { _ in [#"C:\windows\system32\services.exe"#, #"C:\windows\system32\plugplay.exe"#] }
        f.runner.ran.removeAll()
        XCTAssertTrue(f.service.endWineStartedAhead(in: prefix))
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-k"]])

        f.service.commandsOfProcesses = { _ in [#"C:\Games\Game.exe"#] }
        f.runner.ran.removeAll()
        XCTAssertFalse(f.service.endWineStartedAhead(in: prefix))
        XCTAssertTrue(f.runner.ran.isEmpty)

        let empty = Fixture()
        XCTAssertTrue(empty.service.endWineStartedAhead(in: prefix))
        XCTAssertTrue(empty.runner.ran.isEmpty)
    }

    func testAProgramWithItsOwnMSyncDoesNotShareTheServerStartedAhead() throws {
        // MSync is the default; a program set to run without it cannot join a server with it
        var f = Fixture(processes: [10])
        f.service.commandsOfProcesses = { _ in [#"C:\windows\system32\services.exe"#] }
        var prefix = try warmPrefix(f)
        XCTAssertEqual(try f.service.planner(for: prefix).environment()["WINEMSYNC"], "1")
        f.sandbox.write("MZ", to: prefix.driveC.appendingPathComponent("Game/Game.exe"))
        var program = Program(name: "Game", windowsPath: #"C:\Game\Game.exe"#)
        program.environment = [EnvironmentVariable(name: "WINEMSYNC", value: "0")]
        prefix = try f.service.addProgram(program, to: prefix)
        f.runner.ran.removeAll()
        _ = try f.service.launch(programID: prefix.metadata.programs[0].id, in: prefix)
        // the warm Wine is ended, and no server is made to stay with the program's settings
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-k"]])
        XCTAssertEqual(f.runner.started.last?.plan.environment["WINEMSYNC"], "0")

        // the same value written another way still shares it
        let planner = try f.service.planner(for: prefix)
        var plan = try planner.plan(for: prefix.metadata.programs[0])
        plan.environment["WINEMSYNC"] = "01"
        XCTAssertTrue(planner.sharesWarmServer(plan))
        plan.environment["WINEMSYNC_QLIMIT"] = "64"
        XCTAssertFalse(planner.sharesWarmServer(plan))
    }

    func testWineIsNotStartedAheadWhileThePrefixIsCopied() throws {
        let f = Fixture()
        let prefix = try warmPrefix(f)
        f.runner.ran.removeAll()
        f.service.wineAheadGate.hold(prefix.id)
        XCTAssertFalse(f.service.startWineAhead(in: prefix))
        XCTAssertTrue(f.runner.ran.isEmpty)
        f.service.wineAheadGate.hold(prefix.id)
        f.service.wineAheadGate.release(prefix.id)
        XCTAssertFalse(f.service.startWineAhead(in: prefix), "held twice, released once")
        f.service.wineAheadGate.release(prefix.id)
        XCTAssertTrue(f.service.startWineAhead(in: prefix))

        // a start under way is finished before a hold is given
        let gate = WineAheadGate()
        let id = UUID()
        let order = LockedBox<[String]>([])
        let entered = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = gate.whileNotHeld(id) {
                entered.signal()
                Thread.sleep(forTimeInterval: 0.2)
                order.set(order.get() + ["start"])
            }
            done.signal()
        }
        entered.wait()
        gate.hold(id)
        order.set(order.get() + ["hold"])
        done.wait()
        XCTAssertEqual(order.get(), ["start", "hold"])
    }

    func testExplicitDriverChannelsKeepTheFirstWineClientForTheLog() throws {
        let f = Fixture()
        var prefix = try warmPrefix(f)
        f.runner.ran.removeAll()
        for channels in ["-all,trace+wdfldr", "+driverinit", "trace+driverinit,+wdfldr,-wdfldr"] {
            prefix.metadata.settings.debugChannels = channels
            XCTAssertFalse(f.service.startWineAhead(in: prefix))
        }
        let command = try Program.command("cmd /c exit", in: prefix)
        let log = CommandLog(file: f.sandbox.root.appendingPathComponent("Orchard.log"), extraChannels: " +pid, trace+wdfldr ")
        XCTAssertTrue(log.requestsDriverTrace)
        try f.service.launch(command, in: prefix, commandLog: log)
        XCTAssertEqual(f.runner.started.last?.logFile, log.file)
        XCTAssertEqual(f.runner.started.last?.plan.environment["WINEDEBUG"], "trace+driverinit,+wdfldr,-wdfldr,+pid,trace+wdfldr")
        XCTAssertTrue(f.runner.ran.isEmpty)
        prefix.metadata.settings.environment = [.init(name: "WINEDEBUG", value: "-all,+wdfldr,trace-wdfldr")]
        XCTAssertTrue(f.service.startWineAhead(in: prefix), "the last explicit WINEDEBUG wins")
        prefix.metadata.settings.environment = []
        for channels in ["-all", "trace+all", "+wdfldr2", "err+wdfldr", "trace+driverinit,-driverinit", "+pid"] {
            prefix.metadata.settings.debugChannels = channels
            XCTAssertTrue(LaunchPlanner.startsWineAhead(in: prefix, runtime: f.runtime), channels)
        }
    }

    func testOneShotDriverTraceNeverEndsAnExistingHost() throws {
        var f = Fixture(processes: [10])
        f.service.commandsOfProcesses = { _ in [#"C:\windows\system32\services.exe"#] }
        let prefix = try warmPrefix(f)
        let cmd = try Program.command("cmd /c exit", in: prefix, environment: [.init(name: "WINEMSYNC", value: "0")])
        let log = CommandLog(file: f.sandbox.root.appendingPathComponent("Orchard.log"), extraChannels: "trace+driverinit")
        f.runner.ran.removeAll()
        try f.service.launch(cmd, in: prefix, commandLog: log)
        XCTAssertTrue(f.runner.ran.isEmpty, "no -p or -k for a diagnostic launch")
        let plan = try XCTUnwrap(f.runner.started.last?.plan)
        XCTAssertTrue(plan.notes.contains { $0.contains("Wine was already running") })
        XCTAssertEqual(plan.environment["WINEMSYNC"], "0")
        XCTAssertEqual(plan.environment["WINEDEBUG"], "-all,trace+driverinit")
        XCTAssertFalse(CommandLog(file: log.file, extraChannels: "+wdfldr, -wdfldr").requestsDriverTrace)
    }

    func testTransientCommandTraceUsesTheEffectiveChannelsAndKeepsALogWithoutALogOption() throws {
        let f = Fixture()
        var prefix = try warmPrefix(f)
        prefix.metadata.settings.debugChannels = "trace+wdfldr"
        prefix.metadata.settings.environment = [.init(name: "WINEDEBUG", value: "err+all")]
        let command = try Program.command("cmd /c exit", in: prefix,
                                          environment: [.init(name: "WINEDEBUG", value: "-all,trace+driverinit")])
        let customLog = CommandLog(file: f.sandbox.root.appendingPathComponent("Custom.log"), extraChannels: " trace-driverinit ")
        XCTAssertFalse(LaunchPlanner.requestsDriverTrace(in: prefix))
        XCTAssertTrue(LaunchPlanner.requestsDriverTrace(in: prefix, for: command))
        XCTAssertFalse(LaunchPlanner.requestsDriverTrace(in: prefix, for: command, commandLog: customLog))

        f.runner.ran.removeAll()
        try f.service.launch(command, in: prefix)
        XCTAssertTrue(f.runner.ran.isEmpty)
        let started = try XCTUnwrap(f.runner.started.last)
        XCTAssertNotNil(started.logFile, "the unsaved command otherwise discards Wine's stderr")
        XCTAssertEqual(started.plan.environment["WINEDEBUG"], "-all,trace+driverinit")

        try f.service.launch(command, in: prefix, commandLog: customLog)
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-p\(LaunchPlanner.warmSeconds)"]])
        XCTAssertEqual(f.runner.started.last?.logFile, customLog.file)
        XCTAssertEqual(f.runner.started.last?.plan.environment["WINEDEBUG"], "-all,trace+driverinit,trace-driverinit")
    }

    func testExistingHostWarningIsWrittenIntoTheCustomLog() async throws {
        let f = Fixture()
        let prefix = try warmPrefix(f)
        var service = PrefixService(paths: f.sandbox.paths, runtimes: f.service.runtimes)
        service.findProcesses = { _ in [10] }
        // The fixture uses a harmless shell stub for wine. Use the production process runner
        // so the test sees the actual log, not just the recording runner's plan notes.
        let cmd = try Program.command("cmd /c exit", in: prefix)
        let log = CommandLog(file: f.sandbox.root.appendingPathComponent("Custom/Trace.log"), extraChannels: "trace+wdfldr")
        let done = expectation(description: "finished launching the stub")
        try service.launch(cmd, in: prefix, commandLog: log, onExit: { _ in done.fulfill() })
        await fulfillment(of: [done], timeout: 2)
        let text = try String(contentsOf: log.file, encoding: .utf8)
        XCTAssertTrue(text.contains("Wine was already running. Driver traces may be missing or in an earlier log."))
    }

    func testPersistentTraceWarnsInToolAndInstallerLogsWithoutReplacingTheHost() throws {
        let f = Fixture(processes: [10])
        var prefix = try warmPrefix(f)
        prefix.metadata.settings.environment = [.init(name: "WINEDEBUG", value: "trace+driverinit")]
        f.runner.ran.removeAll()
        f.runner.started.removeAll()
        let installer = f.sandbox.root.appendingPathComponent("setup.exe")
        try f.service.launch(tool: .winecfg, in: prefix)
        try f.service.launch(executable: installer, in: prefix)
        XCTAssertTrue(f.runner.ran.isEmpty)
        XCTAssertEqual(f.runner.started.map(\.plan.arguments), [["winecfg"], [installer.path]])
        for launch in f.runner.started {
            XCTAssertNotNil(launch.logFile)
            XCTAssertEqual(launch.plan.environment["WINEDEBUG"], "trace+driverinit")
            XCTAssertTrue(launch.plan.notes.contains(PrefixService.driverTraceExistingHostNote))
        }
    }

    @MainActor func testLaunchHoldBlocksWarmupAcrossPromptAndReleasesOnError() async throws {
        let f = Fixture()
        let prefix = try warmPrefix(f)
        f.runner.ran.removeAll()
        do {
            try await f.service.withWineAheadPaused(in: prefix) {
                await Task.yield()
                XCTAssertFalse(f.service.startWineAhead(in: prefix))
                XCTAssertTrue(f.runner.ran.isEmpty)
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("expected simulated log failure")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteNoPermission) }
        XCTAssertTrue(f.service.startWineAhead(in: prefix))
    }

    @MainActor func testCancelledTraceWaitingForWarmupReleasesItsReservation() async throws {
        let f = Fixture()
        let prefix = try warmPrefix(f)
        let gate = f.service.wineAheadGate
        let entered = expectation(description: "warm-up in flight")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = gate.whileNotHeld(prefix.id) {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let launch = Task { @MainActor in
            await f.service.withWineAheadPaused(in: prefix) { XCTFail("a cancelled launch must not start") }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !gate.isHeld(prefix.id), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(gate.isHeld(prefix.id))
        launch.cancel()
        release.signal()
        await launch.value
        XCTAssertFalse(gate.isHeld(prefix.id))
        XCTAssertTrue(f.service.startWineAhead(in: prefix))
    }

    func testDuplicatingEndsIdleWineFirst() throws {
        var f = Fixture(processes: [10])
        f.service.commandsOfProcesses = { _ in [#"C:\windows\system32\services.exe"#] }
        let prefix = try warmPrefix(f)
        f.runner.ran.removeAll()
        let copy = try f.service.duplicatePrefix(prefix, as: "P copy")
        XCTAssertEqual(f.runner.ran.map(\.arguments), [["-k"]])
        XCTAssertEqual(copy.name, "P copy")
    }
}
