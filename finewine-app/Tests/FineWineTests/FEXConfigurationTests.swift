import FineWineCore
import SwiftUI
import XCTest
@testable import FineWine

/// Exercise the same negotiated presentation and bindings as the settings UI without starting a runner.
final class FEXConfigurationTests: XCTestCase {
    private func mode(_ features: [String], version: Int = 1, runner: String = RuntimeStore.fexRunnerID) -> RunnerSettings {
        RunnerSettings(fexHello: RunnerHello(protocol: version, runner: runner, features: features))
    }

    private let darwin = "fex.darwin.v1"
    private let display = "fex.display.v1"
    private let policies = ["fex.registry.v1", "fex.launch-policy.v1", "fex.folders.v1", "fex.input.v1",
                            "fex.audio-period.v1", "fex.pipeline-archive.v1", "fex.sync-mode.v1", "fex.game-mode.v1",
                            "fex.unreal-settings.v1", "fex.unreal-videos.v1", "fex.appearance.v1"]

    func testNoSettingsInferredFromRunnerIDDisplayOrSimilarFeatureNames() {
        let all = [darwin, display] + policies
        for invalid in [RunnerSettings(fexHello: nil), mode([display] + policies), mode(all, version: 2), mode(all, runner: "other")] {
            XCTAssertEqual(invalid, .unconfirmedFEX)
            XCTAssertFalse(invalid.showsWineSettings)
        }
        XCTAssertEqual(mode([darwin] + policies.map { $0 + "0" }), .fex)
        XCTAssertEqual(mode([darwin, display] + policies.map { $0 + "0" }), .fexDisplay([]))
        for old in [RunnerSettings.unconfirmedFEX, .fex, .fexDisplay([]), .fexDisplay([.shaderOverlay, .metalFX, .locale])] {
            XCTAssertFalse(old.showsRegistry || old.showsLaunchPolicy || old.showsFolders || old.showsInput)
            XCTAssertFalse(old.showsAudioPeriod || old.showsPipelineArchive)
            XCTAssertFalse(old.showsMacAppearance)
            XCTAssertFalse(old.showsSyncMode || old.showsGameMode || old.showsUnrealSettings || old.showsUnrealVideos)
            XCTAssertFalse(ConfigCategory.performance.matches("NTSync", runner: old))
            XCTAssertFalse(ConfigCategory.performance.matches(tr("config.sync_label"), runner: old))
            XCTAssertFalse(ConfigCategory.input.matches("", runner: old))
            XCTAssertFalse(ConfigCategory.folders.matches("", runner: old))
            XCTAssertEqual(ConfigCategory.advanced.matches(tr("config.env_card"), runner: old), old.showsLanguage)
        }
    }

    func testLocaleOnlyRunnerExposesExactlyTheFourPrefixOverrides() {
        let current = mode([darwin, display, "fex.locale.v1"])
        let names: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"]
        XCTAssertEqual(current.prefixEnvironment.environmentSuggestions, names)
        XCTAssertFalse(current.showsProgramEnvironment(runnerKey: nil))
        XCTAssertTrue(current.commandEnvironment([.init(name: "LANG", value: "ja_JP")], onRunner: true).isEmpty)
        for name in names {
            XCTAssertTrue(ConfigCategory.advanced.matches(name, runner: current))
            XCTAssertTrue(current.prefixEnvironment.supportsFEXVariable(name))
            XCTAssertFalse(current.prefixEnvironment.supportsFEXVariable(name.lowercased()))
        }
        for name in ["LC_TIME", "WINEDEBUG", "WINEPREFIX", "GameFlag"] {
            XCTAssertFalse(current.prefixEnvironment.supportsFEXVariable(name))
        }
        for old in [mode([darwin, "fex.locale.v1"]), mode([darwin, display, "fex.locale.v10"]), .unconfirmedFEX] {
            XCTAssertTrue(old.prefixEnvironment.environmentSuggestions.isEmpty)
        }
    }

    func testNativeSyscallsIsOnlyInThePrefixEditorAndNeverInCommandOverrides() {
        let key = "WINE_HACK_NATIVE_SYSCALLS"
        let current = mode([darwin, display, "fex.launch-policy.v1"])
        let prefix = current.prefixEnvironment
        XCTAssertTrue(prefix.environmentSuggestions.contains(key))
        XCTAssertTrue(ConfigCategory.advanced.matches(key, runner: current))
        XCTAssertTrue(prefix.showsFEXVariable(key))
        XCTAssertFalse(prefix.supportsFEXVariable(key.lowercased()))
        XCTAssertFalse(prefix.supportsFEXVariable("WINE_HACK_OTHER"))
        XCTAssertFalse(current.environmentSuggestions.contains(key))
        XCTAssertFalse(current.showsFEXVariable(key))
        let ordinary = EnvironmentVariable(name: "GameFlag", value: "ok")
        for runner in [current, prefix] {
            XCTAssertEqual(runner.commandEnvironment([ordinary, .init(name: key, value: "1")], onRunner: true), [ordinary])
        }
        XCTAssertFalse(RunnerSettings.unconfirmedFEX.prefixEnvironment.showsFEXVariable(key))
    }

    func testPrefixApplyAndProfileValidateTheSameWinningWineControls() throws {
        var target = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        target.runnerTarget = RuntimeStore.fexTarget
        let policy = mode([darwin, "fex.launch-policy.v1"])
        let locale = mode([darwin, display, "fex.locale.v1"])
        for (key, bad, good) in [("WINEDEBUG", "bad value", "-all"), ("LC_CTYPE", "bad locale", "ja_JP"),
                                 ("WINEDLLOVERRIDES", "ddraw=bad", "ddraw=n,b"), ("WINE_CPU_TOPOLOGY", "-1", "4")] {
            var settings = PrefixSettings()
            settings.environment = [.init(name: key, value: bad)]
            for runner in [policy, locale, .fex] {
                let problem = runner.validationProblems(for: settings).first
                XCTAssertEqual(problem != nil, runner == policy || (runner == locale && key == "LC_CTYPE"), key)
                let profile = SettingsProfile(name: "Fixture", settings: settings)
                let review = try XCTUnwrap(FEXProfileApplication(prefix: target, edited: nil, profile: profile, shared: true,
                                                                display: runner.displayFeatures, features: runner.settingsFeatures))
                XCTAssertEqual(review.problem, problem, key)
            }
            settings.environment.append(.init(name: key, value: good))
            XCTAssertTrue(policy.validationProblems(for: settings).isEmpty, key)
            XCTAssertTrue(locale.validationProblems(for: settings).isEmpty, key)
        }
    }

    func testDualSenseOnlySearchAndTemporaryDualShockModePreserveTheDraft() {
        let runner = mode([darwin, "fex.dualsense.v1"])
        XCTAssertTrue(ConfigCategory.input.matches(tr("config.dualsense_card"), runner: runner))
        XCTAssertFalse(ConfigCategory.input.matches(tr("config.raw_mouse_title"), runner: runner))
        var settings = PrefixSettings()
        settings.dualSenseXInput = .pad
        let binding = Binding(get: { settings }, set: { settings = $0 }).displayedXInput
        settings.dualSenseAsDualShock4 = true
        XCTAssertEqual(binding.wrappedValue, .off)
        XCTAssertEqual(settings.dualSenseXInput, .pad)
        settings.dualSenseAsDualShock4 = false
        XCTAssertEqual(binding.wrappedValue, .pad)
        settings.dualSenseAsDualShock4 = true
        binding.wrappedValue = .rumble
        binding.wrappedValue = .pad
        XCTAssertEqual(settings.dualSenseXInput, .rumble)
    }

    func testRegistryEditorAndProfileRejectOnlyNegotiatedUnencodableValues() throws {
        var prefix = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = RuntimeStore.fexTarget
        var desktop = PrefixSettings(), library = PrefixSettings()
        desktop.virtualDesktop = VirtualDesktop(width: Int(Int32.max) + 1, height: 1080)
        library.dllOverrides = [.init(name: "dinput\nother", order: .nativeThenBuiltin)]
        for settings in [desktop, library] {
            XCTAssertTrue(settings.validationProblems().isEmpty)
            for runner in [mode([darwin, "fex.registry.v1"]), .fex] {
                let problem = runner.validationProblems(for: settings).first
                XCTAssertEqual(problem != nil, runner.showsRegistry)
                let profile = SettingsProfile(name: "Fixture", settings: settings)
                let review = try XCTUnwrap(FEXProfileApplication(prefix: prefix, edited: nil, profile: profile, shared: true,
                                                                display: nil, features: runner.settingsFeatures))
                XCTAssertEqual(review.problem, problem)
                XCTAssertEqual(review.profile.settings, settings)
            }
        }
    }

    func testSplitRendererDoesNotHideThePrimaryBackend() {
        let current = mode([darwin, display, "fex.d3d9-split.v1", "fex.mesa-graphics.v1", "fex.d3d12.v1", "fex.pipeline-archive.v1"])
        var settings = PrefixSettings()
        XCTAssertTrue(current.showsSplitD3D9)
        let selection = current.d3d9Binding(Binding(get: { settings }, set: { settings = $0 }))
        XCTAssertNil(selection.wrappedValue)
        XCTAssertFalse(current.usesMesaCache(for: settings))
        selection.wrappedValue = .wined3d
        XCTAssertTrue(current.usesMesaCache(for: settings))
        XCTAssertFalse(current.usesMesa(for: settings))
        XCTAssertTrue(ConfigCategory.graphics.matches(tr("config.d3d9_label"), runner: current))
        selection.wrappedValue = .mtld3d
        XCTAssertEqual(selection.wrappedValue, .wined3d)
        selection.wrappedValue = nil
        XCTAssertFalse(current.usesMesaCache(for: settings))
        XCTAssertFalse(mode([darwin, display, "fex.d3d9-split.v1"]).showsSplitD3D9)
    }

    func testGuestEnvironmentUsesSharedEditorAndIndependentCapabilities() {
        let old = mode([darwin, display, "fex.native-menus.v1", "fex.launch-policy.v1", "fex.mesa-graphics.v1"])
        let current = mode([darwin, display, "fex.launch-policy.v1", "fex.guest-options.v1", "fex.mesa-graphics.v1"])
        let menu = "FINEWINE_MAC_DROPDOWNS", mesa = LaunchPlanner.mesaCacheSizeVariable
        let withoutMesa = mode([darwin, display, "fex.launch-policy.v1", "fex.guest-options.v1"])
        XCTAssertFalse(withoutMesa.supportsFEXVariable(mesa))
        XCTAssertTrue(withoutMesa.supportsFEXVariable(menu))
        for name in [menu, mesa] {
            XCTAssertFalse(old.supportsFEXVariable(name))
            XCTAssertTrue(current.supportsFEXVariable(name))
            XCTAssertTrue(current.environmentSuggestions.contains(name))
            XCTAssertFalse(current.supportsFEXVariable(name.lowercased()))
            XCTAssertTrue(ConfigCategory.advanced.matches(name, runner: current))
        }
        for name in ["MESA_SHADER_CACHE_DIR", "FINEWINE_MAC_MENUS", "MESA_LOADER_DRIVER_OVERRIDE"] {
            XCTAssertFalse(current.supportsFEXVariable(name))
        }
        var settings = PrefixSettings()
        settings.environment = [.init(name: mesa, value: "bad")]
        XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
        settings.graphicsBackend = .wined3d
        XCTAssertFalse(current.validationProblems(for: settings).isEmpty)
        XCTAssertTrue(old.validationProblems(for: settings).isEmpty)
        settings.environment = [.init(name: menu, value: "bad")]
        XCTAssertFalse(current.validationProblems(for: settings).isEmpty)
        XCTAssertTrue(old.validationProblems(for: settings).isEmpty)
    }

    func testIndependentSettingsAndSearchWithAndWithoutDisplay() {
        let entries: [(String, ConfigCategory, [String])] = [
            ("fex.registry.v1", .general, ["config.win_version_label", "config.build_number_label", "config.build_number_detail"]),
            ("fex.registry.v1", .advanced, ["config.dll_overrides_card", "config.add_override", "config.order_label"]),
            ("fex.registry.v1", .graphics, ["config.virtual_desktop_title", "config.virtual_desktop_desc"]),
            ("fex.launch-policy.v1", .graphics, ["gamefix.title_arguments", "gamefix.title_dlls",
                                                "gamefix.kind_show_window", "gamefix.kind_no_sha"]),
            ("fex.launch-policy.v1", .advanced, ["config.env_card", "editor.add_variable"]),
            ("fex.folders.v1", .folders, ["config.folder_keep_title", "config.folder_keep_desc"]),
            ("fex.input.v1", .input, ["config.left_opt_alt", "config.right_opt_alt", "config.raw_mouse_title", "config.raw_mouse_desc"]),
            ("fex.audio-period.v1", .performance, ["config.audio_period_title"]),
            ("fex.pipeline-archive.v1", .graphics, ["config.pipeline_archive_title", "shadercache.archive_limit", "shadercache.unlimited"]),
            ("fex.sync-mode.v1", .performance, ["config.sync_label", "config.sync_detail", "sync.standard"]),
            ("fex.game-mode.v1", .graphics, ["config.game_mode_title"]),
            ("fex.unreal-settings.v1", .graphics, ["config.skip_unreal_setup_title", "config.skip_unreal_setup_desc"]),
            ("fex.unreal-videos.v1", .graphics, ["config.unreal_engine_videos_title", "config.unreal_engine_videos_desc"]),
            ("fex.appearance.v1", .appearance, ["config.mac_appearance_title"])
        ]
        for displayEnabled in [false, true] {
            let base = displayEnabled ? [darwin, display] : [darwin]
            for feature in policies {
                let runner = mode(base + [feature])
                XCTAssertTrue(runner.usesFEX)
                XCTAssertFalse(runner.showsWineSettings)
                XCTAssertEqual(runner.showsDisplay, displayEnabled)
                XCTAssertEqual(runner.showsMacAppearance, feature == "fex.appearance.v1")
                XCTAssertEqual(runner.showsSyncMode, feature == "fex.sync-mode.v1")
                XCTAssertEqual(runner.showsGameMode, feature == "fex.game-mode.v1")
                XCTAssertEqual(runner.showsUnrealSettings, feature == "fex.unreal-settings.v1")
                XCTAssertEqual(runner.showsUnrealVideos, feature == "fex.unreal-videos.v1")
                XCTAssertEqual(ConfigCategory.graphics.matches("DX12", runner: runner), displayEnabled)
                XCTAssertEqual(ConfigCategory.graphics.matches(tr("config.retina_title"), runner: runner), displayEnabled)
                for (required, category, keys) in entries {
                    for key in keys {
                        XCTAssertEqual(category.matches(tr(key), runner: runner), feature == required, "\(feature): \(key)")
                    }
                }
            }
        }
    }

    func testPaletteAndIconControlsAreIndependentOfEachOtherAndOfNativeUI() {
        let base = [darwin, display, "fex.native-menus.v1", "fex.native-progress.v1", "fex.native-font.v1",
                    "fex.native-files.v1", "fex.native-alerts.v1"]
        let palette = "fex.appearance.v1", icons = "fex.metalfx.v1"
        let category = ConfigCategory.appearance
        for extra in [[], [palette + "0"], [palette], [icons], [palette, icons]] {
            let runner = mode(base + extra)
            XCTAssertEqual(runner.showsMacAppearance, extra.contains(palette))
            XCTAssertEqual(runner.showsMacIcons, extra.contains(icons))
            XCTAssertEqual(category.matches("", runner: runner), extra.contains(palette) || extra.contains(icons))
            XCTAssertEqual(category.matches(tr("config.mac_appearance_title"), runner: runner), extra.contains(palette))
            XCTAssertEqual(category.matches(tr("config.mac_icons_title"), runner: runner), extra.contains(icons))
            for key in ["config.mac_appearance_desc", "config.appearance_footnote", "config.live_controls_title",
                        "config.native_troubleshooting_title", "config.mac_font_title", "config.mac_progress_title",
                        "config.mac_menus_title", "config.mac_menu_bar_title", "config.mac_file_dialogs_title",
                        "config.mac_message_boxes_title", "config.mac_pickers_title", "config.mac_shell_title"] {
                XCTAssertFalse(category.matches(tr(key), runner: runner), key)
                XCTAssertTrue(category.matches(tr(key), runner: .standard), key)
            }
        }
        XCTAssertTrue(RunnerSettings.standard.showsMacAppearance)
    }

    func testControlDrawingDescriptionNeedsBothContracts() {
        let palette = "fex.appearance.v1", drawing = "fex.native-controls.v1"
        for extra in [[], [palette], [drawing], [palette, drawing], [palette, drawing + "0"]] {
            let runner = mode([darwin, display] + extra)
            let enabled = extra.contains(palette) && extra.contains(drawing)
            XCTAssertEqual(runner.drawsMacControls, enabled)
            XCTAssertEqual(ConfigCategory.appearance.matches(tr("config.mac_appearance_desc"), runner: runner), enabled)
            XCTAssertFalse(ConfigCategory.appearance.matches(tr("config.live_controls_title"), runner: runner))
        }
    }

    func testPaletteTitleUsesTheShippedLocalizationInEveryLanguage() {
        let key = "config.mac_appearance_title"
        for language in AppLanguage.allCases where language != .system {
            let title = LanguageManager.shared.tr(key, language: language.rawValue)
            XCTAssertNotEqual(title, key, language.rawValue)
            XCTAssertFalse(title.isEmpty, language.rawValue)
        }
    }

    func testFEXSessionReportSearchAndConsentTranslations() {
        let runner = mode([darwin])
        for key in ["title", "start", "scope"] {
            let term = tr("runner.fex.report_" + key)
            XCTAssertTrue(ConfigCategory.performance.matches(term, runner: runner))
            XCTAssertFalse(ConfigCategory.performance.matches(term, runner: .unconfirmedFEX))
        }
        for language in AppLanguage.allCases where language != .system {
            for name in ["title", "start", "scope", "unverified", "sent", "consent", "ended", "game", "failed", "submit"] {
                let key = "runner.fex.report_" + name
                let value = LanguageManager.shared.tr(key, language: language.rawValue)
                XCTAssertNotEqual(value, key, language.rawValue)
                XCTAssertFalse(value.isEmpty, language.rawValue)
            }
        }
    }

    func testSyncPickerUsesBackendNamesWithoutChangingTheStoredChoice() throws {
        let fex = mode([darwin, "fex.sync-mode.v1"])
        let wine = RunnerSettings.standard
        XCTAssertTrue(wine.showsSyncMode)
        for stored in ["standard", "msync"] {
            let data = Data(#"{"syncMode":"\#(stored)"}"#.utf8)
            let settings = try JSONDecoder().decode(PrefixSettings.self, from: data)
            let name = fex.syncModeName(settings.syncMode)
            XCTAssertEqual(name, stored == "standard" ? tr("sync.standard") : "NTSync")
            XCTAssertEqual(wine.syncModeName(settings.syncMode), settings.syncMode.displayName)
            XCTAssertTrue(ConfigCategory.performance.matches(name, runner: fex))
            XCTAssertEqual(settings.syncMode.rawValue, stored)
        }
        XCTAssertTrue(ConfigCategory.performance.matches("ntsync", runner: fex))
        XCTAssertFalse(ConfigCategory.performance.matches("NTSync", runner: wine))
        for hidden in ["MSync", "Mach", tr("sync.msync"), tr("config.msync_note")] {
            XCTAssertFalse(ConfigCategory.performance.matches(hidden, runner: fex), hidden)
        }
    }

    func testGameModeRequiresItsOwnClassificationContractAndNeverEnablesWarmStart() {
        let presentation = [darwin, display, "fex.fullscreen.v1", "fex.shader-overlay.v1", "fex.metalfx.v1",
                            "fex.launch-policy.v1", "fex.pipeline-archive.v1"]
        let graphics = ConfigCategory.graphics
        for extra in [[], ["fex.game-mode.v10"], ["fex.game-mode.v1"]] {
            let runner = mode(presentation + extra)
            XCTAssertEqual(graphics.matches(tr("config.game_mode_title"), runner: runner), extra == ["fex.game-mode.v1"])
            for key in ["config.game_mode_desc", "config.start_wine_ahead_title", "config.start_wine_ahead_desc"] {
                XCTAssertFalse(graphics.matches(tr(key), runner: runner), key)
                XCTAssertTrue(graphics.matches(tr(key), runner: .standard), key)
            }
        }
    }

    func testUnrealSettingsAndVideoDoNotImplyDXMTOverlayOrEachOther() {
        let settings = "fex.unreal-settings.v1", videos = "fex.unreal-videos.v1", overlay = "fex.shader-overlay.v1"
        for features in [[], [settings], [videos], [settings, videos], [overlay], [settings, videos, overlay]] {
            let runner = mode([darwin, display] + features)
            XCTAssertEqual(runner.showsUnrealSettings, features.contains(settings))
            XCTAssertEqual(runner.showsUnrealVideos, features.contains(videos))
            XCTAssertEqual(runner.showsShaderOverlay, features.contains(overlay))
            for key in ["shaderoverlay.card", "runner.fex.tune_compile_desc"] {
                XCTAssertEqual(ConfigCategory.graphics.matches(tr(key), runner: runner), features.contains(overlay), key)
            }
        }
        let wine = RunnerSettings.standard
        XCTAssertTrue(wine.showsUnrealSettings && wine.showsUnrealVideos && wine.showsGameMode)
    }

    func testFullRunnerNeverAdvertisesARMOnlySettingsOrNativeTroubleshooting() {
        let runner = mode([darwin, display, "fex.native-font.v1", "fex.native-progress.v1", "fex.native-menus.v1",
                           "fex.metalfx.v1", "fex.shader-overlay.v1"] + policies)
        XCTAssertTrue(ConfigCategory.appearance.matches(tr("config.mac_icons_title"), runner: runner))
        let wineOnly: [(ConfigCategory, [String])] = [
            (.appearance, ["config.mac_menus_title", "config.mac_menu_bar_title", "config.mac_progress_title",
                           "config.mac_font_title", "config.native_troubleshooting_title"]),
            (.graphics, ["config.pipeline_archive_desc", "shadercache.mesa_limit", "shadercache.clear_all", "config.report_nvidia_title",
                         "config.vulkan_driver_label", "config.dlss_metalfx_title", "config.game_fixes_desc"]),
            (.input, ["config.dualsense_card", "config.ds_bluetooth_title"]),
            (.folders, ["config.folders_footnote"]),
            (.advanced, ["winetricks.detail"])
        ]
        for (category, keys) in wineOnly {
            for key in keys {
                XCTAssertFalse(category.matches(tr(key), runner: runner), key)
                XCTAssertTrue(category.matches(tr(key), runner: .standard), key)
            }
        }
        for key in ["gamefix.kind_depth_bounds", "gamefix.kind_dialogs"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: runner), key)
        }
    }

    func testDownloadsVetoDoesNotTransferConsentAndCanBeExplicitlyRemoved() throws {
        var info = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = RuntimeStore.fexTarget
        info.settings.keepFEXDownloadsInPrefix = false
        info.settings.foldersKeptInPrefix = [.downloads, .desktop]
        var prefix = Prefix(metadata: info, directory: URL(fileURLWithPath: "/example/Guest"))
        let suite = "FineWineTests.FEXDownloads.\(prefix.id.uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let draft = Binding(get: { prefix.metadata.settings }, set: { prefix.metadata.settings = $0 })
        let keep = mode([darwin, "fex.folders.v1"]).downloadsBinding(draft)
        XCTAssertTrue(keep.wrappedValue)
        XCTAssertTrue(try DarwinFEXPlan(settings: info.settings, displayScale: 1).keepDownloads)
        DarwinFEXDownloads.recordChoice(in: prefix, defaults: defaults)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: prefix, defaults: defaults))

        keep.wrappedValue = false
        XCTAssertEqual(info.settings.keepFEXDownloadsInPrefix, prefix.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertNotEqual(info.settings.keepsFEXDownloadsPrivate, prefix.metadata.settings.keepsFEXDownloadsPrivate)
        XCTAssertEqual(prefix.metadata.settings.foldersKeptInPrefix, [.documents, .desktop])
        XCTAssertFalse(try DarwinFEXPlan(settings: prefix.metadata.settings, displayScale: 1).keepDownloads)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: prefix, defaults: defaults))
        DarwinFEXDownloads.recordChoice(in: prefix, defaults: defaults)
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: prefix, defaults: defaults))
        var other = prefix
        other.directory = URL(fileURLWithPath: "/example/Other")
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: other, defaults: defaults))
        other = prefix
        other.metadata.id = UUID()
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: other, defaults: defaults))
        prefix.metadata.settings.foldersKeptInPrefix.append(.downloads)
        XCTAssertTrue(keep.wrappedValue)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: prefix, defaults: defaults))
        DarwinFEXDownloads.recordChoice(in: prefix, defaults: defaults)
        keep.wrappedValue = false
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: prefix, defaults: defaults), "A revoked grant cannot be reused")
    }

    func testSharedSettingsUseIndependentRuntimeCapabilities() {
        let checks: [(String, ConfigCategory, String)] = [
            ("fex.wine-ahead.v1", .graphics, "config.start_wine_ahead_title"),
            ("fex.zero-pages.v1", .performance, "config.zero_pages_title"),
            ("fex.native-display-mode.v1", .graphics, "config.native_display_mode_title"),
            ("fex.restore-gamma.v1", .graphics, "config.restore_gamma_title"),
            ("fex.streamline-log.v1", .diagnostics, "config.streamline_log_title"),
            ("fex.native-shell.v1", .appearance, "config.mac_shell_title"),
            ("fex.live-controls.v1", .appearance, "config.live_controls_title"),
            ("fex.dualsense.v1", .input, "config.ds_edge_title"),
            ("fex.mesa-graphics.v1", .graphics, "config.direct3d_label")
        ]
        for (feature, category, key) in checks {
            let title = tr(key)
            XCTAssertNotEqual(title, key)
            XCTAssertTrue(category.matches(title, runner: .standard), key)
            XCTAssertTrue(category.matches(title, runner: mode([darwin, feature])), key)
            XCTAssertFalse(category.matches(title, runner: mode([darwin, feature + "0"])), key)
        }
        XCTAssertFalse(RunnerSettings.fex.showsFEXWinetricks)
        XCTAssertTrue(mode([darwin, "fex.winetricks-settings.v1"]).showsFEXWinetricks)
    }

    func testFEXDownloadsArePrivateForOldMetadataAndIndependentOfWine() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        settings.foldersKeptInPrefix = [.documents]
        let draft = Binding(get: { settings }, set: { settings = $0 })
        let runner = mode([darwin, "fex.folders.v1"])
        let fex = runner.downloadsBinding(draft)
        let wine = RunnerSettings.standard.downloadsBinding(draft)
        XCTAssertTrue(fex.wrappedValue)
        XCTAssertFalse(wine.wrappedValue)
        fex.wrappedValue = false
        XCTAssertEqual(settings.foldersKeptInPrefix, [.documents])
        wine.wrappedValue = true
        XCTAssertFalse(settings.keepFEXDownloadsInPrefix)
        XCTAssertEqual(settings.foldersKeptInPrefix, [.documents, .downloads])
        fex.wrappedValue = true
        wine.wrappedValue = false
        XCTAssertTrue(settings.keepFEXDownloadsInPrefix)
        XCTAssertEqual(settings.foldersKeptInPrefix, [.documents])
        let label = tr("config.folder_keep_title", ProtectedMacFolder.downloads.displayName)
        XCTAssertTrue(ConfigCategory.folders.matches(label, runner: runner))
        XCTAssertFalse(ConfigCategory.folders.matches(label, runner: .fex))
    }

    func testBackendPickerUsesTheEffectiveChoiceWithoutRewritingImportedSettings() {
        let runner = mode([darwin, "fex.pipeline-archive.v1", "fex.mesa-graphics.v1"])
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxvk
        let draft = Binding(get: { settings }, set: { settings = $0 })
        let picker = runner.graphicsBinding(draft)
        XCTAssertFalse(runner.offers(.dxvk, runtime: nil))
        XCTAssertEqual(picker.wrappedValue, .dxmt)
        XCTAssertEqual(settings.graphicsBackend, .dxvk)
        settings.mesaShaderLimit.input = "bad"
        XCTAssertTrue(runner.validationProblems(for: settings).isEmpty)
        picker.wrappedValue = .wined3d
        XCTAssertTrue(runner.usesMesa(for: settings))
        XCTAssertFalse(runner.validationProblems(for: settings).isEmpty)
        settings.mesaShaderLimit.input = "3"
        settings.pipelineArchiveLimit.input = "bad"
        XCTAssertTrue(runner.validationProblems(for: settings).isEmpty)
        picker.wrappedValue = .dxvk
        XCTAssertEqual(settings.graphicsBackend, .wined3d)
        picker.wrappedValue = .dxmt
        XCTAssertFalse(runner.usesMesa(for: settings))
        XCTAssertFalse(runner.validationProblems(for: settings).isEmpty)
        settings.metalPipelineArchive = false
        XCTAssertTrue(runner.validationProblems(for: settings).isEmpty)
        RunnerSettings.standard.graphicsBinding(draft).wrappedValue = .dxvk
        XCTAssertEqual(settings.graphicsBackend, .dxvk)
    }

    func testOnlyEditableRegistryAndCacheFieldsBlockApply() {
        var settings = PrefixSettings()
        settings.mesaShaderLimit.input = "invalid"
        settings.pipelineArchiveLimit.input = "invalid"
        settings.windowsBuild = "invalid"
        settings.virtualDesktop = VirtualDesktop(width: 1, height: 1)
        settings.dllOverrides = [DLLOverride(name: "", order: .builtin)]
        let registry = mode([darwin, "fex.registry.v1"])
        let archive = mode([darwin, "fex.pipeline-archive.v1"])
        XCTAssertEqual(registry.validationProblems(for: settings).count, 3)
        XCTAssertEqual(archive.validationProblems(for: settings).count, 1)
        XCTAssertTrue(RunnerSettings.fex.validationProblems(for: settings).isEmpty)
        settings.useGlobalPipelineArchiveLimit = true
        XCTAssertTrue(archive.validationProblems(for: settings).isEmpty)
        XCTAssertEqual(RunnerSettings.standard.validationProblems(for: settings), settings.validationProblems())
    }

    func testDebugChannelsMatchThePlanBeforeApplyAndProfileUse() throws {
        var prefix = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        let limit = "+" + String(repeating: "a", count: 1023)
        let cases: [(field: String, effective: String?)] = [
            ("", "-all"), ("-all", "-all"), ("err+all", "err+all"), ("+seh,+tid", "+seh,+tid"), (limit, limit),
            ("abc", nil), ("+seh,", nil), ("+seh\n", nil), (limit + "a", nil)
        ]
        for logging in [false, true] {
            for (field, effective) in cases {
                var settings = PrefixSettings()
                settings.debugChannels = field
                settings.debugLogging = logging
                let problem = effective == nil ? tr("config.fex_debug_invalid") : nil
                for runner in [RunnerSettings.fex, .fexDisplay([])] {
                    XCTAssertEqual(runner.validationProblems(for: settings), [problem].compactMap { $0 }, field.debugDescription)
                }
                XCTAssertTrue(RunnerSettings.standard.validationProblems(for: settings).isEmpty)
                let profile = SettingsProfile(name: "Example", settings: settings)
                for shared in [false, true] {
                    let review = try XCTUnwrap(FEXProfileApplication(prefix: prefix, edited: nil, profile: profile,
                                                                     shared: shared, display: nil, features: []))
                    XCTAssertEqual(review.problem, problem, field.debugDescription)
                }
                if let effective {
                    let expected = logging && effective == "-all" ? PrefixSettings.debugLoggingWineChannels : effective
                    XCTAssertEqual(try DarwinFEXPlan(settings: settings, displayScale: 1).debugChannels, expected)
                } else {
                    XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1))
                }
            }
        }
    }

    func testDebugHelpMatchesTheRunner() {
        XCTAssertTrue(ConfigCategory.diagnostics.matches(tr("config.fex_debug_detail"), runner: .fex))
        XCTAssertFalse(ConfigCategory.diagnostics.matches(tr("config.fex_debug_detail"), runner: .standard))
        XCTAssertTrue(ConfigCategory.diagnostics.matches(tr("config.debug_footnote"), runner: .standard))
        XCTAssertFalse(ConfigCategory.diagnostics.matches(tr("config.debug_footnote"), runner: .fex))
    }

    func testBudgetEditorsFollowInstalledRenderersButLaunchOnlyUsesTheActiveOnes() throws {
        let both = mode([darwin, "fex.pipeline-archive.v1", "fex.mesa-graphics.v1", "fex.d3d9-split.v1"])
        let mesaOnly = mode([darwin, "fex.mesa-graphics.v1"])
        let card = ConfigCategory.graphics
        for key in ["shadercache.mesa_limit", "shadercache.inherit", "shadercache.clear", "shadercache.unlimited"] {
            XCTAssertTrue(card.matches(tr(key), runner: mesaOnly))
            XCTAssertTrue(card.matches(tr(key), runner: both))
        }
        XCTAssertFalse(card.matches(tr("shadercache.archive_limit"), runner: mesaOnly))
        XCTAssertTrue(card.matches(tr("shadercache.fex_backends"), runner: both))
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxmt
        settings.pipelineArchiveLimit = .init(gib: 3)
        settings.mesaShaderLimit = .init(gib: 7)
        func check(_ archive: Bool, _ mesa: Bool) throws {
            XCTAssertEqual(both.usesPipelineArchive(for: settings), archive)
            XCTAssertEqual(both.usesMesaCache(for: settings), mesa)
            let graphics = try DarwinFEXGraphics(settings: settings, splitD3D9: true)
            XCTAssertEqual(graphics.pipelineArchiveMiB, archive ? 3072 : nil)
            XCTAssertEqual(graphics.mesaShaderMiB, mesa ? 7168 : nil)
        }
        try check(true, false)
        settings.fexD3D9Selection = .wined3d
        try check(true, true)
        settings.graphicsBackend = .wined3d
        try check(false, true)
        settings.graphicsBackend = .dxmt
        settings.fexD3D9Selection = nil
        settings.metalPipelineArchive = false
        try check(false, false)
    }

    func testArchiveManagementDoesNotRequireMetalFXOrEnableSharedCacheActions() {
        let archive = mode([darwin, "fex.pipeline-archive.v1"])
        XCTAssertFalse(archive.showsDisplay || archive.showsMetalFX || archive.showsShaderOverlay)
        for key in ["shadercache.clear", "shadercache.kind.dxmtShaders", "shadercache.kind.dxmtPipelines", "shadercache.archive_limit", "shadercache.inherit"] {
            XCTAssertTrue(ConfigCategory.graphics.matches(tr(key), runner: archive), key)
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: .fex), key)
        }
        for key in ["shadercache.clear_all", "shadercache.shared_header", "shadercache.mesa_limit", "shadercache.legacy"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: archive), key)
        }
    }

    func testGameFixSearchAndPickerUseTheSameIndependentReceipts() {
        let launch = "fex.launch-policy.v1", ini = "fex.unreal-settings.v1"
        for features in [[], [launch], [ini], [launch, ini], ["fex.unreal-videos.v1"], [ini + "0"]] {
            let runner = mode([darwin] + features)
            var expected: Set<GameFixKind> = features.contains(launch) ?
                [.heapDelayFree, .heapZeroMemory, .heapTopDown, .processorLimit, .noSHAInOpenSSL,
                 .ignoreStartupShowWindow, .dllOverrides, .launchArguments] : []
            if features.contains(ini) { expected.insert(.unrealEngine) }
            XCTAssertEqual(Set(runner.fexGameFixKinds), expected)
            for key in ["config.game_fixes_title", "gamefix.choose_label"] {
                XCTAssertEqual(ConfigCategory.graphics.matches(tr(key), runner: runner), !expected.isEmpty)
            }
            XCTAssertEqual(ConfigCategory.graphics.matches(tr("gamefix.title_unreal"), runner: runner), features.contains(ini))
            XCTAssertEqual(runner.showsLaunchPolicy, features.contains(launch))
        }
    }

    func testGameFixChoicesPreserveUnrelatedProfileChanges() {
        let original = GameFixChanges(off: [.startupDialogs], added: [.kosmicKrispFakeDepthBounds], processorLimit: 4)
        var changes = original
        let binding = Binding(get: { changes }, set: { changes = $0 })
        XCTAssertTrue(FEXLaunchControls.switches.contains(.ignoreStartupShowWindow))
        XCTAssertTrue(FEXLaunchControls.switches.contains(.noSHAInOpenSSL))
        XCTAssertTrue(Set(FEXLaunchControls.switches).isSubset(of: DarwinFEXLaunchPolicy.switches))
        for kind in mode([darwin] + policies).fexGameFixKinds where kind != .processorLimit {
            let selection = FEXLaunchControls.choice(kind, in: binding)
            selection.wrappedValue = .disabled
            XCTAssertTrue(changes.off.contains(kind))
            selection.wrappedValue = .enabled
            if FEXLaunchControls.switches.contains(kind) {
                XCTAssertTrue(changes.added.contains(kind))
                XCTAssertFalse(changes.off.contains(kind))
            } else {
                XCTAssertEqual(selection.wrappedValue, .disabled, "known-only fixes cannot be added")
            }
            selection.wrappedValue = .automatic
            XCTAssertEqual(changes, original)
        }
    }

    func testProcessorLimitIsSeparateFromBooleanFixes() {
        var changes = GameFixChanges(added: [.heapDelayFree])
        let binding = Binding(get: { changes }, set: { changes = $0 })
        let selection = FEXLaunchControls.choice(.processorLimit, in: binding)
        XCTAssertEqual(selection.wrappedValue, .automatic)
        for count in 1...64 {
            selection.wrappedValue = .processors(count)
            XCTAssertEqual(changes.processorLimit, count)
            XCTAssertEqual(selection.wrappedValue, .processors(count))
        }
        for invalid in [0, 65] {
            selection.wrappedValue = .processors(invalid)
            XCTAssertEqual(changes.processorLimit, 64)
        }
        selection.wrappedValue = .disabled
        XCTAssertNil(changes.processorLimit)
        XCTAssertTrue(changes.off.contains(.processorLimit))
        selection.wrappedValue = .automatic
        XCTAssertEqual(changes, GameFixChanges(added: [.heapDelayFree]))
        let policy = mode([darwin, "fex.launch-policy.v1"])
        for kind in [GameFixKind.processorLimit, .heapDelayFree, .heapZeroMemory, .heapTopDown] {
            let label = FEXLaunchControls.title(kind)
            XCTAssertTrue(ConfigCategory.graphics.matches(label, runner: policy))
            XCTAssertFalse(ConfigCategory.graphics.matches(label, runner: .fex))
        }
        for key in ["WINE_CPU_TOPOLOGY", "WINE_HEAP_DELAY_FREE", "WINE_HEAP_ZERO_MEMORY", "WINE_HEAP_TOP_DOWN"] {
            XCTAssertTrue(ConfigCategory.advanced.matches(key, runner: policy), key)
            XCTAssertFalse(ConfigCategory.advanced.matches(key, runner: .fex), key)
        }
    }

    func testSettingsCheckTheWindowsBudgetOnlyForActiveLaunchOptions() {
        let policy = "fex.launch-policy.v1", logging = "fex.streamline-log.v1"
        let current = mode([darwin, policy, logging])
        var settings = PrefixSettings()
        settings.streamlineLog = true
        settings.environment = (0..<61).map { EnvironmentVariable(name: "App\($0)", value: "ok") }
        settings.environment += [.init(name: "app0", value: "override"), .init(name: "Sl_Log_Name", value: "ignored"),
                                 .init(name: "FINEWINE_PRIVATE", value: "ignored")]
        XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
        settings.environment.append(.init(name: "App61", value: "extra"))
        XCTAssertEqual(current.validationProblems(for: settings).count, 1)
        for runner in [mode([darwin, policy]), mode([darwin, logging]), .fex, .standard] {
            XCTAssertTrue(runner.validationProblems(for: settings).isEmpty)
        }
        settings.streamlineLog = false
        XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
    }

    func testLaunchPolicyDoesNotLeakWineControlsOrEnableProbeEnvironments() {
        let policy = mode([darwin, "fex.launch-policy.v1"])
        let supported = [EnvironmentVariable(name: "WINE_IGNORE_STARTUP_SHOW_WINDOW", value: "1"),
                         EnvironmentVariable(name: "LC_MESSAGES", value: "fr_FR"),
                         EnvironmentVariable(name: "Game_Preference", value: "中文 = value")]
        let variables = supported + ["FINEWINE_MAC_DROPDOWNS", "WINEPREFIX", "Path", "DYLD_INSERT_LIBRARIES", "FEX_MULTIBLOCK"].map {
            EnvironmentVariable(name: $0, value: "0")
        }
        XCTAssertTrue(policy.showsProgramEnvironment(runnerKey: nil))
        XCTAssertFalse(policy.showsProgramEnvironment(runnerKey: "architecture"))
        XCTAssertFalse(RunnerSettings.fex.showsProgramEnvironment(runnerKey: nil))
        XCTAssertEqual(policy.commandEnvironment(variables, onRunner: true), supported)
        XCTAssertEqual(RunnerSettings.standard.commandEnvironment(variables, onRunner: false), variables)
        for mode in [RunnerSettings.standard, .unconfirmedFEX, .fex, .fexDisplay([])] {
            XCTAssertTrue(mode.commandEnvironment(variables, onRunner: true).isEmpty)
        }
        XCTAssertTrue(ConfigCategory.advanced.matches("WINE_IGNORE_STARTUP_SHOW_WINDOW", runner: policy))
        XCTAssertFalse(ConfigCategory.advanced.matches("FINEWINE_MAC_DROPDOWNS", runner: policy))
    }

    func testChromiumSuggestionsAndCommandsNeedExactIndependentSupport() {
        let key = "FINEWINE_CHROMIUM_FLAGS", feature = "fex.chromium-defaults.v1"
        let legacy = mode([darwin, display, "fex.launch-policy.v1", "fex.compatibility-options.v1", feature + "0"])
        let prefix = mode([darwin, feature])
        let current = mode([darwin, feature, "fex.launch-policy.v1"])
        XCTAssertEqual(KnownVariable.named(key)?.value, "none")
        XCTAssertEqual(prefix.environmentSuggestions, [key])
        XCTAssertFalse(ConfigCategory.advanced.matches(key, runner: legacy))
        let reset = [EnvironmentVariable(name: key, value: "")]
        XCTAssertEqual(current.commandEnvironment(reset, onRunner: true), reset)
        XCTAssertTrue(prefix.commandEnvironment(reset, onRunner: true).isEmpty)
        XCTAssertTrue(legacy.commandEnvironment(reset, onRunner: true).isEmpty)
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: key, value: "--invalid")]
        XCTAssertTrue(legacy.validationProblems(for: settings).isEmpty)
        for mode in [prefix, current] {
            XCTAssertTrue(ConfigCategory.advanced.matches(key, runner: mode))
            XCTAssertFalse(mode.supportsFEXVariable(key.lowercased()))
            XCTAssertFalse(mode.supportsFEXVariable("FINEWINE_COMMAND_SHORTCUTS"))
            XCTAssertFalse(mode.validationProblems(for: settings).isEmpty)
        }
        settings.environment += reset
        XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
    }

    func testCompatibilityControlsNeedTheirOwnReceiptAndExactNames() {
        let legacy = mode([darwin, display, "fex.launch-policy.v1", "fex.input.v1", "fex.compatibility-options.v10"])
        let current = mode([darwin, display, "fex.launch-policy.v1", "fex.compatibility-options.v1"])
        let prefixOnly = mode([darwin, "fex.compatibility-options.v1"])
        for name in DarwinFEXLaunchPolicy.compatibilityOptionNames {
            XCTAssertFalse(ConfigCategory.advanced.matches(name, runner: legacy))
            XCTAssertTrue(ConfigCategory.advanced.matches(name, runner: current))
            XCTAssertTrue(ConfigCategory.advanced.matches(name, runner: prefixOnly))
            XCTAssertFalse(current.supportsFEXVariable(name.lowercased()))
            XCTAssertFalse(current.supportsFEXVariable(name + "_PATH"))
            let variables = [EnvironmentVariable(name: name, value: "0")]
            XCTAssertEqual(current.commandEnvironment(variables, onRunner: true), variables)
            XCTAssertTrue(legacy.commandEnvironment(variables, onRunner: true).isEmpty)
            XCTAssertTrue(prefixOnly.commandEnvironment(variables, onRunner: true).isEmpty)
            var settings = PrefixSettings()
            settings.environment = [EnvironmentVariable(name: name, value: "false")]
            XCTAssertFalse(current.validationProblems(for: settings).isEmpty)
            XCTAssertTrue(legacy.validationProblems(for: settings).isEmpty)
        }
        XCTAssertFalse(prefixOnly.supportsFEXVariable("Arbitrary"))
        XCTAssertFalse(current.supportsFEXVariable("FINEWINE_MAC_DROPDOWNS"))
    }

    func testFileMemorySuggestionsAndSearchRequireTheirOwnExactReceipt() throws {
        let feature = "fex.file-memory-options.v1", launch = "fex.launch-policy.v1"
        let defaults = ["WINE_DISABLE_SFN": "1", "WINE_RAM_REPORTING_BIAS": "4096"]
        let prefixOnly = mode([darwin, feature])
        XCTAssertEqual(prefixOnly.environmentSuggestions, Set(defaults.keys))
        XCTAssertFalse(prefixOnly.showsProgramEnvironment(runnerKey: nil))
        let current = mode([darwin, display, launch, feature])
        XCTAssertTrue(current.showsProgramEnvironment(runnerKey: nil))
        XCTAssertFalse(current.showsProgramEnvironment(runnerKey: "architecture"))
        let legacy = mode([darwin, display, launch, "fex.compatibility-options.v1", "fex.chromium-defaults.v1", feature + "0"])
        for (name, value) in defaults {
            let known = try XCTUnwrap(KnownVariable.named(name))
            XCTAssertEqual(known.value, value)
            let variables = [EnvironmentVariable(name: name, value: value)]
            for runner in [current, prefixOnly] {
                XCTAssertTrue(runner.supportsFEXVariable(name))
                XCTAssertFalse(runner.supportsFEXVariable(name.lowercased()))
                XCTAssertFalse(runner.supportsFEXVariable(name + "_PATH"))
                XCTAssertTrue(ConfigCategory.advanced.matches(name.lowercased(), runner: runner))
                XCTAssertTrue(ConfigCategory.advanced.matches(tr(known.descriptionKey), runner: runner))
            }
            for runner in [legacy, .fex, .unconfirmedFEX, mode([darwin, feature], version: 2),
                           mode([darwin, feature], runner: "other")] {
                XCTAssertFalse(runner.environmentSuggestions.contains(name))
                XCTAssertFalse(runner.showsFEXVariable(name))
                XCTAssertFalse(ConfigCategory.advanced.matches(name, runner: runner))
                XCTAssertFalse(ConfigCategory.advanced.matches(tr(known.descriptionKey), runner: runner))
                XCTAssertTrue(runner.commandEnvironment(variables, onRunner: true).isEmpty)
            }
            XCTAssertTrue(prefixOnly.commandEnvironment(variables, onRunner: true).isEmpty)
            XCTAssertEqual(current.commandEnvironment(variables, onRunner: true), variables)
            XCTAssertEqual(RunnerSettings.standard.commandEnvironment(variables, onRunner: false), variables)
        }
    }

    func testFileMemoryValidationIgnoresHiddenRowsAndKeepsProgramResets() {
        let feature = "fex.file-memory-options.v1", launch = "fex.launch-policy.v1"
        let legacy = mode([darwin, launch]), current = mode([darwin, launch, feature])
        let prefixOnly = mode([darwin, feature])
        let sfn = "WINE_DISABLE_SFN", ram = "WINE_RAM_REPORTING_BIAS"
        var settings = PrefixSettings()
        for (name, bad) in [(sfn, "2"), (sfn, "false"), (ram, "-1"), (ram, "1048577"),
                            (ram, "10.5"), (ram, " 16"), (ram, "4096M"), (ram.lowercased(), "1")] {
            settings.environment = [.init(name: name, value: bad)]
            for runner in [current, prefixOnly] {
                XCTAssertTrue(runner.showsFEXVariable(name)) // Even a malformed imported row must be removable.
                XCTAssertNotNil(runner.fileMemoryProblem(in: settings.environment))
                XCTAssertFalse(runner.validationProblems(for: settings).isEmpty)
            }
            XCTAssertTrue(legacy.validationProblems(for: settings).isEmpty)
            XCTAssertTrue(RunnerSettings.standard.validationProblems(for: settings).isEmpty)
        }
        for value in ["", "0", "1"] {
            let reset = [EnvironmentVariable(name: sfn, value: value), EnvironmentVariable(name: ram, value: value)]
            settings.environment = [.init(name: sfn, value: "2"), .init(name: ram, value: "-1")] + reset
            XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
            XCTAssertEqual(current.commandEnvironment(reset, onRunner: true), reset)
        }
        settings.environment = [.init(name: ram, value: "1048576")]
        XCTAssertTrue(current.validationProblems(for: settings).isEmpty)
    }

    func testOrdinaryVariablesReachTheWindowsChildNotGuestControls() throws {
        let mode = mode([darwin, "fex.launch-policy.v1"])
        let variables = [EnvironmentVariable(name: "MyGameFlag", value: "自定义 = value"),
                         EnvironmentVariable(name: "FINEWINE_MAC_FONT", value: "0")]
        let environment = mode.commandEnvironment(variables, onRunner: true)
        let launch: [String: Any] = ["executable": "app.exe", "isCommand": true,
                                     "environment": environment.map { ["name": $0.name, "value": $0.value] }]
        let input = try JSONSerialization.data(withJSONObject: ["settings": [:], "launch": launch])
        let plan = try DarwinFEXLaunchPolicy(input: input, displayScale: 1)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        XCTAssertEqual(wire["windowsEnvironment"] as? [String: String], ["MyGameFlag": "自定义 = value"])
        XCTAssertEqual(wire["guestEnvironment"] as? [String: String], [:])
    }
}
