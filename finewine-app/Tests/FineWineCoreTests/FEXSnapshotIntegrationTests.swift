// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

/// FINEWINE_TEST_FEX_X64=/path/to/runtime.json FINEWINE_RUN_FEX_SNAPSHOT_TESTS=1 \
///   swift test --package-path finewine-app --filter FEXSnapshotIntegrationTests
final class FEXSnapshotIntegrationTests: XCTestCase {
    func testStoppedGuestRoundTripsFileAndHKCUIntoOriginalAndNewPrefix() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FINEWINE_RUN_FEX_SNAPSHOT_TESTS"] == "1" else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_SNAPSHOT_TESTS=1 to run the real FEX snapshot test")
        }
        guard let path = env["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_TEST_FEX_X64 to the FEX runtime folder or its runtime.json")
        }
        #if arch(arm64)
        let box = Sandbox()
        let guest = try SnapshotGuest(package: path, in: box)
        var store = PrefixStore(paths: box.paths, volumes: SystemVolumes(isolated: true))
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: ["HOME": box.root.path], isolated: false)
        store.fexSnapshotStates = try DarwinFEXShaderCaches(environment: ["HOME": box.root.path], isolated: false)
        var original = try store.create(name: "Snapshot source", runtimeID: RuntimeStore.fexRunnerID)
        original.metadata.runnerTarget = RuntimeStore.fexTarget
        original.metadata.settings.keepFEXDownloadsInPrefix = true
        original.metadata.settings.matchAudioDevicePeriod = false
        original.metadata.settings.metalPipelineArchive = false
        try store.save(original)

        try guest.write(.saved, in: original)
        try guest.verify(.saved, in: original)
        let taken = try store.takeSnapshot(of: original, note: "Guest file and HKCU")
        let snapshot = try XCTUnwrap(store.snapshots(of: original.id).first { $0.id == taken.id })
        XCTAssertFalse(snapshot.isFEXMetadataOnly)
        XCTAssertEqual(try store.restorablePrefix(in: snapshot).id, original.id)

        try guest.write(.changed, in: original)
        try guest.verify(.changed, in: original)
        let restored = try store.restore(snapshot, over: original)
        XCTAssertEqual(restored.id, original.id)
        XCTAssertEqual(restored.directory.path, original.directory.path)
        try guest.verify(.saved, in: restored)
        try guest.verifyArchitecture(in: restored)

        // A copy of the live guest instead of the snapshot must not pass. Then write
        // through the new UUID and check that neither original value changed.
        try guest.write(.changed, in: restored)
        let copy = try store.restoreAsNew(snapshot, name: "Snapshot copy")
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNotEqual(copy.directory.path, original.directory.path)
        try guest.verify(.saved, in: copy)
        try guest.verifyArchitecture(in: copy)
        try guest.write(.copyOnly, in: copy)
        try guest.verify(.copyOnly, in: copy)
        try guest.verify(.changed, in: restored)
        #else
        throw XCTSkip("The Darwin FEX runner requires native arm64")
        #endif
    }
}

/// Only the packaged executable is shared. Keep the sandbox alive through the last runner query.
private struct SnapshotGuest {
    enum Stamp: String { case saved, changed, copyOnly }

    private let box: Sandbox
    private let client: RunnerClient
    private let file = #"C:\FineWineSnapshot.txt"#
    private let key = #"HKCU\Software\FineWineSnapshotTest"#

    init(package path: String, in box: Sandbox) throws {
        self.box = box
        let location = URL(fileURLWithPath: path).standardizedFileURL
        let folder = location.lastPathComponent == RuntimeStore.manifestName ? location.deletingLastPathComponent() : location
        let manifest = try XCTUnwrap(RuntimeStore.readManifest(in: folder), "Missing or invalid FEX runtime.json")
        guard manifest.id == RuntimeStore.fexRunnerID, manifest.formatVersion == 3, manifest.isRunner,
              manifest.runnerProtocol == 1, manifest.declaredWineKeys.isEmpty, manifest.root?.hasPrefix("/") == true else {
            throw FineWineError("Expected a format 3 fex-darwin-x64 runner using protocol 1")
        }
        let runtime = WineRuntime(manifest: manifest, root: folder, kind: .external)
        let executable = try XCTUnwrap(runtime.runnerExecutable)
        let fm = FileManager.default
        let wrapper = box.root.appendingPathComponent("runner")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: box.root.path)
        try fm.createDirectory(at: box.root.appendingPathComponent("tmp"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: box.root.appendingPathComponent("packaged"), withDestinationURL: executable)
        // Even hello, running and stop use this HOME. Never set XCTest's process-wide environment.
        box.write(#"""
        #!/bin/sh
        set -eu
        home="${0%/*}"
        exec /usr/bin/env -i HOME="$home" TMPDIR="$home/tmp" PATH=/usr/bin:/bin LANG=en_US.UTF-8 "$home/packaged" "$@"
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        client = RunnerClient(executable: wrapper, runtimeID: manifest.id)
        guard try client.hello().isDarwinFEX,
              try client.targets().contains(where: { $0.id == RuntimeStore.fexTarget && $0.isAvailable }) else {
            throw FineWineError("The supplied runner does not offer Darwin FEX x64")
        }
    }

    func write(_ stamp: Stamp, in prefix: Prefix) throws {
        _ = try command(["echo FILE_\(stamp.rawValue)>\(file)"], in: prefix)
        _ = try command(["reg.exe", "add", key, "/v", "Stamp", "/t", "REG_SZ", "/d", "HKCU_\(stamp.rawValue)", "/f"], in: prefix)
    }

    func verify(_ stamp: Stamp, in prefix: Prefix) throws {
        // Verify ownership before the first launch after a restore, not after a possible bootstrap.
        let state = box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath)
            .appendingPathComponent(prefix.id.uuidString.lowercased())
        let owner = try DarwinFEXLocalDirectory(state).read("runner.owner", limit: prefix.directory.path.utf8.count)
        XCTAssertEqual(owner, Data(prefix.directory.path.utf8), prefix.name)
        XCTAssertEqual(prefix.metadata.runtimeID, RuntimeStore.fexRunnerID)
        XCTAssertEqual(prefix.metadata.runnerTarget, RuntimeStore.fexTarget)
        XCTAssertTrue(prefix.metadata.settings.keepFEXDownloadsInPrefix)

        let contents = try command(["type", file], in: prefix)
        XCTAssertEqual(contents.trimmingCharacters(in: .whitespacesAndNewlines), "FILE_\(stamp.rawValue)", prefix.name)
        let query = try command(["reg.exe", "query", key, "/v", "Stamp"], in: prefix)
        let rows = query.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        XCTAssertTrue(rows.contains(["Stamp", "REG_SZ", "HKCU_\(stamp.rawValue)"]),
                      "\(prefix.name): expected HKCU_\(stamp.rawValue), got \(query)")
    }

    func verifyArchitecture(in prefix: Prefix) throws {
        let output = try run(.appKey("architecture"), arguments: [], in: prefix)
        XCTAssertTrue(output.split(whereSeparator: \.isNewline).contains("fex-x64-guest: PASS result=0"), output)
    }

    // The runner's cmd.exe path is headless. Run reg.exe as its child, not as a graphics launch.
    private func command(_ arguments: [String], in prefix: Prefix) throws -> String {
        try run(.path(#"C:\windows\system32\cmd.exe"#), arguments: ["/d", "/c"] + arguments, in: prefix)
    }

    private func run(_ program: RunnerClient.LaunchItem, arguments: [String], in prefix: Prefix) throws -> String {
        guard prefix.directory.deletingLastPathComponent().path == box.paths.prefixes.path else {
            throw FineWineError("Refusing to run outside the disposable prefix folder")
        }
        _ = try DarwinFEXLocalDirectory(prefix.directory)
        let result = box.paths.logs.appendingPathComponent(UUID().uuidString + ".result.json")
        let args = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                                                program: program, arguments: arguments, result: result)
        // Capture guest stdout separately from runner diagnostics and avoid app launch preferences.
        // Give stop time to reap the guest tree before the hard timeout on the controller.
        let timeout: TimeInterval = 300
        let stopGrace: TimeInterval = 30
        let done = LockedBox<Result<RunnerClient.QueryOutput, Error>?>(nil)
        DispatchQueue.global().async { [client] in
            done.set(Result { try client.query(args, in: prefix.directory, timeout: timeout + stopGrace) })
        }
        guard waitUntil(timeout, { done.get() != nil }) else {
            _ = try? client.stop(prefix: prefix.directory, target: RuntimeStore.fexTarget, force: true)
            _ = waitUntil(stopGrace + 5) { done.get() != nil }
            throw FineWineError("Timed out in \(prefix.name): \(program) \(arguments)")
        }
        let output = try XCTUnwrap(done.get()).get()
        guard !output.timedOut, output.status == 0, let receipt = RunnerResult.read(from: result),
              receipt.protocol == 1, receipt.status == "exited", receipt.exitCode == 0,
              receipt.exitCodeHex == "0x00000000", receipt.failure == nil else {
            throw FineWineError("\(prefix.name): \(program) \(arguments) failed:\n\(output.stderr.suffix(2048))")
        }
        guard try client.running(prefix: prefix.directory).isEmpty else {
            _ = try? client.stop(prefix: prefix.directory, target: RuntimeStore.fexTarget, force: true)
            throw FineWineError("Expected a stopped FEX prefix: \(prefix.name)")
        }
        return String(decoding: output.stdout, as: UTF8.self)
    }
}
