import XCTest
@testable import FineWineCore

final class KMDFWorkspaceTests: XCTestCase {
    private struct Fixture {
        static let program = "C:/Probe Tools/Test App.exe"
        static let native = "lib/wine/aarch64-windows/"
        static let registry = #"""
        WINE REGISTRY Version 2

        [System\\ControlSet001\\Control\\Wdf\\Kmdf\\KmdfLibrary\\Versions\\1] 1
        "Service"="Wdf01000"

        [System\\ControlSet001\\Services\\Wdf01000] 1
        "Type"=dword:00000001
        "Start"=dword:00000003
        "ImagePath"=str(2):"C:\\windows\\system32\\drivers\\Wdf01000.sys"
        """#

        let sandbox = Sandbox()
        let arch: String
        var inventory: [String: String] = [:]
        var runtime: URL { sandbox.root.appendingPathComponent("Test Runtime") }
        var workspace: URL { sandbox.root.appendingPathComponent("KMDF Lab") }
        var prefix: URL { workspace.appendingPathComponent("pfx") }
        var drive: URL { prefix.appendingPathComponent("drive_c") }
        var system: URL { drive.appendingPathComponent("windows/system32") }
        var provider: URL { system.appendingPathComponent("drivers/Wdf01000.sys") }
        var receipt: URL { workspace.appendingPathComponent("kmdf.json") }
        var hive: URL { prefix.appendingPathComponent("system.reg") }
        var driveLink: URL { prefix.appendingPathComponent("dosdevices/c:", isDirectory: false) }

        // Only the DOS, COFF and PE32+ fields through Subsystem. No executable code.
        static func image(machine: Int, subsystem: Int = 1) -> Data {
            let pe = 64
            var data = Data(count: pe + 94)
            func put(_ offset: Int, _ bytes: [UInt8]) {
                data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
            }
            put(0, Bytes.le16(0x5a4d))
            put(0x3c, Bytes.le32(pe))
            put(pe, Bytes.le32(0x4550))
            put(pe + 4, Bytes.le16(machine))
            put(pe + 20, Bytes.le16(70))
            put(pe + 24, Bytes.le16(0x20b))
            put(pe + 92, Bytes.le16(subsystem))
            return data
        }

        init(arch: String = "arm64", environment: [String: String]? = nil) throws {
            self.arch = arch
            let fm = FileManager.default
            let manifest = RuntimeManifest(id: "test", name: "Test", version: "1", wineVersion: "12",
                                           environment: environment)
            sandbox.makeRuntime(at: runtime, manifest: manifest)
            var files = ["share/wine/wine.inf", "lib/wine/aarch64-unix/ntdll.so", "lib/wine/aarch64-unix/wine"]
            for path in ["ntdll.dll", "ntoskrnl.exe", "services.exe", "winedevice.exe", "drivers/wdfldr.sys"] {
                let installed = system.appendingPathComponent(path)
                let source = Self.native + installed.lastPathComponent
                files.append(source)
                sandbox.write(source, to: installed)
            }
            if arch == "amd64" { files += [Self.native + "xtajit64.dll", Self.native + "xtajit64.dll.winestub"] }
            for path in files { sandbox.write(path, to: runtime.appendingPathComponent(path)) }
            for path in files + ["runtime.json", "bin/wine", "bin/wineserver"] {
                inventory[path] = try UpdateInstaller.sha256(of: runtime.appendingPathComponent(path))
            }
            for dir in ["home", "tmp", "pfx/dosdevices"] {
                try fm.createDirectory(at: workspace.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try fm.createSymbolicLink(atPath: driveLink.path, withDestinationPath: "../drive_c")
            sandbox.write("1", to: prefix.appendingPathComponent(".update-timestamp"))
            sandbox.write(Self.registry, to: hive)
            sandbox.write(Self.image(machine: arch == "arm64" ? 0xaa64 : 0x8664), to: provider)
            sandbox.write("probe", to: drive.appendingPathComponent("Probe Tools/Test App.exe"))
            try writeReceipt()
        }

        func writeReceipt(id: String = "test", version: Int = 1) throws {
            let json: [String: Any] = ["runtime": id, "formatVersion": version, "arch": arch,
                                       "sha256": try UpdateInstaller.sha256(of: provider), "runtimeFiles": inventory]
            try JSONSerialization.data(withJSONObject: json).write(to: receipt)
        }

        func plan(_ path: String = Fixture.program, arguments: [String] = []) throws -> LaunchPlan {
            try KMDFWorkspace.launchPlan(runtime: runtime, workspace: workspace, executable: path, arguments: arguments)
        }

        func assertRejected(_ message: String, path: String = Fixture.program, context: String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
            let label = context.isEmpty ? path : context
            XCTAssertThrowsError(try plan(path), label, file: file, line: line) { error in
                XCTAssertEqual((error as? FineWineError)?.message, message, "\(label): \(error)", file: file, line: line)
            }
        }
    }

    func testPlanPreservesArgumentBoundariesAndIsolatesTheWorkspace() throws {
        let f = try Fixture()
        let args = ["two words", #"a "quoted" value"#, #"C:\some folder\"#, "a/b", "",
                    "--trace", "--trace-driver-io", "--trace-driver-notify", "--trace-service-api",
                    "--trace-driver-path", "--service-layout", "--expect-service-code", "1-2-3"]
        let plan = try f.plan(arguments: args)
        let runtime = f.runtime.standardizedFileURL.resolvingSymlinksInPath()
        let workspace = f.workspace.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = workspace.appendingPathComponent("pfx")
        XCTAssertEqual(plan.executable.path, runtime.appendingPathComponent("bin/wine").path)
        XCTAssertEqual(plan.arguments, [#"C:\Probe Tools\Test App.exe"#] + args)
        XCTAssertEqual(plan.workingDirectory?.path, prefix.appendingPathComponent("drive_c/Probe Tools").path)
        let env = plan.environment
        XCTAssertNil(env["FINEWINE_SERVICE_CODE"])
        XCTAssertNil(env["FINEWINE_SERVICE_LAYOUT"])
        XCTAssertEqual(env["WINEDEBUG"], "-all")
        XCTAssertEqual(env["WINEPREFIX"], prefix.path)
        XCTAssertEqual(env["WINESERVER"], runtime.appendingPathComponent("bin/wineserver").path)
        XCTAssertEqual(env["PATH"], runtime.path + "/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertEqual(env["HOME"], workspace.path + "/home")
        XCTAssertEqual(env["CFFIXED_USER_HOME"], workspace.path + "/home")
        XCTAssertEqual(env["TMPDIR"], workspace.path + "/tmp/")
        XCTAssertEqual(env["WINEMSYNC"], "1")
        for key in ["USER", "LOGNAME", "SHELL", "FEX_HIDEHYPERVISORBIT"] { XCTAssertNil(env[key], key) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.prefix.path + "/dosdevices"), ["c:"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.prefix.path + "/finewine.json"))
    }

    func testOnlyShellLocaleIsInheritedAndManifestCanOverrideIt() throws {
        let path = "/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = ["LANG": "fr_CA.UTF-8", "LC_ALL": "de_DE.UTF-8", "LC_CTYPE": "other",
                     "PATH": "other", "HOME": "other", "USER": "other", "SHELL": "other",
                     "WINEDEBUG": "+all", "FINEWINE_SERVICE_CODE": "1-2-3", "FINEWINE_SERVICE_LAYOUT": "1",
                     "FINEWINE_DEVICE_OPEN": "1"]
        XCTAssertEqual(KMDFWorkspace.baseEnvironment(from: shell),
                       ["PATH": path, "LANG": "fr_CA.UTF-8", "LC_ALL": "de_DE.UTF-8"])
        XCTAssertEqual(KMDFWorkspace.baseEnvironment(from: [:]), ["PATH": path])

        let env = try Fixture().plan().environment
        for key in ["LANG", "LC_ALL"] { XCTAssertEqual(env[key], ProcessInfo.processInfo.environment[key]) }
        let manifest = try Fixture(environment: ["LANG": "ja_JP.UTF-8"]).plan().environment
        XCTAssertEqual(manifest["LANG"], "ja_JP.UTF-8")
        XCTAssertEqual(manifest["LC_ALL"], ProcessInfo.processInfo.environment["LC_ALL"])
    }

    func testDeveloperLaunchPinsTheLoaderAcrossPrograms() throws {
        var f = try Fixture()
        let extra = f.drive.appendingPathComponent("second.exe")
        f.sandbox.write("probe", to: extra)
        let url = f.runtime.appendingPathComponent("runtime.json")
        var manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: url))
        manifest.environment = ["FINEWINE_LOADER": "other.app/Contents/MacOS/wine", "WINELOADER": "other",
                                "WINESERVER": "other", "FINEWINE_DOCK_NAMES": "1", "FINEWINE_GAME_PRESENCE": "1",
                                "FINEWINE_PROCESS_STATUS": "1"]
        try JSONEncoder().encode(manifest).write(to: url)
        f.inventory["runtime.json"] = try UpdateInstaller.sha256(of: url)
        try f.writeReceipt()
        let first = try f.plan(), second = try f.plan("C:/second.exe")
        XCTAssertEqual(first.executable, second.executable)
        XCTAssertEqual(first.environment, second.environment)
        XCTAssertEqual(first.environment["WINESERVER"], first.executable.deletingLastPathComponent().appendingPathComponent("wineserver").path)
        XCTAssertEqual(first.environment["FINEWINE_DOCK_NAMES"], "0")
        XCTAssertEqual(first.environment["FINEWINE_GAME_PRESENCE"], "0")
        for key in ["WINELOADER", "FINEWINE_LOADER", "FINEWINE_PROCESS_STATUS"] { XCTAssertNil(first.environment[key]) }
    }

    func testTraceIsOptInAndChangesOnlyDiagnostics() throws {
        let f = try Fixture(environment: ["FINEWINE_SERVICE_CODE": "9-9-9", "FINEWINE_SERVICE_LAYOUT": "1",
                                          "FINEWINE_DEVICE_OPEN": "1", "FINEWINE_PROCESS_STATUS": "1"])
        var expected = try f.plan()
        XCTAssertEqual(expected.environment["WINEDEBUG"], "-all")
        XCTAssertNil(expected.environment["FINEWINE_PROCESS_STATUS"])
        XCTAssertNil(expected.environment["FINEWINE_SERVICE_CODE"])
        XCTAssertNil(expected.environment["FINEWINE_SERVICE_LAYOUT"])
        XCTAssertNil(expected.environment["FINEWINE_DEVICE_OPEN"])
        expected.environment["WINEDEBUG"] = "-all,+timestamp,+pid,trace+wdfldr,trace+driverinit"
        expected.environment["FINEWINE_PROCESS_STATUS"] = "1"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true), expected)

        expected.environment["WINEDEBUG"] = "-all,+timestamp,+pid,trace+wdfldr,trace+driverinit,trace+servicenotify"
        for code in ["0-1-2", "12-345678-910", "0000000001-1234567890-9999999999"] {
            expected.environment["FINEWINE_SERVICE_CODE"] = code
            XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                        executable: Fixture.program, trace: true,
                                                        expectedServiceCode: code), expected)
        }

        expected.environment["FINEWINE_SERVICE_CODE"] = "1-2-3"
        expected.environment["FINEWINE_SERVICE_LAYOUT"] = "1"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true,
                                                    expectedServiceCode: "1-2-3", serviceLayout: true), expected)
    }

    func testIndependentTraceChannelsAndCombinedPlan() throws {
        let f = try Fixture()
        var expected = try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true)
        let base = "-all,+timestamp,+pid,trace+wdfldr,trace+driverinit"
        expected.environment["WINEDEBUG"] = base + ",trace+drivernotify"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true, traceDriverNotify: true), expected)
        expected.environment["WINEDEBUG"] = base + ",trace+serviceapi"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true, traceServiceAPI: true), expected)
        expected.environment["WINEDEBUG"] = base + ",trace+driverpath"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true, traceDriverPath: true), expected)

        expected.environment["WINEDEBUG"] = base + ",trace+servicenotify,trace+driverio,trace+drivernotify,trace+serviceapi,trace+driverpath"
        expected.environment["FINEWINE_DEVICE_OPEN"] = "1"
        expected.environment["FINEWINE_SERVICE_CODE"] = "1-2-3"
        expected.environment["FINEWINE_SERVICE_LAYOUT"] = "1"
        XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                    executable: Fixture.program, trace: true, expectedServiceCode: "1-2-3",
                                                    traceDriverIO: true, traceDriverNotify: true, traceServiceAPI: true,
                                                    traceDriverPath: true, serviceLayout: true), expected)
    }

    func testDriverIOTraceAddsOnlyDriverAndDeviceOpenDiagnostics() throws {
        let f = try Fixture()
        for code in [nil, "1-2-3"] {
            var expected = try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                        executable: Fixture.program, trace: true, expectedServiceCode: code)
            expected.environment["WINEDEBUG"] = try XCTUnwrap(expected.environment["WINEDEBUG"]) + ",trace+driverio"
            expected.environment["FINEWINE_DEVICE_OPEN"] = "1"
            XCTAssertEqual(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                        executable: Fixture.program, trace: true,
                                                        expectedServiceCode: code, traceDriverIO: true), expected)
        }
    }

    func testRunOptionsStopBeforeProgramArguments() throws {
        let programArgs = ["--trace-driver-io", "--trace-driver-notify", "--trace-service-api", "--trace-driver-path",
                           "--service-layout", "--expect-service-code", "not a code", "--trace", "", "two words"]
        let operands = ["runtime", "workspace", Fixture.program] + programArgs
        let plain = try XCTUnwrap(KMDFWorkspace.parseRunArguments(operands))
        XCTAssertFalse(plain.trace)
        XCTAssertFalse(plain.traceDriverIO)
        XCTAssertNil(plain.expectedServiceCode)
        XCTAssertEqual(plain.operands, operands)

        let traced = try XCTUnwrap(KMDFWorkspace.parseRunArguments(["--trace"] + operands))
        XCTAssertTrue(traced.trace)
        XCTAssertFalse(traced.traceDriverIO)
        XCTAssertFalse(traced.traceDriverNotify)
        XCTAssertFalse(traced.traceServiceAPI)
        XCTAssertFalse(traced.traceDriverPath)
        XCTAssertFalse(traced.serviceLayout)
        XCTAssertNil(traced.expectedServiceCode)
        XCTAssertEqual(traced.operands, operands)

        let options = ["--trace", "--expect-service-code", "12-345678-910"]
        let checked = try XCTUnwrap(KMDFWorkspace.parseRunArguments(options + operands))
        XCTAssertTrue(checked.trace)
        XCTAssertFalse(checked.traceDriverIO)
        XCTAssertEqual(checked.expectedServiceCode, "12-345678-910")
        XCTAssertEqual(checked.operands, operands)

        let io = ["--trace-driver-io"]
        let service = ["--expect-service-code", "12-345678-910"]
        for flags in [io, io + service, service + io] {
            let parsed = try XCTUnwrap(KMDFWorkspace.parseRunArguments(["--trace"] + flags + operands))
            XCTAssertTrue(parsed.trace)
            XCTAssertTrue(parsed.traceDriverIO)
            XCTAssertEqual(parsed.expectedServiceCode, flags == io ? nil : "12-345678-910")
            XCTAssertEqual(parsed.operands, operands)
        }
    }

    func testTraceOptionsAreIndependentAndOrderDoesNotMatter() throws {
        let operands = ["runtime", "workspace", Fixture.program, "--service-layout", "--trace-driver-path", ""]
        let service = ["--expect-service-code", "1-2-3"]
        let flags = ["--service-layout", "--trace-driver-path", "--trace-driver-io", "--trace-service-api", "--trace-driver-notify"]
        let singles = flags.dropFirst().map { [$0] }
        for prefix in singles + [flags + service, service + flags.reversed(), ["--service-layout"] + service] {
            let parsed = try XCTUnwrap(KMDFWorkspace.parseRunArguments(["--trace"] + prefix + operands))
            XCTAssertTrue(parsed.trace)
            XCTAssertEqual(parsed.traceDriverIO, prefix.contains("--trace-driver-io"))
            XCTAssertEqual(parsed.traceDriverNotify, prefix.contains("--trace-driver-notify"))
            XCTAssertEqual(parsed.traceServiceAPI, prefix.contains("--trace-service-api"))
            XCTAssertEqual(parsed.traceDriverPath, prefix.contains("--trace-driver-path"))
            XCTAssertEqual(parsed.serviceLayout, prefix.contains("--service-layout"))
            XCTAssertEqual(parsed.expectedServiceCode, prefix.contains("--expect-service-code") ? "1-2-3" : nil)
            XCTAssertEqual(parsed.operands, operands)
        }
    }

    func testRejectsRepeatedMisplacedAndUngatedDiagnostics() throws {
        let operands = ["runtime", "workspace", Fixture.program]
        let service = ["--expect-service-code", "1-2-3"]
        for flag in ["--trace-driver-notify", "--trace-service-api", "--trace-driver-path", "--service-layout"] {
            XCTAssertNil(KMDFWorkspace.parseRunArguments([flag] + operands))
            XCTAssertNil(KMDFWorkspace.parseRunArguments([flag, "--trace"] + service + operands))
            XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", flag] + service + [flag] + operands))
            XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", flag + "=1"] + service + operands))
            XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", "runtime", flag, "workspace", Fixture.program]))
            XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", "runtime", "workspace", flag, Fixture.program]))
        }
        XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", "--service-layout"] + operands + service))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", "--service-layout", "--expect-service-code", "bad"] + operands))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace", "--expect-service-code", "--service-layout", "1-2-3"] + operands))

        let f = try Fixture(environment: ["FINEWINE_SERVICE_CODE": "1-2-3", "FINEWINE_SERVICE_LAYOUT": "1"])
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, traceDriverNotify: true))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, traceServiceAPI: true))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, traceDriverPath: true))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, trace: true, serviceLayout: true))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, expectedServiceCode: "1-2-3", serviceLayout: true))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, trace: true,
                                                         expectedServiceCode: "bad", serviceLayout: true))
    }

    func testDriverIORequiresTraceAndRejectsRepeatedOptions() throws {
        let f = try Fixture()
        let operands = [f.runtime.path, f.workspace.path, Fixture.program]
        let io = ["--trace-driver-io"]
        let service = ["--expect-service-code", "1-2-3"]
        XCTAssertNil(KMDFWorkspace.parseRunArguments(io + operands))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(io + ["--trace"] + operands))
        for flags in [io + io, io + service + io, service + io + service, io + ["--trace"]] {
            XCTAssertNil(KMDFWorkspace.parseRunArguments(["--trace"] + flags + operands))
        }
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, traceDriverIO: true))
    }

    func testMissingOrInvalidServiceCodeIsRejectedWithoutEchoingInput() throws {
        let f = try Fixture()
        let operands = [f.runtime.path, f.workspace.path, Fixture.program]
        let options = ["--trace", "--expect-service-code"]
        XCTAssertNil(KMDFWorkspace.parseRunArguments(options))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(options + operands))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(options + ["1-2-3", "runtime", "workspace"]))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(["--expect-service-code", "1-2-3"] + operands))
        XCTAssertNil(KMDFWorkspace.parseRunArguments(options + ["1-2-3", "--expect-service-code", "4-5-6"] + operands))
        XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                         executable: Fixture.program, expectedServiceCode: "1-2-3"))

        let invalid = ["", "1-2", "1-2-3-4", "-2-3", "1--3", "1-2-", "1-2-3-", " 1-2-3", "1-2-3\n",
                       "１-2-3", "1-٢-3", "1–2-3", "+1-2-3", "1-2-3,trace+all", "1-2-3\0",
                       "12345678901-2-3", "1-12345678901-3", "1-2-12345678901"]
        for code in invalid {
            XCTAssertNil(KMDFWorkspace.parseRunArguments(options + [code] + operands))
            XCTAssertThrowsError(try KMDFWorkspace.launchPlan(runtime: f.runtime, workspace: f.workspace,
                                                             executable: Fixture.program, trace: true,
                                                             expectedServiceCode: code)) { error in
                XCTAssertEqual((error as? FineWineError)?.message,
                               "A service code requires tracing and three hyphen-separated groups of 1–10 ASCII digits")
            }
        }
    }

    func testWrongIDAndLegacyReceipts() throws {
        let f = try Fixture()
        try f.writeReceipt(id: "another-build") // All file hashes, including runtime.json, still match.
        f.assertRejected("Expected the standalone runtime used to prepare this KMDF workspace")
        let outdated = "Prepare a new KMDF workspace with this version of prepare-finewine-kmdf.py"
        try f.writeReceipt(version: 0)
        f.assertRejected(outdated)
        f.sandbox.write(#"{"runtime":"test","arch":"arm64","sha256":"old"}"#, to: f.receipt)
        f.assertRejected(outdated)
    }

    func testSameIDStillRequiresMatchingRuntimeAndInstalledFiles() throws {
        let f = try Fixture()
        for file in [f.runtime.appendingPathComponent("bin/wine"),
                     f.runtime.appendingPathComponent("lib/wine/aarch64-unix/wine"),
                     f.runtime.appendingPathComponent("bin/wineserver"),
                     f.runtime.appendingPathComponent(Fixture.native + "services.exe"),
                     f.runtime.appendingPathComponent("lib/wine/aarch64-unix/ntdll.so"),
                     f.system.appendingPathComponent("drivers/wdfldr.sys"), f.provider] {
            let original = try Data(contentsOf: file)
            var changed = original
            changed[2] ^= 1 // Same size; for the provider only an unused DOS field changes.
            f.sandbox.write(changed, to: file)
            f.assertRejected("KMDF build mismatch: \(file.lastPathComponent)", context: file.path)
            f.sandbox.write(original, to: file)
        }
    }

    func testAMD64RequiresTheExactTranslatorInventory() throws {
        var f = try Fixture(arch: "amd64")
        XCTAssertNoThrow(try f.plan())
        let stub = Fixture.native + "xtajit64.dll.winestub"
        let digest = f.inventory.removeValue(forKey: stub)
        try f.writeReceipt()
        f.assertRejected("Invalid KMDF runtime inventory")
        f.inventory[stub] = digest
        f.inventory["extra.dll"] = digest
        try f.writeReceipt()
        f.assertRejected("Invalid KMDF runtime inventory")
    }

    func testMatchingDigestDoesNotReplaceTheNativeMachineCheck() throws {
        let f = try Fixture()
        for image in [Fixture.image(machine: 0x8664), Fixture.image(machine: 0xaa64, subsystem: 3)] {
            f.sandbox.write(image, to: f.provider)
            try f.writeReceipt()
            f.assertRejected("Expected a native arm64 KMDF driver")
        }
    }

    func testRejectsManagedPrefixExtraDriveAndRedirectedC() throws {
        let f = try Fixture(), fm = FileManager.default
        let message = "Expected a separate KMDF developer prefix with only drive C:"
        let marker = f.prefix.appendingPathComponent("finewine.json")
        f.sandbox.write("{}", to: marker)
        f.assertRejected(message)
        try fm.removeItem(at: marker)
        let extra = f.prefix.appendingPathComponent("dosdevices/z:")
        let outside = f.workspace.appendingPathComponent("home")
        try fm.createSymbolicLink(at: extra, withDestinationURL: outside)
        f.assertRejected(message)
        try fm.removeItem(at: extra)
        try fm.removeItem(at: f.driveLink)
        try fm.createSymbolicLink(at: f.driveLink, withDestinationURL: outside)
        f.assertRejected(message)
    }

    func testExecutableMustStayOnCIncludingThroughParentLinks() throws {
        let f = try Fixture(), fm = FileManager.default
        for path in ["Z:/test.exe", "relative.exe", "C:relative.exe", "C:/../test.exe", "C:/./test.exe",
                     "C:/file:stream.exe", "C:/bad\0name.exe", "C:/test.cmd"] {
            f.assertRejected(#"Expected an absolute path to an executable on C:\"#, path: path)
        }
        let outside = f.workspace.appendingPathComponent("home/outside.exe")
        f.sandbox.write("probe", to: outside)
        try fm.createSymbolicLink(at: f.drive.appendingPathComponent("link.exe"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: f.drive.appendingPathComponent("linked"),
                                  withDestinationURL: outside.deletingLastPathComponent())
        f.assertRejected("Unexpected KMDF workspace file or link: link.exe", path: "C:/link.exe")
        f.assertRejected("Unexpected KMDF workspace file or link: outside.exe", path: "C:/linked/outside.exe")
    }

    func testRegistrationDriftIncludingImagePathValueType() throws {
        let f = try Fixture()
        for (from, to) in [(#""Service"="Wdf01000""#, #""Service"="Other""#), ("dword:00000001", "dword:00000010"),
                           ("dword:00000003", "dword:00000002"), ("Wdf01000.sys", "other.sys"), ("str(2):", "")] {
            f.sandbox.write(Fixture.registry.replacingOccurrences(of: from, with: to), to: f.hive)
            f.assertRejected("KMDF service or version mapping has changed", context: from)
        }
    }
}
