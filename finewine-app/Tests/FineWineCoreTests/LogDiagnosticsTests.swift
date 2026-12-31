import XCTest
@testable import FineWineCore

final class LogDiagnosticsTests: XCTestCase {
    /// Builds a minimal valid 64-bit or 32-bit PE binary with an import table listing `dlls`.
    private func makePE(machine: UInt16, is64Bit: Bool, dlls: [String]) -> Data {
        var bytes = [UInt8](repeating: 0, count: 0x600)
        func putU16(_ offset: Int, _ value: UInt16) {
            bytes[offset] = UInt8(value & 0xFF)
            bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        }
        func putU32(_ offset: Int, _ value: UInt32) {
            putU16(offset, UInt16(value & 0xFFFF))
            putU16(offset + 2, UInt16((value >> 16) & 0xFFFF))
        }

        // DOS header
        putU16(0, 0x5A4D) // "MZ"
        let pe = 0x80
        putU32(0x3C, UInt32(pe))

        // PE signature + COFF header
        putU32(pe, 0x0000_4550) // "PE\0\0"
        putU16(pe + 4, machine)
        putU16(pe + 6, 1) // 1 section
        let optionalSize: UInt16 = is64Bit ? 0xF0 : 0xE0
        putU16(pe + 20, optionalSize)

        // Optional header
        let opt = pe + 24
        putU16(opt, is64Bit ? 0x20B : 0x10B)
        let dirBase = opt + (is64Bit ? 112 : 96)
        // Import directory (index 1) at RVA 0x2000 -> raw offset 0x300
        putU32(dirBase + 8, 0x2000)
        putU32(dirBase + 12, 0x100)

        // Section table (single .rdata section mapping RVA 0x2000..0x2300 to raw 0x300..0x600)
        let sec = opt + Int(optionalSize)
        putU32(sec + 8, 0x300)  // VirtualSize
        putU32(sec + 12, 0x2000) // VirtualAddress
        putU32(sec + 16, 0x300) // SizeOfRawData
        putU32(sec + 20, 0x300) // PointerToRawData

        // Import descriptors at raw 0x300, strings at raw 0x450
        var strOffset = 0x450
        for (i, dll) in dlls.enumerated() {
            let desc = 0x300 + i * 20
            let nameRVA = UInt32(0x2000 + (strOffset - 0x300))
            putU32(desc + 12, nameRVA)
            for b in dll.utf8 {
                bytes[strOffset] = b
                strOffset += 1
            }
            bytes[strOffset] = 0
            strOffset += 1
        }
        return Data(bytes)
    }

    func testExecutableProfileExtractsArchitectureAPIsAndNotableDLLs() {
        let pe64 = makePE(machine: 0x8664, is64Bit: true,
                          dlls: ["KERNEL32.dll", "d3d11.dll", "dxgi.dll", "UnityPlayer.dll", "vcruntime140.dll"])
        let profile = LogDiagnostics.executableProfile(in: pe64)
        XCTAssertEqual(profile?.architecture, "x64")
        XCTAssertEqual(profile?.renderingAPIs, ["D3D11", "DXGI"])
        XCTAssertEqual(profile?.notableDLLs, ["unityplayer.dll", "vcruntime140.dll"])
        XCTAssertEqual(profile?.formatted, "x64, APIs: D3D11/DXGI, notable: unityplayer.dll, vcruntime140.dll")

        let pe32 = makePE(machine: 0x014C, is64Bit: false, dlls: ["d3d9.dll"])
        let profile32 = LogDiagnostics.executableProfile(in: pe32)
        XCTAssertEqual(profile32?.architecture, "x86")
        XCTAssertEqual(profile32?.renderingAPIs, ["D3D9"])

        XCTAssertNil(LogDiagnostics.executableProfile(in: Data("not a pe".utf8)))
    }

    func testAnalyzeExtractsDeduplicatesAndSortsErrorAndWarningSignatures() {
        let wineLog = """
        0100:0104:err:module:import_dll Library MSVCP140.dll not found
        0100:0104:err:module:import_dll Library MSVCP140.dll not found
        0100:0108:err:seh:call_seh_handlers RtlVirtualUnwind2 stack overflow 1424 bytes
        0100:010c:err:winecoreaudio:init CoreAudio device init failed
        0100:0110:warn:dxmt: Memory pressure: WARN (budget scaled to 75%)
        FineWine: the program exited with status 5
        """
        let ipsReport = """
        {"app_name":"wine64-preloader","bug_type":"309"}
        {"procName":"wine64-preloader","exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV","subtype":"KERN_INVALID_ADDRESS"},"termination":{"indicator":"Segmentation fault: 11"}}
        """

        let findings = LogDiagnostics.analyze(logs: [
            (path: "finewine/2026-12-20 10.00.00 Game.log", text: wineLog),
            (path: "crash-reports/wine64-preloader.ips", text: ipsReport),
        ])

        // Errors come before warnings
        let firstWarning = findings.firstIndex { $0.severity == .warning }
        let lastError = findings.lastIndex { $0.severity == .error }
        XCTAssertNotNil(firstWarning)
        XCTAssertNotNil(lastError)
        XCTAssertLessThan(lastError!, firstWarning!)

        let categories = Set(findings.map(\.category))
        XCTAssertTrue(categories.contains(.missingDLL))
        XCTAssertTrue(categories.contains(.fexMemory))
        XCTAssertTrue(categories.contains(.crash))
        XCTAssertTrue(categories.contains(.audio))
        XCTAssertTrue(categories.contains(.memoryPressure))
        XCTAssertTrue(categories.contains(.exitCode))

        // Duplicate missingDLL line in same file is deduplicated
        XCTAssertEqual(findings.filter { $0.category == .missingDLL }.count, 1)
    }

    func testLogCollectorSummaryIncludesDisplaysProfileAndDetectedErrors() throws {
        let sandbox = Sandbox()
        let dir = sandbox.paths.prefixes.appendingPathComponent("Game-9999")
        var metadata = PrefixMetadata(name: "Test Game", runtimeID: "r")
        metadata.programs = [Program(name: "Game", windowsPath: #"C:\Game\game.exe"#)]
        metadata.settings.retinaMode = false
        metadata.settings.metalFXUpscaling = true
        sandbox.write(#"{"name":"Test Game"}"#, to: dir.appendingPathComponent(PrefixStore.metadataName))

        let exe = dir.appendingPathComponent("drive_c/Game/game.exe")
        sandbox.write(makePE(machine: 0x8664, is64Bit: true, dlls: ["d3d12.dll", "dxgi.dll"]), to: exe)
        let prefix = Prefix(metadata: metadata, directory: dir)

        let logFile = sandbox.paths.logs.appendingPathComponent("Game-9999/2026-12-20 12.00.00 Game.log")
        let body = String(repeating: "trace:init ok\n", count: 25)
            + "0100:0104:err:module:import_dll Library d3dx9_43.dll (which is needed by L\"Z:\\\\Users\\\\alice\\\\game.exe\") not found\n"
            + "FineWine: the program exited with status 1\n"
        sandbox.write(body, to: logFile)

        var collector = LogCollector(paths: sandbox.paths, userName: "alice", diagnosticReports: nil,
                                     now: Date(timeIntervalSince1970: 1_800_000_000))
        collector.unifiedLog = false
        collector.displays = { ["Display 1 (main, built-in): 1728x1117 pt -> 3456x2234 px (2x), 120 Hz"] }

        let out = sandbox.root.appendingPathComponent("bundle")
        try collector.write(for: prefix, runtime: nil, appVersion: "3.5.2", to: out)

        let summary = try String(contentsOf: out.appendingPathComponent("summary.txt"), encoding: .utf8)
        XCTAssertTrue(summary.contains("Displays:\n  Display 1 (main, built-in): 1728x1117 pt -> 3456x2234 px (2x), 120 Hz"))
        XCTAssertTrue(summary.contains("Settings:  Windows win11, Sync: msync, Retina: off, MetalFX: on"))
        XCTAssertTrue(summary.contains("Game: C:\\Game\\game.exe [x64, APIs: D3D12/DXGI]"))
        XCTAssertTrue(summary.contains("Detected errors & warnings:"))
        XCTAssertTrue(summary.contains("[error/missing-dll]"))
        XCTAssertTrue(summary.contains("[warning/exit-code]"))
        XCTAssertFalse(summary.contains("alice"), "Account name must be redacted from diagnostic sample lines")
    }

    func testBenignAndNoisyLinesProduceZeroFalsePositives() {
        let benignLog = """
        0100:0104:fixme:d3d11:d3d11_device_CheckFormatSupport Stub for stack overflow or out of memory check
        0100:0104:trace:module:import_dll Checking optional library foo.dll (not found)
        Info: Stack overflow protection enabled
        Config: out of memory warning threshold = 256MB
        Config: out of memory fallback pool = 64MB
        EasyAntiCheat initialized: 0 errors
        mhypbase: error_code=0, status=ok
        airconv: shader cache verified (0 errors, no error)
        winecoreaudio: driver initialized without error
        Help: pass --strict to return exit code 1 on lint warnings
        FineWine: the program exited with status 0
        """
        let findings = LogDiagnostics.analyze(logs: [
            (path: "finewine/2026-12-20 12.00.00 Healthy.log", text: benignLog),
            (path: "programs/game/player.log", text: benignLog),
        ])
        XCTAssertEqual(findings, [], "Benign/trace/fixme/zero-error lines must not trigger false positives")
    }

    func testDriverFailuresReportOnlyTheObservedStage() {
        let log = #"""
        16.120:0080:0110:trace:driverinit:init_driver Service L"OrchardClient": calling DriverEntry.
        16.121:0080:0110:trace:wdfldr:get_service_path Component L"OrchardKit", target 1.25.0, minimum minor 25, 453 functions.
        16.122:0080:0110:trace:wdfldr:WdfRegisterLibrary Library registration status 0xc0000035.
        16.123:0080:0110:trace:wdfldr:WdfVersionBind Provider bind status 0.
        16.124:0080:0110:trace:driverinit:init_driver Service L"OrchardClient": DriverEntry returned status 0xc0000022.
        0110:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.
        0110:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.
        0110:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
        0110:trace:wdfldr:WdfVersionUnbind Client unbind status 0x80000011.
        0110:trace:driverinit:init_driver Service L"OrchardKit": image load failed, status 0xc0000142.
        0110:trace:driverinit:init_driver Service L"C:\Private\Orchard": entry setup failed, status 0xc0000017.
        """#
        let findings = LogDiagnostics.analyze(logs: [("finewine/2026-12-27 11.22.33 Orchard.log", log)])
        XCTAssertEqual(findings.count, 7)
        XCTAssertTrue(findings.allSatisfy { $0.category == .driver && $0.severity == .warning && $0.programName == "Orchard" })
        let summaries = Set(findings.map(\.summary))
        XCTAssertTrue(summaries.contains("WDF library registration returned 0xc0000035"))
        XCTAssertTrue(summaries.contains("WDF service lookup returned 0xc0000034"))
        XCTAssertTrue(summaries.contains("WDF provider bind returned 0xc0000142"))
        XCTAssertTrue(summaries.contains("WDF explicit client unbind returned 0x80000011"))
        XCTAssertTrue(summaries.contains("DriverEntry (OrchardClient) returned 0xc0000022"))
        XCTAssertTrue(summaries.contains("Driver image load (OrchardKit) returned 0xc0000142"))
        XCTAssertTrue(summaries.contains("Driver entry setup ([redacted]) returned 0xc0000017"))
        XCTAssertFalse(findings.contains { $0.sampleLine.contains("Private") })
    }

    func testDriverSummaryKeepsNamedFailuresAheadOfRepeatedBindingProblems() {
        let log = #"""
        0004:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.
        0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
        0004:trace:driverinit:init_driver Service L"Kit": image load failed, status 0xc0000142.
        0004:trace:driverinit:init_driver Service L"Client": DriverEntry returned status 0xc0000142.
        """#
        let findings = LogDiagnostics.analyze(logs: [("session.log", log)], limit: 2)
        XCTAssertEqual(findings.map(\.summary), ["Driver image load (Kit) returned 0xc0000142",
                                                "DriverEntry (Client) returned 0xc0000142"])
    }

    func testDriverStopSeparatesCallbackReturnFromCleanupAndHostExit() {
        let log = #"""
        0004:trace:driverinit:device_handler Service L"Grove": forwarded STOP.
        0004:trace:driverinit:ZwUnloadDriver Service L"Grove": unload request rejected, status 0x80000011.
        0004:trace:driverinit:unload_driver Service L"Grove": unload setup failed, status 0xc0000120.
        0004:trace:driverinit:unload_driver Service L"Grove": calling DriverUnload (unload request).
        0004:trace:driverinit:unload_driver Service L"Grove": DriverUnload returned.
        0004:trace:driverinit:unload_driver Service L"Grove": unload cleanup status 0xc0000120.
        0004:trace:driverinit:service_handler Host received STOP.
        0004:trace:driverinit:abandon_driver Service L"C:\Private\Name": shutdown retained image, status 0x80000011.
        0004:trace:driverinit:ServiceMain Host loop returned status 0xc00000b5.
        0004:trace:driverinit:init_driver Service L"Wrong": unload cleanup status 0xc0000022.
        0004:trace:driverinit:unload_driver Service L"Wrong": DriverEntry returned status 0xc0000022.
        0004:trace:driverinit:unload_driver Service L"Other": unload cleanup status 0.
        """#
        let findings = LogDiagnostics.analyze(logs: [("run.log", log)])
        XCTAssertEqual(Set(findings.map(\.summary)), [
            "Driver unload request (Grove) returned 0x80000011", "Driver unload setup (Grove) returned 0xc0000120",
            "Driver unload cleanup (Grove) returned 0xc0000120", "Driver image retained at shutdown ([redacted]) returned 0x80000011",
            "Driver host loop returned 0xc00000b5",
        ])
        XCTAssertTrue(findings.allSatisfy { $0.category == .driver && !$0.sampleLine.contains("Private") })
    }

    func testSCMObservationsAreNotNTStatusFailures() {
        let log = #"""
        0030:0044:trace:driverinit:svcctl_ControlService Service L"Grove": SCM STOP request (driver, host 0100).
        0030:0044:trace:driverinit:svcctl_ControlService Service L"Grove": SCM STOP result (reply), Win32 170.
        0030:0050:trace:driverinit:svcctl_SetServiceStatus Service L"Orchard": reported STOPPED, host 0000, Win32 1066, specific 4294967295.
        0030:0054:trace:driverinit:process_monitor_thread_proc Service L"Grove": host 0100 exited, SCM set STOPPED, Win32 1067.
        """#
        XCTAssertTrue(LogDiagnostics.analyze(logs: [("Orchard.log", log)]).isEmpty)
    }

    func testDriverSuccessAndUnrelatedTracesStayQuiet() {
        let log = #"""
        0004:trace:wdfldr:WdfVersionBind Provider bind status 0.
        0004:trace:driverinit:init_driver Service L"Orchard": DriverEntry returned status 0.
        0004:trace:driverinit:init_driver Service L"Orchard": no entry point.
        0004:trace:wdfldr:WdfVersionBind Provider bind status 0x40000001.
        0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142. extra
        0004:trace:wdfldr:WdfVersionUnbind Provider bind status 0xc0000142.
        0004:fixme:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
        0004:trace:module:WdfVersionBind Provider bind status 0xc0000142.
        banner 0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
        """#
        XCTAssertTrue(LogDiagnostics.analyze(logs: [("Orchard.log", log)]).isEmpty)
    }

    func testDriverFailuresAfterOrdinaryScanLimitWithCRLFLines() {
        let padding = String(repeating: "0100:trace:module: tick\r\n", count: 19_999)
        let lines = [
            "0100:err:module:import_dll Library foo.dll not found", // line 20,000
            "FineWine: the program exited with status 5",
            #"  6.120:0080:0110:trace:wdfldr:get_service_path Component L"Unrelated", target 1.25.0, minimum minor 25, 453 functions."#,
            "  6.121:0080:0110:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc000000d.",
            #"  6.122:0080:0110:trace:driverinit:init_driver Service L"Device": DriverEntry returned status 0xc0000022."#,
            "  6. 123:0080:0110:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.",
            "  6.124:0080:0110:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc0000034.",
            "  6.125:0080:0110:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034. extra",
        ]
        let findings = LogDiagnostics.analyze(logs: [("session.log", padding + lines.joined(separator: "\r\n"))])
        XCTAssertEqual(findings.filter { $0.category != .driver }.map(\.category), [.missingDLL])
        let driver = findings.filter { $0.category == .driver }
        XCTAssertEqual(Set(driver.map(\.summary)), [
            "WDF bind request returned 0xc000000d", "DriverEntry (Device) returned 0xc0000022",
        ])
        XCTAssertEqual(driver.first { $0.summary.hasPrefix("WDF") }?.sampleLine,
                       "0080:0110 WDF bind request: 0xc000000d")
    }

    func testIssueSummaryMarkdownFormatsAndRedactsCleanly() {
        let sandbox = Sandbox()
        let dir = sandbox.paths.prefixes.appendingPathComponent("Game-7777")
        let metadata = PrefixMetadata(name: "Issue Game", runtimeID: "r")
        sandbox.write(#"{"name":"Issue Game"}"#, to: dir.appendingPathComponent(PrefixStore.metadataName))
        let prefix = Prefix(metadata: metadata, directory: dir)

        let logFile = sandbox.paths.logs.appendingPathComponent("Game-7777/2026-12-20 12.00.00 Game.log")
        let body = String(repeating: "init\n", count: 60)
            + "0100:0104:err:module:import_dll Library foo.dll (needed by L\"Z:\\\\Users\\\\alice\\\\game.exe\") not found\n"
        sandbox.write(body, to: logFile)

        var collector = LogCollector(paths: sandbox.paths, userName: "alice", diagnosticReports: nil)
        collector.displays = { ["Display 1 (main): 1728x1117 pt -> 3456x2234 px (2x), 120 Hz"] }

        let md = collector.issueSummaryMarkdown(for: prefix, runtime: nil, appVersion: "3.5.2")
        XCTAssertTrue(md.contains("### FineWine Diagnostic Summary"))
        XCTAssertTrue(md.contains("| FineWine | `3.5.2` |"))
        XCTAssertTrue(md.contains("Display 1 (main): 1728x1117 pt -> 3456x2234 px (2x), 120 Hz"))
        XCTAssertTrue(md.contains("[error/missing-dll]"))
        XCTAssertTrue(md.contains("#### Last run logs"))
        XCTAssertFalse(md.contains("alice"))
    }

    func testProtectedLaunchFailureIsReportedOnceEvenWhenSteamExitsNormally() {
        let sandbox = Sandbox()
        let dir = sandbox.paths.prefixes.appendingPathComponent("Game-1234")
        let prefix = Prefix(metadata: PrefixMetadata(name: "Game", runtimeID: "r"), directory: dir)
        let steam = sandbox.paths.logs.appendingPathComponent("Game-1234/2026-12-20 15.00.00 Steam.log")
        let launch = String(repeating: "trace:init ok\n", count: 25)
        sandbox.write(launch + "FineWine: the program exited with status 0\n", to: steam)
        let log = dir.appendingPathComponent("drive_c/users/alice/AppData/Roaming/EasyAntiCheat/game/anticheatlauncher.log")
        let collector = LogCollector(paths: sandbox.paths, userName: "alice", diagnosticReports: nil)
        XCTAssertEqual(collector.launchLogs(for: prefix).map(\.lastPathComponent), [steam.lastPathComponent])
        let start = "[Windows] [EAC Bootstrapper] [Info] Starting Wine module mapping."
        let failure = "[Windows] [EAC Bootstrapper] [Info] Launcher finished with: 206, 'Failed to load the anti-cheat module.'."
        sandbox.write(start + "\r\n[Other] Launcher finished with: 206, 'Failed to load the anti-cheat module.'.", to: log)
        XCTAssertTrue(collector.recentDiagnosticFindings(for: prefix).isEmpty)

        sandbox.write(failure, to: log)
        XCTAssertEqual(collector.recentDiagnosticFindings(for: prefix).map(\.category), [.antiCheat])
        sandbox.write([start, "[Windows] [EAC Bootstrapper] [Err!] Failed to map the anti-cheat module.", failure]
            .joined(separator: "\r\n"), to: log)
        let findings = collector.recentDiagnosticFindings(for: prefix)
        XCTAssertEqual(findings.map(\.severity), [.error])
        XCTAssertEqual(findings.first?.category, .antiCheat)
        XCTAssertTrue(findings.first?.source.hasSuffix("/anticheatlauncher.log") == true)
    }

    func testUnclassifiedRuleCapturesUnknownWineErrorsAndSilentGameLogs() {
        let sandbox = Sandbox()
        let dir = sandbox.paths.prefixes.appendingPathComponent("Game-8888")
        let metadata = PrefixMetadata(name: "Silent Crash", runtimeID: "r")
        sandbox.write(#"{"name":"Silent Crash"}"#, to: dir.appendingPathComponent(PrefixStore.metadataName))
        let prefix = Prefix(metadata: metadata, directory: dir)

        // Game writes a silent fatal error in AppData without showing a dialog
        let playerLog = prefix.driveC.appendingPathComponent("users/alice/AppData/LocalLow/Studio/Game/Player.log")
        sandbox.write("Fatal error: unexpected device state 0xc0000409\n", to: playerLog)

        // Unknown Wine module error repeated twice (should deduplicate per module)
        let wineLog = sandbox.paths.logs.appendingPathComponent("Game-8888/2026-12-20 15.00.00 Game.log")
        sandbox.write(String(repeating: "init\n", count: 60)
                      + "0100:0104:err:win32u:unknown_display_failure failed to query mode\n"
                      + "0100:0104:err:win32u:another_failure_in_same_module\n", to: wineLog)

        let collector = LogCollector(paths: sandbox.paths, userName: "alice", diagnosticReports: nil)
        XCTAssertEqual(collector.latestLogLocation(for: prefix)?.lastPathComponent, "2026-12-20 15.00.00 Game.log")

        let findings = collector.recentDiagnosticFindings(for: prefix)
        XCTAssertTrue(findings.contains { $0.category == .unclassified && $0.severity == .error && $0.source.contains("Player.log") })
        let wineWarning = findings.first { $0.category == .unclassified && $0.severity == .warning }
        XCTAssertEqual(findings.filter { $0.category == .unclassified && $0.severity == .warning }.count, 1)
        XCTAssertEqual(wineWarning?.programName, "Game")
        XCTAssertEqual(wineWarning?.timestamp, "2026-12-20 15:00:00")
        XCTAssertEqual(wineWarning?.contextLabel, "Game · 2026-12-20 15:00:00")
    }
}
