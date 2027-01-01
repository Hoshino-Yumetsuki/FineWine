import FineWineCore
import XCTest
@testable import FineWine

/// Exercise the sheet's eligibility and submission without presenting a panel or writing a log.
final class RunCommandLogTests: XCTestCase {
    private let chosen = URL(fileURLWithPath: "/example/Chosen File.log")
    private let fallback = URL(fileURLWithPath: "/example/Default.log")

    private func prefix(runtime: String = RuntimeStore.fexRunnerID, target: String? = "x64") -> Prefix {
        var metadata = PrefixMetadata(name: "Example", runtimeID: runtime)
        metadata.runnerTarget = target
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/\(metadata.id)"))
    }

    private func mode(_ features: [String]) -> RunnerSettings {
        RunnerSettings(fexHello: RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features))
    }

    func testLaunchPolicyLogsGuestAndHostEXEsWithTheChosenFileAndChannels() throws {
        let x64 = prefix()
        let runner = mode(["fex.darwin.v1", "fex.launch-policy.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        for command in [#""C:\Program Files\Game.EXE" --open data.msi"#, #""/example/Local File.exe" --foo"#] {
            let program = try Program.command(command, in: x64, onRunner: true)
            XCTAssertTrue(runner.allowsCommandLog(for: program, in: x64.metadata, onRunner: true))
            target.logging = false
            XCTAssertNil(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
            target.logging = true
            target.logFile = chosen
            target.channels = "+tid, +seh"
            let log = try XCTUnwrap(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback))
            XCTAssertEqual(log.file, chosen)
            XCTAssertEqual(log.extraChannels, "+tid, +seh")
            XCTAssertTrue(program.environment.isEmpty)
        }
    }

    func testMSIAndNonEXECommandsNeverReceiveAnEnabledEXELog() throws {
        let x64 = prefix()
        let runner = mode(["fex.darwin.v1", "fex.display.v1", "fex.launch-policy.v1", "fex.msi.v1"])
        var target = RunCommandTarget(prefixID: x64.id)
        target.logging = true
        target.channels = "+file"
        target.logFile = chosen
        for command in [#""/example/Installer File.MSI" /quiet"#, #"C:\App.msi"#, #"C:\file.txt Game.exe"#,
                        #"Z:\invalid.exe"#, "relative.exe", "https://example.invalid/app.exe", "/example/file.zip"] {
            let program = try Program.command(command, in: x64, onRunner: true)
            XCTAssertFalse(runner.allowsCommandLog(for: program, in: x64.metadata, onRunner: true), command)
            XCTAssertNil(target.commandLog(for: program, in: x64, runner: runner, onRunner: true, defaultFile: fallback), command)
        }
        XCTAssertFalse(runner.allowsCommandLog(for: nil, in: x64.metadata, onRunner: true))
        var probe = try Program.command(#"C:\Probe.exe"#, in: x64, onRunner: true)
        probe.runnerKey = "d3d11"
        XCTAssertFalse(runner.allowsCommandLog(for: probe, in: x64.metadata, onRunner: true))
    }

    func testOldUnconfirmedAndOtherRunnersStayOffAndLocalWineKeepsShellLogging() throws {
        let x64 = prefix()
        let exe = try Program.command(#"C:\Game.exe"#, in: x64, onRunner: true)
        for runner in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([.shaderOverlay]),
                       mode(["fex.darwin.v1", "fex.launch-policy.v10"]), mode(["fex.launch-policy.v1"])] {
            XCTAssertFalse(runner.allowsCommandLog(for: exe, in: x64.metadata, onRunner: true))
        }
        let fex = mode(["fex.darwin.v1", "fex.launch-policy.v1"])
        XCTAssertFalse(fex.allowsCommandLog(for: exe, in: prefix(target: "wrong").metadata, onRunner: true))
        let vm = prefix(runtime: "vm", target: "Windows")
        XCTAssertFalse(RunnerSettings.standard.allowsCommandLog(for: exe, in: vm.metadata, onRunner: true))
        let wine = prefix(runtime: "wine", target: nil)
        XCTAssertTrue(RunnerSettings.standard.allowsCommandLog(for: nil, in: wine.metadata, onRunner: false))
        var target = RunCommandTarget(prefixID: wine.id)
        target.logging = true
        target.channels = "+pid"
        for command in ["notepad", #"C:\Installer.msi"#, #"C:\Notes.txt"#] {
            let program = try Program.command(command, in: wine)
            let log = try XCTUnwrap(target.commandLog(for: program, in: wine, runner: .standard, onRunner: false, defaultFile: fallback))
            XCTAssertEqual(log.file, fallback)
            XCTAssertEqual(log.extraChannels, "+pid")
        }
    }

    func testSwitchingPrefixDiscardsOptInFileAndChannelsEvenWhenSwitchingBack() throws {
        let a = prefix(), b = prefix(), wine = prefix(runtime: "wine", target: nil)
        let runner = mode(["fex.darwin.v1", "fex.launch-policy.v1"])
        let exe = try Program.command(#"C:\Game.exe"#, in: a, onRunner: true)
        var target = RunCommandTarget(prefixID: a.id)
        for next in [b, wine, a] {
            target.logging = true
            target.logFile = chosen
            target.channels = "+loaddll"
            XCTAssertNil(target.commandLog(for: exe, in: next, runner: runner, onRunner: true, defaultFile: fallback))
            target.select(next.id)
            XCTAssertFalse(target.logging)
            XCTAssertNil(target.logFile)
            XCTAssertEqual(target.channels, "")
        }
        target.logging = true
        let log = try XCTUnwrap(target.commandLog(for: exe, in: a, runner: runner, onRunner: true, defaultFile: fallback))
        XCTAssertEqual(log.file, fallback)
        XCTAssertEqual(log.extraChannels, "")
    }
}
