import XCTest
@testable import FineWineCore

/// FINEWINE_TEST_FEX_X64=/path/to/runtime.json swift test --package-path finewine-app --filter FEXRunnerTests
/// Only the packaged runner's offline queries run. Launch arguments are built, never executed.
final class FEXRunnerTests: XCTestCase {
    func testExternalRunnerAndDedicatedPrefix() throws {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_TEST_FEX_X64 to the real FEX runtime folder or its runtime.json")
        }
        let location = URL(fileURLWithPath: path).standardizedFileURL
        let folder = location.lastPathComponent == RuntimeStore.manifestName
            ? location.deletingLastPathComponent() : location
        let id = "fex-linux-x64"
        let manifest = try XCTUnwrap(RuntimeStore.readManifest(in: folder), "Missing or invalid FEX runtime.json")
        guard manifest.id == id, manifest.formatVersion == 3, manifest.isRunner, manifest.runnerProtocol == 1 else {
            return XCTFail("Expected a format 3 fex-linux-x64 runner using protocol 1")
        }

        let sandbox = Sandbox()
        let volumes = FakeVolumes()
        let wine = RecordingRunner()
        let fallback = RuntimeManifest(id: "fallback", name: "Wine", version: "1", wineVersion: "11")
        let bundled = sandbox.makeRuntime(manifest: fallback)
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: bundled, volumes: volumes)
        let service = PrefixService(paths: sandbox.paths, runner: wine, runtimes: store, volumes: volumes)

        // Register only a reference in the sandbox, not a copy of the guest disk.
        try store.addExternal(folder)
        let runtime = try XCTUnwrap(store.runtime(id: id))
        XCTAssertEqual(runtime.kind, .external)
        XCTAssertEqual(runtime.folder.path, folder.path)
        XCTAssertEqual(runtime.runnerHello?.protocol, 1)
        XCTAssertEqual(runtime.runnerHello?.runner, id)
        let targets = try service.runnerTargets(for: runtime)
        let target = try XCTUnwrap(targets.first { $0.id == "x64" && $0.isAvailable })
        let prefix = try service.createPrefix(name: "FEX x64", runtime: runtime, runnerTarget: target.id)
        XCTAssertTrue(service.isOnRunner(prefix))
        XCTAssertThrowsError(try service.planner(for: prefix))
        let setup = try XCTUnwrap(service.runnerSetup(for: prefix))
        XCTAssertEqual(setup.runtime.id, id)
        XCTAssertEqual(setup.client.executable, runtime.runnerExecutable)
        XCTAssertEqual(setup.target, "x64")
        let check = try setup.client.check(prefix: prefix.directory, target: setup.target)
        XCTAssertTrue(check.ok, check.reason ?? "runner check failed")
        XCTAssertTrue(try setup.client.running(prefix: prefix.directory).isEmpty)

        let programs = try service.runnerPrograms(in: prefix)
        try service.addRunnerPrograms(programs, to: prefix)
        let saved = try XCTUnwrap(service.prefixes.prefix(id: prefix.id))
        XCTAssertEqual(saved.metadata.runtimeID, id)
        XCTAssertEqual(saved.metadata.runnerTarget, "x64")
        for key in ["architecture", "driver"] {
            let offered = try XCTUnwrap(programs.first { $0.key == key }, "Missing FEX program: \(key)")
            let program = try XCTUnwrap(saved.metadata.programs.first { $0.runnerKey == key })
            XCTAssertEqual(program.windowsPath, offered.path)
            let result = service.runnerResultFile(forLog: service.logFile(for: saved, name: program.name))
            let args = RunnerClient.launchArguments(prefix: saved.directory, target: setup.target,
                                                    program: .appKey(try XCTUnwrap(program.runnerKey)),
                                                    workingDirectory: program.workingDirectory,
                                                    arguments: program.arguments, result: result)
            XCTAssertEqual(args, ["launch", "--prefix", saved.directory.path, "--target", "x64",
                                  "--app-key", key, "--wait", "tree", "--result", result.path])
        }

        // Forget only the sandbox's registration. A usable bundled Wine must not take over.
        try store.removeExternal(folder)
        XCTAssertNil(store.runtime(id: id))
        XCTAssertTrue(try XCTUnwrap(store.bundled).isUsable)
        XCTAssertTrue(service.isOnRunner(saved))
        XCTAssertThrowsError(try service.runtime(for: saved)) { error in
            XCTAssertEqual((error as? FineWineError)?.message, tr("runner.err_runtime_gone", saved.name, id))
        }
        XCTAssertThrowsError(try service.runnerSetup(for: saved))
        XCTAssertEqual(saved.directory.deletingLastPathComponent().path, sandbox.paths.prefixes.path)
        for marker in ["drive_c", "dosdevices", "system.reg"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: saved.directory.appendingPathComponent(marker).path))
        }
        XCTAssertTrue(wine.ran.isEmpty && wine.started.isEmpty)
    }
}
