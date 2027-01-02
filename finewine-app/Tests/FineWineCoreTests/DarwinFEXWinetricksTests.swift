// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXWinetricksTests: XCTestCase {
    private let box = Sandbox()
    private let wine = RecordingRunner()
    private let feature = "fex.winetricks-settings.v1"
    private let mesa = "fex.mesa-graphics.v1"
    private let id = RuntimeStore.fexRunnerID

    private func fixture(features: [String]? = nil) throws -> (PrefixService, Prefix, FakeRunner) {
        let hello = RunnerHello(protocol: 1, runner: id, features: features ?? ["fex.darwin.v1", feature])
        let fake = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        // Reuse FakeRunner's registration and call log, but don't execute its
        // shell stub. Record the argv and reply without interpreting guest args.
        box.write(#"{"running":[]}"#, to: fake.root.appendingPathComponent("running.json"))
        box.write(#"{"protocol":1,"status":"exited","exitCode":0}"#, to: fake.root.appendingPathComponent("launch.json"))
        box.write(#"""
        #!/usr/bin/python3 -IB
        import sys
        from pathlib import Path
        root = Path(__file__).resolve().parents[2]
        args = sys.argv[1:]
        with (root / 'calls.log').open('a') as calls:
            print('\x1f'.join(args) + '\x1f', file=calls)
        if args[0] in ('hello', 'targets', 'running'):
            print((root / (args[0] + '.json')).read_text())
        elif args[0] == 'check' and args[-2:] == ['--target', 'x64']:
            print('{"ok":true}')
        elif args[0] == 'launch' and args[-2] == '--result':
            with Path(args[-1]).open('xb') as dest:
                dest.write((root / 'launch.json').read_bytes())
        else:
            sys.exit(127)
        """#, to: fake.executable)
        fake.install(in: box, id: id)
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store, volumes: FakeVolumes())
        let prefix = try service.createPrefix(name: "Offline settings", runtime: XCTUnwrap(store.runtime(id: id)), runnerTarget: "x64")
        return (service, prefix, fake)
    }

    private func refuse(_ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected refusal", file: file, line: line) } catch { }
    }

    func testSettingsOnlyCatalogNeverUsesScriptOrDetectsFilesInMetadata() async throws {
        let (service, prefix, fake) = try fixture()
        box.write("fontsmooth=gray", to: prefix.directory.appendingPathComponent("winetricks.log"))
        let catalog = try await service.winetricksCatalog(in: prefix)
        XCTAssertTrue(catalog.offlineSettings)
        XCTAssertEqual(catalog.verbs.map(\.id), ["fontsmooth=disable", "fontsmooth=gray", "fontsmooth=rgb", "fontsmooth=bgr"])
        XCTAssertTrue(catalog.verbs.allSatisfy { $0.category == .settings && !$0.manualDownload && !$0.title.isEmpty })
        XCTAssertEqual(catalog.rows(in: .settings, search: "RGB", sort: .name, ascending: true).map(\.id), ["fontsmooth=rgb"])
        XCTAssertTrue(catalog.rows(in: .dlls, search: "", sort: .name, ascending: false).isEmpty)
        XCTAssertTrue(catalog.rows(in: .fonts, search: "", sort: .name, ascending: false).isEmpty)
        XCTAssertNotNil(catalog.conflict(for: ["fontsmooth=gray", "fontsmooth=rgb"]))
        let refreshed = await catalog.refreshed(in: prefix)
        XCTAssertTrue(refreshed.installed.isEmpty)
        XCTAssertThrowsError(try service.winetricksPlan(["fontsmooth=gray"], in: prefix, catalog: catalog, script: fake.executable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertTrue(fake.calls("launch").isEmpty)
    }

    func testWineD3DAndFontChoicesShareTheCatalogButNotASetting() throws {
        let catalog = WinetricksCatalog(fexWineD3D: true)
        let choices = catalog.rows(in: .settings, search: "csmt", sort: .name, ascending: true)
        XCTAssertEqual(choices.map(\.id), ["csmt=off", "csmt=on"])
        XCTAssertEqual(catalog.verbs.filter(\.wineD3D).map(\.id), choices.map(\.id))
        XCTAssertTrue(catalog.verbs.allSatisfy { $0.category == .settings && !$0.manualDownload })
        let off = try XCTUnwrap(choices.first)
        let on = try XCTUnwrap(choices.last)
        let rgb = try XCTUnwrap(catalog.verbs.first { $0.id == "fontsmooth=rgb" })
        let combined = catalog.checking([on], in: ["fontsmooth=gray", "csmt=off"])
        XCTAssertEqual(combined, ["fontsmooth=gray", "csmt=on"])
        XCTAssertEqual(catalog.checking([rgb], in: combined), ["fontsmooth=rgb", "csmt=on"])
        XCTAssertEqual(try catalog.selection(catalog.checking([off, rgb], in: combined)).map(\.id), ["fontsmooth=rgb", "csmt=off"])
        XCTAssertNotNil(catalog.conflict(for: catalog.checking(choices, in: combined)))
        XCTAssertThrowsError(try catalog.selection(["csmt=off", "csmt=on", "fontsmooth=gray"]))
        XCTAssertThrowsError(try WinetricksCatalog(fexWineD3D: false).selection(combined))
    }

    func testWineD3DReceiptIsRequiredAgainBeforeAnyPartOfACombination() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let catalog = try await service.winetricksCatalog(in: prefix)
        let names: Set<String> = ["fontsmooth=gray", "csmt=on"]
        XCTAssertEqual(try catalog.selection(names).map(\.id), ["fontsmooth=gray", "csmt=on"])
        box.write(#"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.winetricks-settings.v1","fex.mesa-graphics.v10"]}"#,
                  to: fake.root.appendingPathComponent("hello.json"))
        let log = service.logFile(for: prefix, name: "Stale")
        await refuse { try await service.installWinetricks(names, in: prefix, log: log) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertTrue(fake.calls("launch").isEmpty && wine.started.isEmpty && wine.ran.isEmpty)
        let current = try await service.winetricksCatalog(in: prefix)
        XCTAssertFalse(current.verbs.contains(where: \.wineD3D))
        XCTAssertNoThrow(try current.selection(["fontsmooth=gray"]))
    }

    func testOnlyFixedGuestRegistryArgumentsNoShellOrFolderGrants() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let log = service.logFile(for: prefix, name: "Winetricks")
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let old = try Data(contentsOf: metadata)
        try await service.installWinetricks(["csmt=on", "fontsmooth=bgr"], in: prefix, log: log)
        let calls = fake.calls("launch")
        let desktop = #"HKCU\Control Panel\Desktop"#
        let edits = [(desktop, "FontSmoothingOrientation", "REG_DWORD", "0"), (desktop, "FontSmoothingType", "REG_DWORD", "2"),
                     (desktop, "FontSmoothing", "REG_SZ", "2"), (#"HKCU\Software\Wine\Direct3D"#, "csmt", "REG_DWORD", "1")]
        XCTAssertEqual(calls.count, edits.count)
        XCTAssertEqual(Set(calls.compactMap(\.last)).count, edits.count)
        for (call, edit) in zip(calls, edits) {
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(#"C:\windows\system32\reg.exe"#), arguments: ["add", edit.0,
                    "/v", edit.1, "/t", edit.2, "/d", edit.3, "/f"], result: result))
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        }
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.directory.appendingPathComponent("winetricks.log").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty && fake.calls("run-file").isEmpty)
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("fontsmooth=bgr csmt=on"))
        XCTAssertEqual(text.components(separatedBy: "reg.exe add").count, edits.count + 1)
        XCTAssertFalse(text.contains("--share-downloads"))
    }

    func testCSMTAloneChangesJustTheWineD3DDWord() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        for (name, value) in [("csmt=on", "1"), ("csmt=off", "0")] {
            let log = service.logFile(for: prefix, name: name)
            try await service.installWinetricks([name], in: prefix, log: log)
            let call = try XCTUnwrap(fake.calls("launch").last)
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(#"C:\windows\system32\reg.exe"#), arguments: ["add", #"HKCU\Software\Wine\Direct3D"#,
                    "/v", "csmt", "/t", "REG_DWORD", "/d", value, "/f"], result: result))
        }
        XCTAssertEqual(fake.calls("launch").count, 2)
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
    }

    func testRejectsUnknownConflictingOrInjectedVerbsBeforeGuestStartup() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let log = service.logFile(for: prefix, name: "Refuse")
        let invalid: [Set<String>] = [[], ["fontsmooth=off"], ["corefonts"], ["--unattended"], ["fontsmooth=gray\n"],
                                       ["fontsmooth=gray; touch"], ["fontsmooth=rgb", "fontsmooth=gray"], ["fontsmooth=bgr", "external"],
                                       ["csmt=off", "csmt=on"], ["csmt=1"], ["csmt=on\n"], ["csmt=on /f"], ["csmt=on;cmd"],
                                       ["fontsmooth=bgr", "csmt=off", "d3dx9"], ["csmt=on", "sandbox"]]
        for names in invalid { await refuse { try await service.installWinetricks(names, in: prefix, log: log) } }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testCatalogReceiptIsRecheckedAndDoesNotFallBackToHostWine() async throws {
        let (service, prefix, fake) = try fixture()
        _ = try await service.winetricksCatalog(in: prefix)
        box.write(#"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.registry.v1","fex.winetricks-settings.v10"]}"#,
                  to: fake.root.appendingPathComponent("hello.json"))
        await refuse { try await service.installWinetricks(["fontsmooth=gray"], in: prefix, log: service.logFile(for: prefix, name: "Offline")) }
        await refuse { _ = try await service.winetricksCatalog(in: prefix) }
        XCTAssertTrue(fake.calls("launch").isEmpty && wine.started.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
    }

    func testBusyWrongTargetStaleMetadataAndLogRedirectionFailClosed() async throws {
        let (service, prefix, fake) = try fixture()
        let log = service.logFile(for: prefix, name: "Refuse")
        let outside = box.root.appendingPathComponent("outside.log")
        box.write("keep", to: outside)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: outside)
        await refuse { try await service.installWinetricks(["fontsmooth=gray"], in: prefix, log: log) }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        try FileManager.default.removeItem(at: log)
        var stale = prefix
        stale.metadata.name = "Different"
        await refuse { try await service.installWinetricks(["fontsmooth=gray"], in: stale, log: log) }
        stale.metadata.runnerTarget = "arm64"
        await refuse { _ = try await service.winetricksCatalog(in: stale) }
        box.write(#"{"running":[{"launch":"one","name":"active"}]}"#, to: fake.root.appendingPathComponent("running.json"))
        await refuse { try await service.installWinetricks(["fontsmooth=gray"], in: prefix, log: log) }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testZeroHostStatusWithUnknownGuestExitStopsTheBatch() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        box.write(#"{"protocol":1,"status":"exited","exitCode":null}"#, to: fake.root.appendingPathComponent("launch.json"))
        let log = service.logFile(for: prefix, name: "Unknown")
        await refuse { try await service.installWinetricks(["fontsmooth=disable", "csmt=off"], in: prefix, log: log) }
        XCTAssertEqual(fake.calls("launch").count, 1)
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
    }

    func testNativeWineCatalogUsesScriptMetadataAndTheSameFamilyConflicts() throws {
        let prefix = Prefix(metadata: PrefixMetadata(name: "Standard"), directory: box.root)
        let catalog = WinetricksCatalog(script: """
        w_metadata fontsmooth=disable settings
        w_metadata fontsmooth=rgb settings
        w_metadata csmt=off settings
        w_metadata csmt=on settings
        load_csmt()
        {
            winetricks_set_wined3d_var csmt
        }
        w_metadata corefonts fonts
        """, prefix: prefix)
        XCTAssertFalse(catalog.offlineSettings)
        let choices = catalog.verbs.filter(\.wineD3D)
        XCTAssertEqual(choices.map(\.id), ["csmt=off", "csmt=on"])
        let conflict = catalog.checking([try XCTUnwrap(choices.last)], in: ["csmt=off"])
        XCTAssertThrowsError(try catalog.selection(conflict))
        XCTAssertThrowsError(try catalog.selection(["fontsmooth=disable", "fontsmooth=rgb"]))
        XCTAssertEqual(try catalog.selection(["corefonts", "csmt=on", "fontsmooth=rgb"]).map(\.id), ["fontsmooth=rgb", "csmt=on", "corefonts"])
        XCTAssertThrowsError(try catalog.selection(["fontsmooth=gray"]))
    }
}

extension DarwinFEXWinetricksTests {
    /// Opt-in: use the packaged supervisor, real guest registry and a new HOME for
    /// every test. Each query starts a separate process after wineserver exited.
    func testPackagedRunnerPersistsFontModesAndCSMTInGuestHKCU() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FINEWINE_RUN_FEX_WINETRICKS_TESTS"] == "1", let path = env["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_WINETRICKS_TESTS=1 and FINEWINE_TEST_FEX_X64 for the offline guest test")
        }
        let input = URL(fileURLWithPath: path)
        let runtimeRoot = input.lastPathComponent == RuntimeStore.manifestName ? input.deletingLastPathComponent() : input
        var manifest = try XCTUnwrap(RuntimeStore.readManifest(in: runtimeRoot))
        guard manifest.id == id, manifest.formatVersion == 3, manifest.isRunner, manifest.runnerProtocol == 1,
              manifest.runner == "runner.py", manifest.declaredWineKeys.isEmpty else { throw FineWineError("Not a Darwin FEX package") }
        let proxy = box.root.appendingPathComponent("runner", isDirectory: true)
        let wrapper = proxy.appendingPathComponent("runner.py")
        let fm = FileManager.default
        try fm.createDirectory(at: proxy.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: proxy.appendingPathComponent("packaged"), withDestinationURL: runtimeRoot.appendingPathComponent("runner.py"))
        box.write(#"""
        #!/usr/bin/python3 -IB
        import os, sys
        home = os.path.dirname(os.path.realpath(__file__))
        runner = os.path.join(home, 'packaged')
        os.execve(runner, [runner, *sys.argv[1:]], dict(HOME=home, TMPDIR=home+'/tmp', PATH='/usr/bin:/bin', LANG='en_US.UTF-8'))
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        manifest.root = proxy.path
        try JSONEncoder().encode(manifest).write(to: proxy.appendingPathComponent(RuntimeStore.manifestName))
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        try store.addExternal(proxy)
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store, volumes: FakeVolumes())
        let runtime = try XCTUnwrap(store.runtime(id: id))
        let client = try XCTUnwrap(runtime.runnerClient)
        guard client.executable.path == wrapper.path else { throw FineWineError("Expected the sandbox runner") }
        let prefix = try service.createPrefix(name: "Guest Winetricks", runtime: runtime, runnerTarget: RuntimeStore.fexTarget)
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let old = try Data(contentsOf: metadata)
        let catalog = try await service.winetricksCatalog(in: prefix)
        XCTAssertTrue(catalog.offlineSettings)
        XCTAssertEqual(catalog.verbs.filter(\.wineD3D).map(\.id), ["csmt=off", "csmt=on"])
        func query(_ key: String) throws -> [[String]] {
            let result = service.runnerResultFile(forLog: service.logFile(for: prefix, name: UUID().uuidString))
            let arguments = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                program: .path(DarwinFEXWinetricks.executable), arguments: ["query", key], result: result)
            let output = try client.query(arguments, in: prefix.directory, timeout: 180)
            XCTAssertFalse(output.timedOut)
            XCTAssertEqual(output.status, 0)
            XCTAssertEqual(RunnerResult.read(from: result)?.exitCode, 0)
            return String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map {
                $0.split(whereSeparator: \.isWhitespace).map(String.init)
            }
        }
        let cases = [("bgr", "2", "0x2", "0x0", "on"), ("rgb", "2", "0x2", "0x1", nil),
                     ("disable", "0", "0x2", "0x1", "off"), ("gray", "2", "0x1", "0x1", nil)]
        for (mode, enabled, type, orientation, csmt) in cases {
            let log = service.logFile(for: prefix, name: "Winetricks \(mode)")
            var names: Set<String> = ["fontsmooth=" + mode]
            if let csmt { names.insert("csmt=" + csmt) }
            try await service.installWinetricks(names, in: prefix, log: log)
            let rows = try query(#"HKCU\Control Panel\Desktop"#)
            XCTAssertTrue(rows.contains(["FontSmoothing", "REG_SZ", enabled]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingType", "REG_DWORD", type]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingOrientation", "REG_DWORD", orientation]), mode)
            if let csmt {
                let direct3D = try query(#"HKCU\Software\Wine\Direct3D"#)
                XCTAssertTrue(direct3D.contains(["csmt", "REG_DWORD", csmt == "on" ? "0x1" : "0x0"]), csmt)
            }
        }
        XCTAssertTrue(try client.running(prefix: prefix.directory).isEmpty)
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(fm.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty)
    }
}
