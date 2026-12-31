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
    private func runtime(features: [String], protocolVersion: Int = 1, helloID: String? = nil) throws -> WineRuntime {
        let id = "fex-darwin-x64"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("runner")
        let hello = RunnerHello(protocol: protocolVersion, runner: helloID ?? id, features: features)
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
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([]))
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
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1", "fex.display.v1"], helloID: "other").runnerSettings,
                       .unconfirmedFEX)
    }

    func testMissingFEXRunnerDoesNotExposeTheBundledWineSettings() {
        let bundled = WineRuntime(manifest: RuntimeManifest(id: "wine", name: "Wine", version: "1", wineVersion: "12"),
                                  root: FileManager.default.temporaryDirectory, kind: .bundled)
        let id = RunnerPresentation.configurationRuntimeID("fex-darwin-x64", in: [bundled])
        XCTAssertEqual(id, "fex-darwin-x64")
        XCTAssertEqual(RunnerPresentation().settings(for: nil, selectedID: id), .unconfirmedFEX)
        XCTAssertEqual(RunnerPresentation.configurationRuntimeID("old-wine", in: [bundled]), bundled.id)
        XCTAssertEqual(RunnerPresentation.configurationRuntimeID(nil, in: [bundled]), bundled.id)
    }

    func testDisplayRequiresBothExactFeatures() throws {
        XCTAssertEqual(try runtime(features: ["fex.display.v1"]).runnerSettings, .unconfirmedFEX)
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1"]).runnerSettings, .fex)
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1", "fex.display.v10"]).runnerSettings, .fex)
        let extras = ["fex.d3d12.v1", "fex.metal-hud.v1", "fex.rounded-windows.v1"]
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1"] + extras).runnerSettings, .fex)
        XCTAssertEqual(try runtime(features: ["fex.display.v1"] + extras).runnerSettings, .unconfirmedFEX)
        XCTAssertEqual(try runtime(features: ["fex.darwin.v1", "fex.display.v1"] + extras.map { $0 + "0" }).runnerSettings,
                       .fexDisplay([]))
        for runner in [RunnerSettings.unconfirmedFEX, .fex] {
            XCTAssertFalse(ConfigCategory.graphics.matches("", runner: runner))
            XCTAssertFalse(ConfigCategory.graphics.matches(tr("config.retina_title"), runner: runner))
        }
        XCTAssertTrue(ConfigCategory.graphics.matches("", runner: .standard))
        for key in ["config.retina_title", "config.auto_dpi_title", "config.screen_dpi_label", "config.render_size_title"] {
            XCTAssertTrue(ConfigCategory.graphics.matches(tr(key), runner: .fexDisplay([])), key)
        }
        for key in ["config.metalfx_upscale_title", "config.dlss_metalfx_title", "config.native_display_mode_title"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: .fexDisplay([])), key)
        }
    }

    func testFEXGraphicsFeaturesAreIndependentAndSearchableOnlyWhenShown() throws {
        for dx12 in [false, true] {
            for hud in [false, true] {
                for rounded in [false, true] {
                    var features = ["fex.darwin.v1", "fex.display.v1"]
                    if dx12 { features.append("fex.d3d12.v1") }
                    if hud { features.append("fex.metal-hud.v1") }
                    if rounded { features.append("fex.rounded-windows.v1") }
                    let runtime = try runtime(features: features)
                    let runner = runtime.runnerSettings
                    let graphics = ConfigCategory.graphics
                    XCTAssertTrue(runtime.capabilities.isEmpty)
                    XCTAssertTrue(runner.usesFEX)
                    XCTAssertFalse(runner.showsWineSettings)
                    XCTAssertEqual(runner.fexD3D12StatusKey, dx12 ? "runner.fex.d3d12_dxmt" : "runner.fex.d3d12_unreported")
                    XCTAssertTrue(graphics.matches("DX12", runner: runner))
                    XCTAssertTrue(graphics.matches(tr("config.d3d12_label"), runner: runner))
                    XCTAssertEqual(graphics.matches("DXMT", runner: runner), dx12)
                    XCTAssertFalse(graphics.matches("vkd3d", runner: runner))
                    XCTAssertEqual(runner.showsMetalHUD, hud)
                    XCTAssertEqual(graphics.matches(tr("config.metal_hud_title"), runner: runner), hud)
                    XCTAssertEqual(graphics.matches(tr("runner.fex.metal_hud_desc"), runner: runner), hud)
                    XCTAssertFalse(graphics.matches(tr("config.metal_hud_desc"), runner: runner))
                    XCTAssertEqual(runner.showsRoundedWindows, rounded)
                    XCTAssertEqual(graphics.matches(tr("config.rounded_windows_title"), runner: runner), rounded)
                    XCTAssertEqual(graphics.matches(tr("config.rounded_windows_desc"), runner: runner), rounded)
                    XCTAssertTrue(graphics.matches(tr("config.retina_title"), runner: runner))
                }
            }
        }
    }

    func testFEXShaderAndMetalFXControlsHaveIndependentDisplayContracts() throws {
        let base = ["fex.darwin.v1", "fex.display.v1"]
        let shader = "fex.shader-overlay.v1", fx = "fex.metalfx.v1"
        for extra in [[], [shader], [fx], [shader, fx], [shader + "0", fx + "0"]] {
            let runtime = try runtime(features: base + extra)
            let mode = runtime.runnerSettings
            let graphics = ConfigCategory.graphics
            XCTAssertEqual(mode.showsMetalFX, extra.contains(fx))
            XCTAssertEqual(mode.showsShaderOverlay, extra.contains(shader))
            XCTAssertEqual(mode.showsMacIcons, extra.contains(fx) || extra.contains(shader))
            XCTAssertFalse(mode.showsMetalHUD)
            XCTAssertFalse(graphics.matches("Metal HUD", runner: mode))
            XCTAssertTrue(runtime.capabilities.isEmpty)
            for key in ["config.metalfx_upscale_title", "runner.fex.metalfx_desc"] {
                XCTAssertEqual(graphics.matches(tr(key), runner: mode), extra.contains(fx), key)
            }
            for key in ["shaderoverlay.card", "runner.fex.shader_overlay_desc", "shaderoverlay.show",
                        "config.tune_compile_title", "runner.fex.tune_compile_desc"] {
                XCTAssertEqual(graphics.matches(tr(key), runner: mode), extra.contains(shader), key)
            }
            for key in ["config.metalfx_upscale_desc", "config.tune_compile_desc", "config.dlss_metalfx_title",
                        "config.skip_unreal_setup_title", "config.pipeline_archive_title", "shadercache.card"] {
                XCTAssertFalse(graphics.matches(tr(key), runner: mode), key)
            }
            var settings = PrefixSettings()
            settings.renderSizeEnabled = true
            XCTAssertTrue(mode.allowsRenderSize(for: settings, supportsUpscaling: false))
            XCTAssertEqual(mode.renderScale(for: settings), 75)
        }
        for incomplete in [[shader, fx], [base[0], shader, fx], [base[1], shader, fx]] {
            let mode = try runtime(features: incomplete).runnerSettings
            XCTAssertFalse(mode.showsMetalFX)
            XCTAssertFalse(mode.showsShaderOverlay)
            XCTAssertFalse(mode.showsMacIcons)
        }
        XCTAssertTrue(RunnerSettings.standard.showsShaderOverlay)
        XCTAssertTrue(RunnerSettings.standard.showsMetalFX)
    }

    func testLanguagePickerRequiresNegotiatedLocaleSupport() throws {
        let ready = try runtime(features: ["fex.darwin.v1", "fex.display.v1", "fex.locale.v1"]).runnerSettings
        XCTAssertTrue(ready.showsLanguage)
        XCTAssertTrue(RunnerSettings.standard.showsLanguage)
        XCTAssertTrue(ConfigCategory.general.matches(tr("config.nonunicode_label"), runner: ready))
        for older in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([])] {
            XCTAssertFalse(older.showsLanguage)
            XCTAssertFalse(ConfigCategory.general.matches(tr("config.nonunicode_label"), runner: older))
        }
    }

    func testFEXIconStyleDoesNotOfferNativeWineInterfaceControls() throws {
        let ready = try runtime(features: ["fex.darwin.v1", "fex.display.v1", "fex.metalfx.v1"]).runnerSettings
        XCTAssertTrue(ready.showsMacIcons)
        XCTAssertTrue(ConfigCategory.appearance.matches(tr("config.mac_icons_title"), runner: ready))
        XCTAssertTrue(ConfigCategory.appearance.matches(tr("runner.fex.mac_icons_desc"), runner: ready))
        for key in ["config.mac_icons_desc", "config.mac_file_dialogs_title", "config.mac_menus_title",
                    "config.mac_appearance_title", "config.native_troubleshooting_title"] {
            XCTAssertFalse(ConfigCategory.appearance.matches(tr(key), runner: ready), key)
        }
        for older in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([]), .fexDisplay([.fullScreenModes, .d3d12, .metalHUD])] {
            XCTAssertFalse(older.showsMacIcons)
            XCTAssertFalse(ConfigCategory.appearance.matches("", runner: older))
        }
        XCTAssertTrue(RunnerSettings.standard.showsMacIcons)
    }

    func testFEXMenuAndProgressTroubleshootingHaveIndependentDisplayContracts() throws {
        let base = ["fex.darwin.v1", "fex.display.v1"]
        let menus = "fex.native-menus.v1", progress = "fex.native-progress.v1", icons = "fex.metalfx.v1"
        let appearance = ConfigCategory.appearance
        for extra in [[], [menus], [progress], [menus, progress], [icons], [icons, menus, progress],
                      [menus + "0", progress + "0"]] {
            let mode = try runtime(features: extra + base).runnerSettings
            let hasMenus = extra.contains(menus), hasProgress = extra.contains(progress)
            XCTAssertEqual(mode.showsMacMenus, hasMenus)
            XCTAssertEqual(mode.showsMacProgress, hasProgress)
            XCTAssertEqual(appearance.matches("", runner: mode), hasMenus || hasProgress || extra.contains(icons))
            XCTAssertEqual(appearance.matches(tr("config.mac_icons_title"), runner: mode), extra.contains(icons))
            XCTAssertEqual(appearance.matches(tr("config.native_troubleshooting_title"), runner: mode), hasMenus || hasProgress)
            for key in ["config.mac_menus_title", "config.mac_menus_desc", "config.mac_menu_bar_title", "config.mac_menu_bar_desc"] {
                XCTAssertEqual(appearance.matches(tr(key), runner: mode), hasMenus, key)
            }
            for key in ["config.mac_progress_title", "runner.fex.mac_progress_desc"] {
                XCTAssertEqual(appearance.matches(tr(key), runner: mode), hasProgress, key)
            }
            XCTAssertFalse(appearance.matches(tr("config.mac_progress_desc"), runner: mode))
            XCTAssertFalse(appearance.matches(tr("config.mac_file_dialogs_title"), runner: mode))
        }
        for missingBase in [[base[0], menus, progress], [base[1], menus, progress]] {
            let mode = try runtime(features: missingBase).runnerSettings
            XCTAssertFalse(mode.showsNativeTroubleshooting)
            XCTAssertFalse(appearance.matches("", runner: mode))
        }
        XCTAssertTrue(RunnerSettings.standard.showsMacMenus)
        XCTAssertTrue(RunnerSettings.standard.showsMacProgress)
        XCTAssertTrue(appearance.matches(tr("config.mac_progress_desc"), runner: .standard))
        XCTAssertFalse(appearance.matches(tr("runner.fex.mac_progress_desc"), runner: .standard))
    }

    func testFEXSystemFontRequiresItsOwnDisplayFeature() throws {
        let base = ["fex.darwin.v1", "fex.display.v1"], font = "fex.native-font.v1"
        let others = ["fex.native-menus.v1", "fex.native-progress.v1", "fex.metalfx.v1"]
        let appearance = ConfigCategory.appearance
        for features in [base + [font], base + others + [font]] {
            let mode = try runtime(features: features).runnerSettings
            XCTAssertTrue(mode.showsMacSystemFont)
            XCTAssertTrue(mode.showsNativeTroubleshooting)
            XCTAssertTrue(appearance.matches("", runner: mode))
            XCTAssertTrue(appearance.matches(tr("config.native_troubleshooting_title"), runner: mode))
            XCTAssertEqual(mode.showsMacMenus, features.contains("fex.native-menus.v1"))
            XCTAssertEqual(mode.showsMacProgress, features.contains("fex.native-progress.v1"))
            for key in ["config.mac_font_title", "config.mac_font_desc"] {
                XCTAssertTrue(appearance.matches(tr(key), runner: mode), key)
                XCTAssertTrue(appearance.matches(tr(key), runner: .standard), key)
            }
        }
        for features in [base, base + others, base + [font + "0"], [base[0], font], [base[1], font]] {
            let mode = try runtime(features: features).runnerSettings
            XCTAssertFalse(mode.showsMacSystemFont)
            for key in ["config.mac_font_title", "config.mac_font_desc"] {
                XCTAssertFalse(appearance.matches(tr(key), runner: mode), key)
            }
        }
    }

    func testFEXHelloFollowsReceiptChangesWithoutReplacingTheRunner() throws {
        let base = ["fex.darwin.v1", "fex.display.v1"]
        let fex = try runtime(features: base)
        let receipt = fex.root.appendingPathComponent("backend.json")
        func reply(_ feature: String) throws {
            let hello = RunnerHello(protocol: 1, runner: fex.id, features: base + [feature])
            try JSONEncoder().encode(hello).write(to: fex.root.appendingPathComponent("hello.json"))
        }

        XCTAssertEqual(fex.runnerSettings, .fexDisplay([]))
        try reply("fex.native-menus.v1")
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([]), "unchanged legacy runner stays cached")
        try Data(#"{"version":1}"#.utf8).write(to: receipt)
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([.nativeMenus]))

        // A staged replacement can preserve both the receipt's size and its mtime.
        let date = try XCTUnwrap(receipt.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try reply("fex.native-progress.v1")
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([.nativeMenus]))
        try Data(#"{"version":2}"#.utf8).write(to: receipt, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: receipt.path)
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([.nativeProgress]))

        try reply("fex.native-menus.v1")
        try FileManager.default.removeItem(at: receipt)
        XCTAssertEqual(fex.runnerSettings, .fexDisplay([.nativeMenus]), "re-query rather than reuse the first missing receipt")
    }

    func testOtherRunnersIgnoreFEXReceiptChanges() throws {
        var other = try runtime(features: ["play.v1"], helloID: "other")
        other.manifest.id = "other"
        XCTAssertEqual(other.runnerHello?.features, ["play.v1"])
        try Data("{}".utf8).write(to: other.root.appendingPathComponent("backend.json"))
        try FileManager.default.removeItem(at: other.root.appendingPathComponent("hello.json"))
        XCTAssertEqual(other.runnerHello?.features, ["play.v1"])
    }

    func testWholePrefixFEXDoesNotOfferWineOnlyControls() {
        let wineOnly = ["config.ace_callbacks_title", "config.d3d9_label", "config.vulkan_driver_label",
                        "config.game_mode_title", "config.fullscreen_label", "config.virtual_desktop_title"]
        for mode in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([]), .fexDisplay([.metalHUD, .d3d12, .roundedWindows])] {
            XCTAssertFalse(mode.showsWineSettings)
            for key in wineOnly {
                XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: mode), key)
            }
        }
        XCTAssertTrue(RunnerSettings.standard.showsWineSettings)
        XCTAssertNil(RunnerSettings.standard.fexD3D12StatusKey)
        for key in wineOnly + ["config.metal_hud_title", "config.metal_hud_desc", "config.rounded_windows_title"] {
            XCTAssertTrue(ConfigCategory.graphics.matches(tr(key), runner: .standard), key)
        }
    }

    func testFEXStatusAndHUDCopyInEachShippedLanguage() throws {
        let available = try XCTUnwrap(RunnerSettings.fexDisplay([.d3d12]).fexD3D12StatusKey)
        let unreported = try XCTUnwrap(RunnerSettings.fexDisplay([]).fexD3D12StatusKey)
        for language in AppLanguage.allCases where language != .system {
            let code = language.rawValue
            let status = LanguageManager.shared.tr(available, language: code)
            let fallback = LanguageManager.shared.tr(unreported, language: code)
            let hud = LanguageManager.shared.tr("runner.fex.metal_hud_desc", language: code)
            let progress = LanguageManager.shared.tr("runner.fex.mac_progress_desc", language: code)
            XCTAssertNotEqual(progress, "runner.fex.mac_progress_desc", code)
            XCTAssertFalse(progress.contains("Mono") || progress.contains("Gecko"), code)
            XCTAssertTrue(status.contains("DXMT"), code)
            XCTAssertFalse(status.localizedCaseInsensitiveContains("vkd3d"), code)
            XCTAssertNotEqual(fallback, unreported, code)
            XCTAssertFalse(fallback.contains("DXMT"), code)
            XCTAssertTrue(hud.contains("Metal") && hud.contains("HUD"), code)
            XCTAssertFalse(hud.contains("F12"), code)
        }
    }

    func testSearchFindsTheFEXControlsAndUsesTheRunnerLabelsOnlyForFEX() {
        for runner in [RunnerSettings.fex, .fexDisplay([])] {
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

    func testFullScreenModeUsesTheNegotiatedScreenFrame() throws {
        let ready = try runtime(features: ["fex.darwin.v1", "fex.display.v1", "fex.fullscreen.v1"]).runnerSettings
        let older = try runtime(features: ["fex.darwin.v1", "fex.display.v1", "fex.fullscreen.v10"]).runnerSettings
        XCTAssertTrue(ready.showsFullScreenModes)
        XCTAssertTrue(RunnerSettings.standard.showsFullScreenModes)
        XCTAssertFalse(older.showsFullScreenModes)
        XCTAssertFalse(RunnerSettings.unconfirmedFEX.showsFullScreenModes)
        XCTAssertTrue(ConfigCategory.graphics.matches(tr("config.fullscreen_label"), runner: ready))
        XCTAssertFalse(ConfigCategory.graphics.matches(tr("config.fullscreen_label"), runner: older))
        let points = CGSize(width: 1512, height: 982)
        for mode in FullScreenMode.allCases {
            let preview = ready.renderDimensions(100, points: points, backingScale: 2, retina: true,
                                                 cameraHeight: 32, mode: mode)
            XCTAssertEqual(preview, CGSize(width: 3024, height: mode == .space ? 1898 : 1964))
            let old = older.renderDimensions(100, points: points, backingScale: 2, retina: true,
                                             cameraHeight: 32, mode: mode)
            XCTAssertEqual(old.height, 1898)
        }
    }

    func testFixedRenderSizeIgnoresButPreservesAutomaticUpscaling() {
        let display = RunnerSettings.fexDisplay([.d3d12, .roundedWindows, .metalHUD])
        var draft = PrefixSettings()
        draft.metalFXUpscaling = true
        draft.renderScale = 75
        XCTAssertTrue(display.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertFalse(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: true))
        XCTAssertFalse(RunnerSettings.fex.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertNil(display.renderScale(for: draft))
        draft.renderSizeEnabled = true
        XCTAssertEqual(display.renderScale(for: draft), 75)
        XCTAssertNil(RunnerSettings.fex.renderScale(for: draft))
        XCTAssertNil(RunnerSettings.standard.renderScale(for: draft))
        XCTAssertTrue(draft.metalFXUpscaling)
        draft.renderScale = 10
        XCTAssertEqual(display.renderScale(for: draft), PrefixSettings.renderScaleRange.lowerBound)
        draft.metalFXUpscaling = false
        draft.renderScale = 120
        XCTAssertTrue(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: true))
        XCTAssertFalse(RunnerSettings.standard.allowsRenderSize(for: draft, supportsUpscaling: false))
        XCTAssertEqual(display.renderScale(for: draft), PrefixSettings.renderScaleRange.upperBound)
        XCTAssertEqual(RunnerSettings.standard.renderScale(for: draft), draft.effectiveRenderScale)
    }

    func testFEXPreviewUsesPrimaryScreenDensityNotRenderPercentForDPI() throws {
        var draft = PrefixSettings()
        draft.renderSizeEnabled = true
        draft.renderScale = 75
        draft.retinaMode = true
        draft.automaticDPI = true
        let display = RunnerSettings.fexDisplay([])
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
        metadata.settings.direct3D12Backend = .vkd3dProton
        metadata.settings.aceKernelCallbacks = false
        metadata.settings.metalHUD = true
        metadata.settings.roundedWindows = false
        metadata.settings.debugChannels = "err+all"
        try store.save(Prefix(metadata: metadata, directory: folder))
        let saved = try XCTUnwrap(store.load(directory: folder)).metadata.settings
        XCTAssertEqual(saved, metadata.settings)
        XCTAssertEqual(saved.direct3D12Backend, .vkd3dProton)
        XCTAssertFalse(saved.aceKernelCallbacks)
        XCTAssertTrue(saved.metalHUD)
        XCTAssertFalse(saved.roundedWindows)
        XCTAssertEqual(saved.effectiveDPI(displayScale: 2), 144)
        XCTAssertEqual(RunnerSettings.fexDisplay([]).renderScale(for: saved), 80)
        XCTAssertNil(saved.effectiveRenderScale)
    }
}
