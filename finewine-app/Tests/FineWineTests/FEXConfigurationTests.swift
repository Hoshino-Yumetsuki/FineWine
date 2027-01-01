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
                            "fex.audio-period.v1", "fex.pipeline-archive.v1"]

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
            XCTAssertFalse(ConfigCategory.input.matches("", runner: old))
            XCTAssertFalse(ConfigCategory.folders.matches("", runner: old))
            XCTAssertFalse(ConfigCategory.advanced.matches(tr("config.env_card"), runner: old))
        }
    }

    func testIndependentSettingsAndSearchWithAndWithoutDisplay() {
        let entries: [(String, ConfigCategory, [String])] = [
            ("fex.registry.v1", .general, ["config.win_version_label", "config.build_number_label", "config.build_number_detail"]),
            ("fex.registry.v1", .advanced, ["config.dll_overrides_card", "config.add_override", "config.order_label"]),
            ("fex.registry.v1", .graphics, ["config.virtual_desktop_title", "config.virtual_desktop_desc"]),
            ("fex.launch-policy.v1", .graphics, ["config.game_fixes_title", "gamefix.choose_label", "gamefix.title_arguments",
                                              "gamefix.title_dlls", "gamefix.kind_show_window", "gamefix.kind_no_sha"]),
            ("fex.launch-policy.v1", .advanced, ["config.env_card", "editor.add_variable"]),
            ("fex.folders.v1", .folders, ["config.folder_keep_title", "config.folder_keep_desc"]),
            ("fex.input.v1", .input, ["config.left_opt_alt", "config.right_opt_alt", "config.raw_mouse_title", "config.raw_mouse_desc"]),
            ("fex.audio-period.v1", .performance, ["config.audio_period_title"]),
            ("fex.pipeline-archive.v1", .graphics, ["config.pipeline_archive_title", "shadercache.archive_limit", "shadercache.unlimited"])
        ]
        for displayEnabled in [false, true] {
            let base = displayEnabled ? [darwin, display] : [darwin]
            for feature in policies {
                let runner = mode(base + [feature])
                XCTAssertTrue(runner.usesFEX)
                XCTAssertFalse(runner.showsWineSettings)
                XCTAssertEqual(runner.showsDisplay, displayEnabled)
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
        for key in ["gamefix.kind_depth_bounds", "gamefix.title_unreal", "gamefix.kind_dialogs"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: runner), key)
        }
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

    func testArchiveManagementDoesNotRequireMetalFXOrEnableSharedCacheActions() {
        let archive = mode([darwin, "fex.pipeline-archive.v1"])
        XCTAssertFalse(archive.showsDisplay || archive.showsMetalFX || archive.showsShaderOverlay)
        for key in ["shadercache.clear", "shadercache.kind.dxmt", "shadercache.archive_limit", "shadercache.inherit"] {
            XCTAssertTrue(ConfigCategory.graphics.matches(tr(key), runner: archive), key)
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: .fex), key)
        }
        for key in ["shadercache.clear_all", "shadercache.shared_header", "shadercache.mesa_limit", "shadercache.legacy"] {
            XCTAssertFalse(ConfigCategory.graphics.matches(tr(key), runner: archive), key)
        }
    }

    func testGameFixChoicesPreserveUnrelatedProfileChanges() {
        let original = GameFixChanges(off: [.unrealEngine], added: [.kosmicKrispFakeDepthBounds], processorLimit: 4)
        var changes = original
        let binding = Binding(get: { changes }, set: { changes = $0 })
        XCTAssertTrue(FEXLaunchControls.switches.contains(.ignoreStartupShowWindow))
        XCTAssertTrue(FEXLaunchControls.switches.contains(.noSHAInOpenSSL))
        XCTAssertTrue(Set(FEXLaunchControls.switches).isSubset(of: DarwinFEXLaunchPolicy.switches))
        XCTAssertEqual(Set(FEXLaunchControls.knownOnly), [.launchArguments, .dllOverrides])
        for kind in FEXLaunchControls.switches + FEXLaunchControls.knownOnly {
            let selection = FEXLaunchControls.choice(kind, in: binding)
            selection.wrappedValue = .disabled
            XCTAssertTrue(changes.off.contains(kind))
            if FEXLaunchControls.switches.contains(kind) {
                selection.wrappedValue = .enabled
                XCTAssertTrue(changes.added.contains(kind))
                XCTAssertFalse(changes.off.contains(kind))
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
