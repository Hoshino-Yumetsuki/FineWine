import XCTest
@testable import FineWineCore

final class BundledFEXTests: XCTestCase {
    private let id = "fex-darwin-x64"
    private let arm = RuntimeManifest(id: "finewine-arm", name: "Wine", version: "1", wineVersion: "12")
    private let fm = FileManager.default
    private var sandbox: Sandbox!
    private var app: URL { sandbox.root.appendingPathComponent("Test App.app", isDirectory: true) }
    private var resources: URL { app.appendingPathComponent("Contents/Resources", isDirectory: true) }
    private var wine: URL { resources.appendingPathComponent("Runtime", isDirectory: true) }
    private var fex: URL { resources.appendingPathComponent("Runners/\(id)", isDirectory: true) }
    private var store: RuntimeStore { RuntimeStore(paths: sandbox.paths, bundledRoot: wine, volumes: FakeVolumes()) }
    private var manifest: [String: Any] {
        ["formatVersion": 3, "kind": "runner", "id": id, "runnerProtocol": 1,
         "runner": "runner.py", "root": "/old/build/that/no/longer/exists"]
    }

    override func setUp() {
        super.setUp()
        sandbox = Sandbox()
        sandbox.makeRuntime(at: wine, manifest: arm)
    }

    override func tearDown() {
        sandbox = nil
        super.tearDown()
    }

    private func install(_ fields: [String: Any], in folder: URL, helloID: String = "fex-darwin-x64",
                         target: String = "x64") throws {
        sandbox.write(try JSONSerialization.data(withJSONObject: fields), to: folder.appendingPathComponent("runtime.json"))
        let file = folder.appendingPathComponent("runner.py")
        sandbox.write("""
        #!/bin/sh
        case "$1" in
          hello) echo '{"protocol":1,"runner":"\(helloID)","features":["fex.darwin.v1"]}' ;;
          targets) echo '{"targets":[{"id":"\(target)","name":"x64"}]}' ;;
          *) exit 2 ;;
        esac
        """, to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    func testBothRuntimesAndDedicatedPrefix() throws {
        try install(manifest, in: fex)
        let runtimes = store.list()
        XCTAssertEqual(runtimes.map(\.id), [arm.id, id])
        XCTAssertEqual(store.bundled?.id, arm.id)
        let runner = try XCTUnwrap(store.runtime(id: id))
        XCTAssertEqual(runner.kind, .bundled)
        XCTAssertTrue(runner.isRunner)
        XCTAssertEqual(runner.root.path, fex.path)
        XCTAssertEqual(runner.manifest.root, fex.path)
        XCTAssertTrue(runner.isUsable)
        XCTAssertThrowsError(try store.move(runtime: runner, to: sandbox.root.appendingPathComponent("moved")))
        let recorder = RecordingRunner()
        let service = PrefixService(paths: sandbox.paths, runner: recorder, runtimes: store)
        XCTAssertEqual(try service.runnerTargets(for: runner).map(\.id), ["x64"])
        let prefix = try service.createPrefix(name: "X64", runtime: runner, runnerTarget: "x64")
        XCTAssertEqual(try service.runnerSetup(for: prefix)?.target, "x64")
        XCTAssertThrowsError(try service.planner(for: prefix))
        XCTAssertFalse(fm.fileExists(atPath: prefix.driveC.path))
        XCTAssertTrue(recorder.ran.isEmpty && recorder.started.isEmpty)
        for oldID in [nil, "finewine-previous"] as [String?] {
            let old = Prefix(metadata: PrefixMetadata(name: "Old", runtimeID: oldID), directory: sandbox.root)
            XCTAssertEqual(try service.runtime(for: old).id, arm.id)
            XCTAssertEqual(Array(runtimes.reversed()).runtime(forPrefixRuntimeID: oldID)?.id, arm.id)
        }
    }

    func testRelocatesOnlyTheBundledCopyWithoutRewritingIt() throws {
        try install(manifest, in: fex)
        let bytes = try Data(contentsOf: fex.appendingPathComponent("runtime.json"))
        let moved = sandbox.root.appendingPathComponent("移动后.app", isDirectory: true)
        try fm.moveItem(at: app, to: moved)
        let root = moved.appendingPathComponent("Contents/Resources/Runtime")
        let next = RuntimeStore(paths: sandbox.paths, bundledRoot: root, volumes: FakeVolumes())
        XCTAssertNil(store.runtime(id: id))
        let runner = try XCTUnwrap(next.runtime(id: id))
        XCTAssertEqual(runner.runnerExecutable?.path, moved.appendingPathComponent("Contents/Resources/Runners/\(id)/runner.py").path)
        XCTAssertTrue(runner.isUsable)
        XCTAssertEqual(try Data(contentsOf: runner.folder.appendingPathComponent("runtime.json")), bytes)
        var portable = manifest
        portable.removeValue(forKey: "root")
        try install(portable, in: runner.folder)
        XCTAssertEqual(next.runtime(id: id)?.manifest.root, runner.folder.path)
        XCTAssertThrowsError(try next.addExternal(runner.folder), "external runners still require root")
    }

    func testDoesNotProbeAStillLiveBuildRootOrRunHelloWhenListing() throws {
        let build = sandbox.root.appendingPathComponent("Old Build", isDirectory: true)
        var fields = manifest
        fields["root"] = build.path
        try install(fields, in: build)
        try install(fields, in: fex)
        let marker = sandbox.root.appendingPathComponent("hello-called")
        let file = fex.appendingPathComponent("runner.py")
        sandbox.write("#!/bin/sh\n: > '\(marker.path)'\nexit 1\n", to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let runner = try XCTUnwrap(store.runtime(id: id))
        XCTAssertEqual(runner.runnerExecutable?.path, file.path)
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
        XCTAssertFalse(runner.isUsable)
        XCTAssertTrue(fm.fileExists(atPath: marker.path))
    }

    func testOnlyTheFixedBundleLayoutIsSearched() throws {
        try install(manifest, in: resources.appendingPathComponent("Runners/Other"))
        XCTAssertNil(store.runtime(id: id))
        try install(manifest, in: fex)
        XCTAssertNil(RuntimeStore(paths: sandbox.paths, bundledRoot: nil, volumes: FakeVolumes()).runtime(id: id))
        for path in ["scratch/Runtime", "Resources/Runtime", "plain/Contents/Resources/Runtime",
                     "Other.app/Contents/Resources/NotRuntime"] {
            let root = sandbox.root.appendingPathComponent(path, isDirectory: true)
            sandbox.makeRuntime(at: root, manifest: arm)
            try install(manifest, in: root.deletingLastPathComponent().appendingPathComponent("Runners/\(id)"))
            let other = RuntimeStore(paths: sandbox.paths, bundledRoot: root, volumes: FakeVolumes())
            XCTAssertEqual(other.list().map(\.id), [arm.id], path)
        }
    }

    func testRefusesRedirectsAndNonExecutableRunner() throws {
        try install(manifest, in: fex)
        let runner = fex.appendingPathComponent("runner.py")
        for path in [runner, fex.appendingPathComponent("runtime.json"), fex, resources.appendingPathComponent("Runners"),
                     wine.appendingPathComponent("runtime.json"), wine, resources, app.appendingPathComponent("Contents"), app] {
            let moved = sandbox.root.appendingPathComponent("redirect")
            try fm.moveItem(at: path, to: moved)
            try fm.createSymbolicLink(at: path, withDestinationURL: moved)
            XCTAssertNil(store.runtime(id: id), path.path)
            try fm.removeItem(at: path)
            try fm.moveItem(at: moved, to: path)
        }
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: runner.path)
        XCTAssertNil(store.runtime(id: id))
        try fm.removeItem(at: runner)
        try fm.createDirectory(at: runner, withIntermediateDirectories: false)
        XCTAssertNil(store.runtime(id: id))
    }

    func testWrongManifestOrHelloDoesNotQualify() throws {
        for (field, value) in [("formatVersion", 2), ("formatVersion", 4), ("id", "other"), ("kind", "wine"),
                               ("runnerProtocol", 2), ("runner", "./runner.py"), ("runner", "../runner.py"),
                               ("runner", "other"), ("loader", "wine"), ("graphics", [:]),
                               ("capabilities", ["dlss"])] as [(String, Any)] {
            var bad = manifest
            bad[field] = value
            try install(bad, in: fex)
            XCTAssertEqual(store.list().map(\.id), [arm.id], field)
        }
        try install(manifest, in: fex, helloID: "other")
        XCTAssertFalse(try XCTUnwrap(store.runtime(id: id)).isUsable)
        sandbox.write("{", to: fex.appendingPathComponent("runtime.json"))
        XCTAssertEqual(store.list().map(\.id), [arm.id])
    }

    func testReadableRegisteredManifestWinsEvenWithoutExecutable() throws {
        try install(manifest, in: fex)
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"fex-darwin-x64"}"#)
        sandbox.write(fake.manifestJSON(id: id), to: fake.root.appendingPathComponent("runtime.json"))
        try store.addExternal(fake.root)
        XCTAssertEqual(store.runtime(id: id)?.folder.path, fake.root.standardizedFileURL.path)
        fake.install(in: sandbox, id: id)
        XCTAssertEqual(store.list().filter { $0.id == id }.map(\.kind), [.managed])
        try fm.removeItem(at: fake.executable)
        XCTAssertEqual(store.runtime(id: id)?.kind, .managed)
        try store.removeManaged(id: id)
        XCTAssertEqual(store.runtime(id: id)?.kind, .external)
        XCTAssertFalse(try XCTUnwrap(store.runtime(id: id)).isUsable)
        try store.removeExternal(fake.root)
        XCTAssertEqual(store.runtime(id: id)?.kind, .bundled)
    }

    func testOfflineExternalPathLosesItsManifestIDUntilRemounted() throws {
        try install(manifest, in: fex)
        let external = sandbox.root.appendingPathComponent("External", isDirectory: true)
        var fields = manifest
        fields["root"] = external.path
        try install(fields, in: external)
        let registeredPath = try store.addExternal(external).folder.path
        let registration = try Data(contentsOf: sandbox.paths.externalRuntimes)
        XCTAssertEqual(store.runtime(id: id)?.kind, .external)

        let offline = sandbox.root.appendingPathComponent("Offline")
        try fm.moveItem(at: external, to: offline)
        let listed = store.list()
        XCTAssertEqual(listed.filter { $0.id == id }.map(\.kind), [.bundled])
        XCTAssertEqual(listed.first { $0.kind == .external }?.id, "external:" + registeredPath)
        XCTAssertEqual(store.externalPaths(), [registeredPath])

        try fm.moveItem(at: offline, to: external)
        XCTAssertEqual(store.list().filter { $0.id == id }.map(\.kind), [.external])
        XCTAssertEqual(try Data(contentsOf: sandbox.paths.externalRuntimes), registration)
    }

    func testMountedVolumeNeedsExplicitFEXRegistration() throws {
        let volumes = FakeVolumes()
        let volume = VolumeInfo(root: sandbox.root.appendingPathComponent("Drive"), uuid: "disk", name: "Disk",
                                fileSystem: "apfs", isInternal: false)
        volumes.list = [volume]
        let mounted = RuntimeStore.runtimesFolder(on: volume).appendingPathComponent(id)
        let fake = FakeRunner(in: sandbox, hello: #"{"protocol":1,"runner":"fex-darwin-x64"}"#)
        sandbox.write(fake.manifestJSON(id: id), to: mounted.appendingPathComponent("runtime.json"))
        let runtimeStore = RuntimeStore(paths: sandbox.paths, bundledRoot: wine, volumes: volumes)
        try install(manifest, in: fex)
        XCTAssertEqual(runtimeStore.runtime(id: id)?.kind, .bundled)
        XCTAssertTrue(fake.calls().isEmpty)
        try runtimeStore.addExternal(mounted)
        XCTAssertEqual(runtimeStore.list().filter { $0.id == id }.map(\.kind), [.external])
    }

    func testOnlyWineIsKeptAndOfferedOnUpgrade() throws {
        try install(manifest, in: fex)
        let runner = try XCTUnwrap(store.runtime(id: id))
        var current = try XCTUnwrap(store.bundled)
        current.manifest.built = "2026-12-02T00:00:00Z"
        var old = current
        old.kind = .managed
        old.manifest.id = "finewine-previous"
        old.manifest.built = "2026-12-01T00:00:00Z"
        let metadata = PrefixMetadata(name: "Old", runtimeID: old.id)
        XCTAssertEqual(RuntimeUpgrade.offer(for: metadata, among: [runner, current, old]), current)
        XCTAssertNil(RuntimeUpgrade.offer(for: metadata, among: [runner, old]))
        try install(manifest, in: wine)
        XCTAssertNil(store.bundled)
        XCTAssertNil(RuntimeStore.bundledManifest(ofApp: app))
        XCTAssertNil(try store.keepBuiltInRuntime(ofReplacedApp: app, newApp: sandbox.root.appendingPathComponent("Next.app")))
    }

    func testMissingOrWrongTargetNeverFallsBackToWine() throws {
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store)
        var prefix = Prefix(metadata: PrefixMetadata(name: "X64", runtimeID: id), directory: sandbox.root)
        XCTAssertNil(store.list().runtime(forPrefixRuntimeID: id))
        // Missing metadata must not reclassify a known runner as a broken Wine installation.
        XCTAssertTrue(service.isOnRunner(prefix))
        XCTAssertThrowsError(try service.runnerSetup(for: prefix))
        XCTAssertEqual(PrefixHealth().check(prefix, runtime: store.bundled).map(\.kind), [.runnerNotChecked])
        XCTAssertThrowsError(try service.runtime(for: prefix))
        prefix.metadata.runnerTarget = "x64"
        XCTAssertThrowsError(try service.runtime(for: prefix))
        try install(manifest, in: fex)
        let runner = try XCTUnwrap(store.runtime(id: id))
        prefix.metadata.runnerTarget = "other"
        XCTAssertThrowsError(try service.runnerSetup(for: prefix))
        XCTAssertThrowsError(try service.createPrefix(name: "Wrong", runtime: runner, runnerTarget: "other"))
        XCTAssertThrowsError(try service.createPrefix(name: "Missing", runtime: runner))
        try install(manifest, in: fex, target: "other")
        XCTAssertThrowsError(try service.createPrefix(name: "Not advertised", runtime: runner, runnerTarget: "x64"))
        XCTAssertTrue(service.prefixes.list().isEmpty)
    }

    func testRunnerAloneIsNotTheWineDefault() throws {
        try install(manifest, in: fex)
        let runner = try XCTUnwrap(store.runtime(id: id))
        try fm.removeItem(at: wine.appendingPathComponent("bin/wine"))
        XCTAssertNil(store.runtime(id: id), "an unusable Wine must not make FEX the default")
        try fm.removeItem(at: wine)
        XCTAssertNil(store.bundled)
        XCTAssertTrue(store.list().isEmpty, "the new-prefix picker defaults to the first usable entry")
        for oldID in [nil, "finewine-previous"] as [String?] {
            XCTAssertNil([runner].runtime(forPrefixRuntimeID: oldID))
            let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner(), runtimes: store)
            let prefix = Prefix(metadata: PrefixMetadata(name: "Old", runtimeID: oldID), directory: sandbox.root)
            XCTAssertThrowsError(try service.runtime(for: prefix))
        }
    }
}
