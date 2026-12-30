import FineWineCore
import XCTest
@testable import FineWine

final class RunnerPresentationTests: XCTestCase {
    func testOnlyWineNeedsSettingsWrittenToTheLocalRegistry() {
        var metadata = PrefixMetadata(name: "P", runtimeID: "fex-darwin-x64")
        XCTAssertFalse(metadata.hasUnappliedWineSettings(onRunner: true))
        XCTAssertTrue(metadata.hasUnappliedWineSettings(onRunner: false))
        metadata.appliedSettings = metadata.settings
        XCTAssertFalse(metadata.hasUnappliedWineSettings(onRunner: false))
        metadata.settings.fastX87.toggle()
        XCTAssertFalse(metadata.hasUnappliedWineSettings(onRunner: true))
        XCTAssertTrue(metadata.hasUnappliedWineSettings(onRunner: false))
    }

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
        var fex = try runtime(features: ["play.v1", "fex.darwin.v1", "fex.display.v1"])
        XCTAssertTrue(fex.isFEXDarwinRunner)
        XCTAssertEqual(fex.runnerSettings, .fexDisplay)
        XCTAssertFalse(fex.supports(.emulator))
        XCTAssertFalse(fex.supports(.upscaling))
        XCTAssertTrue(fex.capabilities.isEmpty)

        fex.manifest.id = "seemless"
        XCTAssertEqual(fex.runnerSettings, .standard)
        fex.manifest.id = "fex-darwin-x64"
        fex.manifest.kind = "wine"
        XCTAssertEqual(fex.runnerSettings, .standard)
    }

    func testRunnerIDAloneOrAnUnknownProtocolDoesNotEnableFEX() throws {
        XCTAssertFalse(try runtime(features: []).isFEXDarwinRunner)
        XCTAssertFalse(try runtime(features: ["fex.darwin.v10"]).isFEXDarwinRunner)
        XCTAssertFalse(try runtime(features: ["fex.darwin.v1", "fex.display.v1"], protocolVersion: 2).isFEXDarwinRunner)
    }

    func testDisplayRequiresBothExactFeatures() throws {
        XCTAssertEqual(try runtime(features: ["fex.display.v1"]).runnerSettings, .unconfirmedFEX)
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1"]).runnerSettings, .fex)
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1", "fex.display.v10"]).runnerSettings, .fex)
        for runner in [RunnerSettings.unconfirmedFEX, .fex] {
            XCTAssertFalse(ConfigCategory.graphics.matches("", runner: runner))
            XCTAssertFalse(ConfigCategory.graphics.matches(tr("config.retina_title"), runner: runner))
        }
        XCTAssertTrue(ConfigCategory.graphics.matches("", runner: .standard))
        for key in ["config.retina_title", "config.auto_dpi_title", "config.screen_dpi_label", "config.render_size_title"] {
            XCTAssertTrue(ConfigCategory.graphics.matches(tr(key), runner: .fexDisplay), key)
        }
        for key in ["config.metalfx_upscale_title", "config.dlss_metalfx_title", "config.native_display_mode_title"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: .fexDisplay), key)
        }
    }

    func testSearchFindsTheFEXControlsAndUsesTheRunnerLabelsOnlyForFEX() {
        for runner in [RunnerSettings.fex, .fexDisplay] {
            for key in ["config.compact_records_title", "config.fast_x87_title", "config.check_code_title",
                        "config.single_blocks_title", "runner.fex.fast_x87_desc"] {
                XCTAssertTrue(ConfigCategory.performance.matches(tr(key), runner: runner), key)
            }
            for key in ["runner.fex.target_label", "runner.fex.programs_button"] {
                XCTAssertTrue(ConfigCategory.general.matches(tr(key), runner: runner), key)
                XCTAssertFalse(ConfigCategory.general.matches(tr(key)), key)
            }
            XCTAssertTrue(ConfigCategory.diagnostics.matches("WINEDEBUG", runner: runner))
            XCTAssertTrue(ConfigCategory.diagnostics.matches(tr("config.debug_logging_title"), runner: runner))
            XCTAssertFalse(ConfigCategory.diagnostics.matches(tr("config.streamline_log_title"), runner: runner))
            XCTAssertFalse(ConfigCategory.performance.matches(tr("config.hide_hypervisor_title"), runner: runner))
            XCTAssertFalse(ConfigCategory.performance.matches(tr("config.zero_pages_title"), runner: runner))
            XCTAssertFalse(ConfigCategory.advanced.matches(tr("config.env_card"), runner: runner))
            XCTAssertTrue(ConfigCategory.advanced.matches(tr("command.title"), runner: runner))
        }
    }

    func testFixedRenderSizeIgnoresButPreservesAutomaticUpscaling() {
        var draft = PrefixSettings()
        draft.metalFXUpscaling = true
        draft.renderScale = 75
        XCTAssertTrue(RunnerSettings.fexDisplay.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertFalse(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: true))
        XCTAssertFalse(RunnerSettings.fex.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertNil(RunnerSettings.fexDisplay.renderScale(for: draft))
        draft.renderSizeEnabled = true
        XCTAssertEqual(RunnerSettings.fexDisplay.renderScale(for: draft), 75)
        XCTAssertNil(RunnerSettings.fex.renderScale(for: draft))
        XCTAssertNil(RunnerSettings.standard.renderScale(for: draft))
        XCTAssertTrue(draft.metalFXUpscaling)
        draft.renderScale = 10
        XCTAssertEqual(RunnerSettings.fexDisplay.renderScale(for: draft), PrefixSettings.renderScaleRange.lowerBound)
        draft.metalFXUpscaling = false
        draft.renderScale = 120
        XCTAssertTrue(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: true))
        XCTAssertFalse(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertEqual(RunnerSettings.fexDisplay.renderScale(for: draft), PrefixSettings.renderScaleRange.upperBound)
        XCTAssertEqual(RunnerSettings.standard.renderScale(for: draft), draft.effectiveRenderScale)
    }

    func testFEXPreviewUsesPrimaryScreenDensityNotRenderPercentForDPI() throws {
        var draft = PrefixSettings()
        draft.renderSizeEnabled = true
        draft.renderScale = 75
        draft.retinaMode = true
        draft.automaticDPI = true
        let display = RunnerSettings.fexDisplay
        let percent = try XCTUnwrap(display.renderScale(for: draft))
        let points = CGSize(width: 1728, height: 1117)
        XCTAssertEqual(display.renderDimensions(percent, points: points, backingScale: 2, retina: draft.retinaMode, cameraHeight: 37),
                       CGSize(width: 2592, height: 1619))
        XCTAssertEqual(draft.effectiveDPI(displayScale: 2), 192)
        draft.retinaMode = false
        XCTAssertEqual(display.renderDimensions(percent, points: points, backingScale: 2, retina: draft.retinaMode, cameraHeight: 37),
                       CGSize(width: 1296, height: 809))
        XCTAssertEqual(draft.effectiveDPI(displayScale: 2), 96)
        XCTAssertEqual(display.renderDimensions(50, points: CGSize(width: 1024, height: 768), backingScale: 1, retina: true),
                       CGSize(width: 640, height: 480))
        XCTAssertEqual(RunnerSettings.standard.renderDimensions(75, points: points, backingScale: 2, retina: false),
                       CGSize(width: 2592, height: 1676))
    }

    func testDisplaySettingsRoundTripThroughThePrefixWithoutChangingWinePreferences() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PrefixStore(paths: FineWinePaths(root: folder, shortcuts: folder.appendingPathComponent("Shortcuts")))
        var metadata = PrefixMetadata(name: "Display", runtimeID: "fex-darwin-x64")
        metadata.runnerTarget = "x64"
        metadata.settings.retinaMode = false
        metadata.settings.automaticDPI = false
        metadata.settings.dpi = 144
        metadata.settings.renderSizeEnabled = true
        metadata.settings.renderScale = 80
        metadata.settings.metalFXUpscaling = true
        metadata.settings.debugChannels = "err+all"
        try store.save(Prefix(metadata: metadata, directory: folder))
        let saved = try XCTUnwrap(store.load(directory: folder)).metadata.settings
        XCTAssertEqual(saved, metadata.settings)
        XCTAssertEqual(saved.effectiveDPI(displayScale: 2), 144)
        XCTAssertEqual(RunnerSettings.fexDisplay.renderScale(for: saved), 80)
        XCTAssertNil(saved.effectiveRenderScale)
    }
}
