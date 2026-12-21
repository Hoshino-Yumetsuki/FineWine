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
