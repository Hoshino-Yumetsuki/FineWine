import XCTest
@testable import FineWineCore

/// FINEWINE_TEST_FEX_X64=/path/to/runtime.json swift test --package-path finewine-app --filter FEXRunnerTests
/// Set FINEWINE_RUN_FEX_X64_TESTS=1 to launch the architecture and driver probes.
/// Add FINEWINE_RUN_FEX_D3D12_TESTS=1 on an unlocked desktop for the visible D3D12 probe.
final class FEXRunnerTests: XCTestCase {
    private let id = "fex-darwin-x64"
    private let probes = [("architecture", "fex-x64-guest: PASS result=0"), ("driver", "OrchardFexProbe: PASS")]

    private var profile: SettingsProfile {
        var settings = PrefixSettings()
        settings.checkRewrittenCode = true
        settings.fastX87 = true
        settings.translateSingleBlocks = true
        return SettingsProfile(name: "FEX settings", settings: settings)
    }

    func testLaunchServicesHomeOverrideIsScopedToDarwinFEX() throws {
        let executable = URL(fileURLWithPath: "/usr/bin/false")
        let local = RunnerClient(executable: executable, runtimeID: id)
        let external = RunnerClient(executable: executable, runtimeID: "another-runner")
        let source = ["HOME": "/Users/account", "FINEWINE_HOME": "/Users/account/Private Lab/",
                      "WINEPREFIX": "/other", "FEXDARWIN_ROOT": "/other", "PATH": "/usr/bin"]
        let env = local.processEnvironment(from: source)
        XCTAssertEqual(env, ["HOME": "/Users/account/Private Lab", "PATH": "/usr/bin"])
        XCTAssertEqual(external.processEnvironment(from: source), RunnerClient.environment(from: source))
        for override in [nil, "", "relative"] as [String?] {
            var invalid = source
            invalid[FineWinePaths.homeOverrideVariable] = override
            XCTAssertEqual(local.processEnvironment(from: invalid), RunnerClient.environment(from: invalid))
        }
    }

    func testPerformanceSettingsStayInPrefixMetadata() throws {
        let sandbox = Sandbox()
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"\#(id)"}"#)
        fake.install(in: sandbox, id: id)
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: nil)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store)
        let runtime = try XCTUnwrap(store.runtime(id: id))
        let prefix = try service.createPrefix(name: "FEX", runtime: runtime, profile: profile, runnerTarget: "x64")
        let data = try Data(contentsOf: prefix.directory.appendingPathComponent(PrefixStore.metadataName))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let settings = try XCTUnwrap(metadata["settings"] as? [String: Any])
        for key in ["checkRewrittenCode", "fastX87", "translateSingleBlocks"] {
            XCTAssertEqual(settings[key] as? Bool, true, key)
        }

        let status = LockedBox<Int32?>(nil)
        let program = Program(name: "Probe", windowsPath: "", runnerKey: "architecture")
        try service.launch(program, in: prefix, onExit: { status.set($0) })
        XCTAssertTrue(waitUntil { status.get() != nil })
        XCTAssertEqual(status.get(), 0)
        let env = fake.environment(of: "launch")
        XCTAssertFalse(env.isEmpty)
        XCTAssertTrue(Set(env.keys).isSubset(of: RunnerClient.inheritedVariables))
    }

    func testExternalRunnerAndDedicatedPrefix() throws {
        try exercisePackage(launch: false)
    }

    func testLaunchArchitectureThenDriver() throws {
        guard ProcessInfo.processInfo.environment["FINEWINE_RUN_FEX_X64_TESTS"] == "1" else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_X64_TESTS=1 to run the packaged FEX probes")
        }
        #if arch(arm64)
        try exercisePackage(launch: true)
        #else
        throw XCTSkip("The Darwin probes require native arm64")
        #endif
    }

    // Isolate even hello (called during registration), running and stop. Never change
    // XCTest's process-wide HOME or the production RunnerClient environment allowlist.
    private func isolatedPackage(in sandbox: Sandbox) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_TEST_FEX_X64 to the real FEX runtime folder or its runtime.json")
        }
        let location = URL(fileURLWithPath: path).standardizedFileURL
        let folder = location.lastPathComponent == RuntimeStore.manifestName
            ? location.deletingLastPathComponent() : location
        var manifest = try XCTUnwrap(RuntimeStore.readManifest(in: folder), "Missing or invalid FEX runtime.json")
        guard manifest.id == id, manifest.formatVersion == 3, manifest.isRunner, manifest.runnerProtocol == 1,
              manifest.declaredWineKeys.isEmpty, manifest.root?.hasPrefix("/") == true else {
            throw FineWineError("Expected a format 3 fex-darwin-x64 runner using protocol 1")
        }
        let packaged = WineRuntime(manifest: manifest, root: folder, kind: .external)
        let executable = try XCTUnwrap(packaged.runnerExecutable)
        let proxy = sandbox.root.appendingPathComponent("External FEX", isDirectory: true)
        let wrapper = proxy.appendingPathComponent("runner")
        let fm = FileManager.default
        try fm.createDirectory(at: proxy.appendingPathComponent("home/tmp"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: proxy.appendingPathComponent("packaged"), withDestinationURL: executable)
        sandbox.write(#"""
        #!/bin/sh
        set -eu
        export HOME="${0%/*}/home"
        export TMPDIR="$HOME/tmp"
        exec "${0%/*}/packaged" "$@"
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        manifest.root = proxy.path
        manifest.runner = wrapper.lastPathComponent
        try JSONEncoder().encode(manifest).write(to: proxy.appendingPathComponent(RuntimeStore.manifestName))
        return proxy.standardizedFileURL
    }

    private func exercisePackage(launch: Bool) throws {
        let sandbox = Sandbox()
        let folder = try isolatedPackage(in: sandbox)
        let volumes = FakeVolumes()
        let wine = RecordingRunner()
        let fallback = RuntimeManifest(id: "fallback", name: "Wine", version: "1", wineVersion: "11")
        let bundled = sandbox.makeRuntime(manifest: fallback)
        let store = RuntimeStore(paths: sandbox.paths, bundledRoot: bundled, volumes: volumes)
        let service = PrefixService(paths: sandbox.paths, runner: wine, runtimes: store, volumes: volumes)

        // The sandbox holds only the proxy and a reference to the real package.
        try store.addExternal(folder)
        let runtime = try XCTUnwrap(store.runtime(id: id))
        XCTAssertEqual(runtime.kind, .external)
        XCTAssertEqual(runtime.folder.path, folder.path)
        guard let hello = runtime.runnerHello, hello.protocol == 1, hello.runner == id else {
            return XCTFail("Expected a protocol 1 hello from \(id)")
        }
        let targets = try service.runnerTargets(for: runtime)
        let target = try XCTUnwrap(targets.first { $0.id == "x64" && $0.isAvailable })
        let prefix = try service.createPrefix(name: "FEX x64", runtime: runtime, profile: profile, runnerTarget: target.id)
        XCTAssertTrue(service.isOnRunner(prefix))
        XCTAssertThrowsError(try service.planner(for: prefix))
        let setup = try XCTUnwrap(service.runnerSetup(for: prefix))
        XCTAssertEqual(setup.runtime.id, id)
        XCTAssertEqual(setup.client.executable, runtime.runnerExecutable)
        XCTAssertEqual(setup.target, "x64")
        let check = try setup.client.check(prefix: prefix.directory, target: setup.target)
        guard check.ok else { return XCTFail(check.reason ?? "runner check failed") }
        XCTAssertTrue(try setup.client.running(prefix: prefix.directory).isEmpty)

        let programs = try service.runnerPrograms(in: prefix)
        try service.addRunnerPrograms(programs, to: prefix)
        let saved = try XCTUnwrap(service.prefixes.prefix(id: prefix.id))
        XCTAssertEqual(saved.metadata.runtimeID, id)
        XCTAssertEqual(saved.metadata.runnerTarget, "x64")
        XCTAssertEqual(saved.metadata.settings, profile.settings)
        var selected = probes
        if ProcessInfo.processInfo.environment["FINEWINE_RUN_FEX_D3D12_TESTS"] == "1" {
            selected.append(("d3d12", "d3d12-clear: ok"))
        }
        for (key, marker) in selected {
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
            if launch {
                try runProbe(program, marker: marker, in: saved, service: service)
                XCTAssertTrue(try setup.client.running(prefix: saved.directory).isEmpty)
                let state = folder.appendingPathComponent("home/Library/Application Support/FineWine-FEX-Darwin")
                    .appendingPathComponent(saved.id.uuidString.lowercased())
                XCTAssertTrue(FileManager.default.fileExists(atPath: state.path), "Missing state under the test HOME")
            }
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

    private func runProbe(_ program: Program, marker: String, in prefix: Prefix, service: PrefixService) throws {
        let logs = service.logFile(for: prefix, name: program.name).deletingLastPathComponent()
        let fm = FileManager.default
        let before = Set((try? fm.contentsOfDirectory(atPath: logs.path)) ?? [])
        let ended = LockedBox<RunnerOutcome?>(nil)
        let status = LockedBox<Int32?>(nil)
        let pid = try service.launch(programID: program.id, in: prefix, runnerEvents: { event in
            if case .ended(let outcome, _) = event { ended.set(outcome) }
        }, onExit: { status.set($0) })
        XCTAssertGreaterThan(pid, 0)
        guard waitUntil(300, { status.get() != nil }) else {
            try service.forceShutDown(prefix)
            XCTAssertTrue(waitUntil(20) { status.get() != nil })
            throw FineWineError("Timed out waiting for \(program.name)")
        }
        let files = try fm.contentsOfDirectory(atPath: logs.path).filter { $0.hasSuffix(".log") && !before.contains($0) }
        XCTAssertEqual(files.count, 1)
        let log = logs.appendingPathComponent(try XCTUnwrap(files.first))
        let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
        let outcome = try XCTUnwrap(ended.get())
        let result = try XCTUnwrap(RunnerResult.read(from: service.runnerResultFile(forLog: log)))
        XCTAssertEqual(outcome.result, result)
        XCTAssertEqual(result.protocol, 1)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.exitCodeHex, "0x00000000")
        XCTAssertTrue(service.runningProgramNames(in: prefix).isEmpty)
        guard status.get() == 0, outcome.kind == .exited(0),
              text.split(whereSeparator: \.isNewline).contains(Substring(marker)) else {
            throw FineWineError("\(program.name) did not pass:\n\(text.suffix(2048))")
        }
    }
}
