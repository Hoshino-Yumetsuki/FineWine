// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXWinetricksTests: XCTestCase {
    private let box = Sandbox()
    private let wine = RecordingRunner()
    private let feature = "fex.winetricks-settings.v1"
    private let id = RuntimeStore.fexRunnerID

    private func fixture(features: [String]? = nil, script: (String) -> String = { $0 }) throws
        -> (PrefixService, Prefix, FakeRunner) {
        let hello = RunnerHello(protocol: 1, runner: id, features: features ?? ["fex.darwin.v1", feature])
        let fake = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        let body = FakeRunner.script.replacingOccurrences(of: #"if [ "$target" = "Windows 11" ]"#, with: #"if [ "$target" = "x64" ]"#)
        box.write(script(body), to: fake.executable)
        fake.install(in: box, id: id)
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil)
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store)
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

    func testOnlyFixedGuestRegistryArgumentsNoShellOrFolderGrants() async throws {
        let (service, prefix, fake) = try fixture()
        let log = service.logFile(for: prefix, name: "Winetricks")
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let old = try Data(contentsOf: metadata)
        try await service.installWinetricks(["fontsmooth=bgr"], in: prefix, log: log)
        let calls = fake.calls("launch")
        XCTAssertEqual(calls.count, 3)
        let edits = [("FontSmoothingOrientation", "REG_DWORD", "0"), ("FontSmoothingType", "REG_DWORD", "2"),
                     ("FontSmoothing", "REG_SZ", "2")]
        for (call, edit) in zip(calls, edits) {
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(#"C:\windows\system32\reg.exe"#), arguments: ["add", #"HKCU\Control Panel\Desktop"#,
                    "/v", edit.0, "/t", edit.1, "/d", edit.2, "/f"], result: result))
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        }
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.directory.appendingPathComponent("winetricks.log").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty && fake.calls("run-file").isEmpty)
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("fontsmooth=bgr"))
        XCTAssertEqual(text.components(separatedBy: "reg.exe add").count, 4)
        XCTAssertFalse(text.contains("--share-downloads"))
    }

    func testRejectsUnknownConflictingOrInjectedVerbsBeforeGuestStartup() async throws {
        let (service, prefix, fake) = try fixture()
        let log = service.logFile(for: prefix, name: "Refuse")
        let invalid: [Set<String>] = [[], ["fontsmooth=off"], ["corefonts"], ["--unattended"], ["fontsmooth=gray\n"],
                                       ["fontsmooth=gray; touch"], ["fontsmooth=rgb", "fontsmooth=gray"], ["fontsmooth=bgr", "external"]]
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
        let original = try String(contentsOf: fake.executable, encoding: .utf8)
        box.write(original.replacingOccurrences(of: #""running":[]"#, with: #""running":[{"launch":"one","name":"active"}]"#), to: fake.executable)
        await refuse { try await service.installWinetricks(["fontsmooth=gray"], in: prefix, log: log) }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testZeroHostStatusWithUnknownGuestExitStopsTheBatch() async throws {
        let (service, prefix, fake) = try fixture { $0.replacingOccurrences(of: "write_result exited 0", with: "write_result exited null") }
        let log = service.logFile(for: prefix, name: "Unknown")
        await refuse { try await service.installWinetricks(["fontsmooth=rgb"], in: prefix, log: log) }
        XCTAssertEqual(fake.calls("launch").count, 1)
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
    }

    func testNativeWineCatalogStillUsesItsActualScriptAndConflicts() throws {
        let prefix = Prefix(metadata: PrefixMetadata(name: "Standard"), directory: box.root)
        let catalog = WinetricksCatalog(script: "w_metadata fontsmooth=disable settings\nw_metadata fontsmooth=rgb settings\nw_metadata corefonts fonts", prefix: prefix)
        XCTAssertFalse(catalog.offlineSettings)
        XCTAssertEqual(catalog.verbs.count, 3)
        XCTAssertThrowsError(try catalog.selection(["fontsmooth=disable", "fontsmooth=rgb"]))
        XCTAssertEqual(try catalog.selection(["corefonts"]).map(\.id), ["corefonts"])
    }
}

extension DarwinFEXWinetricksTests {
    /// Opt-in: use the packaged supervisor, real guest registry and a new HOME for
    /// every test. Each query starts a separate process after wineserver exited.
    func testPackagedRunnerPersistsAllFourModesInGuestHKCU() async throws {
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
        let cases = [("bgr", "2", "0x2", "0x0"), ("rgb", "2", "0x2", "0x1"),
                     ("disable", "0", "0x2", "0x1"), ("gray", "2", "0x1", "0x1")]
        for (mode, enabled, type, orientation) in cases {
            let log = service.logFile(for: prefix, name: "Winetricks \(mode)")
            try await service.installWinetricks(["fontsmooth=" + mode], in: prefix, log: log)
            let result = service.runnerResultFile(forLog: log)
            let arguments = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                program: .path(DarwinFEXWinetricks.executable), arguments: ["query", DarwinFEXWinetricks.desktop], result: result)
            let output = try client.query(arguments, in: prefix.directory, timeout: 180)
            XCTAssertFalse(output.timedOut)
            XCTAssertEqual(output.status, 0)
            XCTAssertEqual(RunnerResult.read(from: result)?.exitCode, 0)
            let rows = String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map {
                $0.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            XCTAssertTrue(rows.contains(["FontSmoothing", "REG_SZ", enabled]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingType", "REG_DWORD", type]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingOrientation", "REG_DWORD", orientation]), mode)
        }
        XCTAssertTrue(try client.running(prefix: prefix.directory).isEmpty)
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(fm.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty)
    }
}
