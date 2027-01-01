// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXCommandTests: XCTestCase {
    private func command(_ path: String = #"C:\windows\system32\cmd.exe"#,
                         environment: [EnvironmentVariable] = []) -> Program {
        var program = Program(name: "Command", windowsPath: path, environment: environment)
        program.isCommand = true
        return program
    }

    private func log(_ extra: String) -> CommandLog {
        CommandLog(file: URL(fileURLWithPath: "/unused/private-command.log"), extraChannels: extra)
    }

    private func defaults() -> PrefixSettings {
        var settings = PrefixSettings()
        settings.matchAudioDevicePeriod = false
        settings.useGlobalPipelineArchiveLimit = false
        return settings
    }

    // Mirror runner.py's launch_context: only the basename, isCommand and name/value
    // pairs go to the real FineWineRunnerPlan decoder. No file or subprocess needed.
    private func plan(_ program: Program, _ settings: PrefixSettings,
                      _ rows: [EnvironmentVariable]) throws -> [String: Any] {
        let launch: [String: Any] = ["executable": WindowsPath.lastComponent(program.windowsPath),
                                     "isCommand": program.isCommand,
                                     "environment": rows.map { ["name": $0.name, "value": $0.value] }]
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let input = try JSONSerialization.data(withJSONObject: ["settings": saved, "launch": launch])
        let policy = try DarwinFEXLaunchPolicy(input: input, displayScale: 1)
        let output = try JSONEncoder().encode(policy)
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("private-command.log"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
    }

    func testDefaultsAndOrderedCommandLogChannelsReachRunnerPlan() throws {
        let program = command()
        for (logging, field, base) in [(false, "-all", "-all"), (false, "", "-all"),
                                       (true, "", PrefixSettings.debugLoggingWineChannels),
                                       (true, "-all", PrefixSettings.debugLoggingWineChannels),
                                       (true, "err+all", "err+all")] {
            var settings = defaults()
            settings.debugLogging = logging
            settings.debugChannels = field
            let rows = try DarwinFEXCommand.environment(for: program, settings: settings,
                                                         log: log(" , +pid, , trace+driverinit, -pid, +pid, "))
            let expected = base + ",+pid,trace+driverinit,-pid,+pid"
            XCTAssertEqual(rows.map(\.name), ["WINEDEBUG"])
            XCTAssertEqual(rows.map(\.value), [expected])
            XCTAssertEqual(try plan(program, settings, rows)["debugChannels"] as? String, expected)
        }
    }

    func testLastExactCommandValueWinsOverPrefixWithoutCopyingPrefixRows() throws {
        var settings = defaults()
        settings.debugChannels = "+seh"
        settings.environment = [.init(name: "WINEDEBUG", value: "invalid;shadowed"),
                                .init(name: "WINEDEBUG", value: "warn+threadname"),
                                .init(name: "PrefixFlag", value: "prefix")]
        let prefixOnly = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log("+pid"))
        XCTAssertEqual(prefixOnly.map(\.name), ["WINEDEBUG"])
        XCTAssertEqual(prefixOnly.map(\.value), ["warn+threadname,+pid"])
        XCTAssertEqual(try plan(command(), settings, prefixOnly)["debugChannels"] as? String, "warn+threadname,+pid")

        let flag = EnvironmentVariable(name: "GameFlag", value: "two words")
        let dll = EnvironmentVariable(name: "WINEDLLOVERRIDES", value: "ddraw=b")
        let original: [EnvironmentVariable] = [.init(name: "WINEDEBUG", value: "invalid;shadowed"), flag,
                                                .init(name: "WINEDEBUG", value: "trace+service"), dll,
                                                .init(name: "winedebug", value: "+ignored")]
        let program = command("/unused/Endfield.EXE", environment: original)
        let rows = try DarwinFEXCommand.environment(for: program, settings: settings, log: log(" +pid "))
        XCTAssertEqual(rows.filter { $0.name != "WINEDEBUG" }, original.filter { $0.name != "WINEDEBUG" })
        XCTAssertEqual(rows.filter { $0.name == "WINEDEBUG" }.map(\.value), ["trace+service,+pid"])
        XCTAssertEqual(program.environment, original)
        let output = try plan(program, settings, rows)
        XCTAssertEqual(output["debugChannels"] as? String, "trace+service,+pid")
        XCTAssertEqual(output["windowsEnvironment"] as? [String: String],
                       ["PrefixFlag": "prefix", "GameFlag": "two words"])
        XCTAssertEqual(output["guestEnvironment"] as? [String: String], [:])
        XCTAssertEqual(output["dllOverrides"] as? [String: String], ["ddraw": "b"])
        XCTAssertEqual(output["prependArguments"] as? [String], [])
    }

    func testFileOnlyLogDoesNotSynthesizeAnOverrideAndExplicitSilenceStaysSilent() throws {
        var settings = defaults()
        settings.debugLogging = true
        settings.metalPipelineArchive = true
        let empty = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(" ,\t, "))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(try plan(command(), settings, empty)["debugChannels"] as? String,
                       PrefixSettings.debugLoggingWineChannels)

        for value in ["", "-all"] {
            let silence = EnvironmentVariable(name: "WINEDEBUG", value: value)
            for fromCommand in [false, true] {
                settings.environment = fromCommand ? [] : [silence]
                let program = command(environment: fromCommand ? [silence] : [])
                let unchanged = try DarwinFEXCommand.environment(for: program, settings: settings, log: log(""))
                XCTAssertEqual(unchanged, program.environment)
                XCTAssertEqual(try plan(program, settings, unchanged)["debugChannels"] as? String, "-all")
                let rows = try DarwinFEXCommand.environment(for: program, settings: settings, log: log("+console"))
                let output = try plan(program, settings, rows)
                XCTAssertEqual(output["debugChannels"] as? String, "-all,+console")
                XCTAssertEqual((output["dxmt"] as? [String: Any])?["logArchive"] as? Bool, true)
            }
        }
    }

    func testCombinedChannelGrammarAndByteBoundaryDoNotEchoValues() throws {
        let settings = defaults()
        let full = "+" + String(repeating: "x", count: 1024 - "-all,+".utf8.count)
        let rows = try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(full))
        XCTAssertEqual(try plan(command(), settings, rows)["debugChannels"] as? String, "-all," + full)
        for invalid in [full + "x", "+private;echo", "+private\n", "+private\0", "++private", "private", "+中文"] {
            XCTAssertThrowsError(try DarwinFEXCommand.environment(for: command(), settings: settings, log: log(invalid))) {
                XCTAssertEqual($0 as? FineWineError, FineWineError("invalid Wine debug channel list"))
            }
        }
        let invalid = command(environment: [.init(name: "WINEDEBUG", value: "private;invalid")])
        XCTAssertThrowsError(try DarwinFEXCommand.environment(for: invalid, settings: settings, log: log("+pid")))
    }

    func testRejectsSavedProgramsInstallersAndAppKeysEvenForFileOnlyLogging() {
        var saved = command()
        saved.isCommand = false
        var probe = command()
        probe.runnerKey = "architecture"
        for var program in [saved, probe, command("/unused/package.MsI"), command(#"C:\Setup.msi"#),
                            command("other.bat"), command(".exe")] {
            program.environment = [.init(name: "GameFlag", value: "private")]
            for extra in ["", "+pid"] {
                XCTAssertThrowsError(try DarwinFEXCommand.environment(for: program, settings: defaults(), log: log(extra))) {
                    XCTAssertFalse($0.localizedDescription.contains("private"))
                }
            }
        }
    }
}
