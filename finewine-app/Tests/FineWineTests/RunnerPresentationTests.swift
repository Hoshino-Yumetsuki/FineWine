import FineWineCore
import XCTest
@testable import FineWine

final class RunnerPresentationTests: XCTestCase {
    // Exercise the same cached hello as the UI without an installed runtime or a launch.
    private func runtime(features: [String], protocolVersion: Int = 1) throws -> WineRuntime {
        let id = "fex-darwin-x64"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("runner")
        let hello = RunnerHello(protocol: protocolVersion, runner: id, features: features)
        try JSONEncoder().encode(hello).write(to: folder.appendingPathComponent("hello.json"))
        let script = #"""
        #!/bin/sh
        [ "$1" = hello ] || exit 127
        exec /bin/cat "${0%/*}/hello.json"
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var manifest = RuntimeManifest(id: id, name: "FEX", version: "1", wineVersion: "", formatVersion: 3,
                                       root: folder.path)
        manifest.kind = "runner"
        manifest.runner = executable.lastPathComponent
        manifest.runnerProtocol = 1
        return WineRuntime(manifest: manifest, root: folder, kind: .external)
    }

    func testFEXRequiresAnExplicitFeatureOnTheDarwinRunner() throws {
        var fex = try runtime(features: ["play.v1", "fex.darwin.v1"])
        XCTAssertTrue(fex.isFEXDarwinRunner)
        XCTAssertFalse(fex.supports(.emulator))
        XCTAssertTrue(fex.capabilities.isEmpty)

        fex.manifest.id = "seemless"
        XCTAssertFalse(fex.isFEXDarwinRunner)
        fex.manifest.id = "fex-darwin-x64"
        fex.manifest.kind = "wine"
        XCTAssertFalse(fex.isFEXDarwinRunner)
    }

    func testRunnerIDAloneOrAnUnknownProtocolDoesNotEnableFEX() throws {
        XCTAssertFalse(try runtime(features: []).isFEXDarwinRunner)
        XCTAssertFalse(try runtime(features: ["fex.darwin.v10"]).isFEXDarwinRunner)
        XCTAssertFalse(try runtime(features: ["fex.darwin.v1"], protocolVersion: 2).isFEXDarwinRunner)
    }

    func testSearchFindsTheFEXControlsAndUsesTheRunnerLabelsOnlyForFEX() {
        for key in ["config.compact_records_title", "config.fast_x87_title", "config.check_code_title",
                    "config.single_blocks_title", "runner.fex.fast_x87_desc"] {
            XCTAssertTrue(ConfigCategory.performance.matches(tr(key), fex: true), key)
        }
        for key in ["runner.fex.target_label", "runner.fex.programs_button"] {
            XCTAssertTrue(ConfigCategory.general.matches(tr(key), fex: true), key)
            XCTAssertFalse(ConfigCategory.general.matches(tr(key)), key)
        }
    }
}
