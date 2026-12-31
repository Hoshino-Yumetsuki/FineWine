import XCTest
@testable import FineWineCore

final class DarwinFEXPlanTests: XCTestCase {
    func testInitialPaletteSharesOnlyWineColorsAndThemeWithNativeWine() throws {
        var settings = PrefixSettings()
        let dpi = settings.dpiEdit(displayScale: 2)
        let dpiOnly = RegistryFile.data([dpi])
        XCTAssertEqual(try DarwinFEXPlan(settings: settings, displayScale: 2).registry, dpiOnly)
        for dark in [false, true] {
            let appearance = MacAppearance(isDark: dark, accentRed: 9, accentGreen: 81, accentBlue: 201)
            let plan = try DarwinFEXPlan(settings: settings, displayScale: 2, initialAppearance: appearance)
            let palette = MacStyle.registryEdits(for: appearance).filter {
                $0.key == MacStyle.colorsKey || ($0.key == MacStyle.themeKey && $0.name == "ThemeActive")
            }
            XCTAssertEqual(plan.registry, dpiOnly)
            XCTAssertEqual(plan.initialColors, RegistryFile.data(palette))
            XCTAssertTrue(palette.allSatisfy { if case .setString = $0.action { return true }; return false })
            XCTAssertTrue(palette.contains(.string(MacStyle.colorsKey, "ButtonFace", dark ? "50 50 50" : "236 236 236")))
            XCTAssertTrue(palette.contains(.string(MacStyle.colorsKey, "InfoWindow", dark ? "60 60 60" : "246 246 246")))
            XCTAssertTrue(palette.contains(.string(MacStyle.colorsKey, "Hilight", "9 81 201")))
            XCTAssertTrue(palette.contains(.string(MacStyle.themeKey, "ThemeActive", dark ? "0" : "1")))
        }
        settings.macAppearance = false
        settings.macSystemFont = false
        let off = try DarwinFEXPlan(settings: settings, displayScale: 2, initialAppearance: .standard)
        XCTAssertEqual(off.registry, dpiOnly)
        XCTAssertNil(off.initialColors)
        XCTAssertFalse(off.macSystemFont)
    }

    func testCommonDPIAndBackwardCompatibility() throws {
        for (json, backing, dpi) in [("{}", 2.0, 192), ("{}", 1.0, 96),
                                      (#"{"retinaMode":false}"#, 2.0, 96),
                                      (#"{"dpi":144}"#, 2.0, 144),
                                      (#"{"dpi":144,"automaticDPI":true}"#, 2.0, 192)] {
            let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(json.utf8))
            let plan = try DarwinFEXPlan(settings: settings, displayScale: backing)
            XCTAssertEqual(plan.dpi, dpi)
            let edits = settings.registryEdits(displayScale: backing).filter { $0.name == "LogPixels" }
            XCTAssertEqual(plan.registry, RegistryFile.data(edits))
        }
    }

    func testCommonCompilerAndDiagnosticOptionsWithoutIdentityOverrides() throws {
        var settings = PrefixSettings()
        settings.fastX87 = true
        settings.checkRewrittenCode = true
        settings.translateSingleBlocks = true
        settings.debugLogging = true
        settings.environment = [EnvironmentVariable(name: "FEX_MULTIBLOCK", value: "1"),
                                EnvironmentVariable(name: "WINEDEBUG", value: "+unwanted")]
        let plan = try DarwinFEXPlan(settings: settings, displayScale: 1)
        XCTAssertEqual(plan.fex, ["--fex-config", "COMPACTBLOCKRECORDS=1", "--smc=full",
                                   "--fex-config", "MULTIBLOCK=0", "--fex-config", "X87REDUCEDPRECISION=1"])
        XCTAssertEqual(plan.debugChannels, PrefixSettings.debugLoggingWineChannels)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plan), as: UTF8.self).contains("unwanted"))
        settings.debugChannels = "fixme-all,trace+service,trace+loaddll"
        XCTAssertEqual(try DarwinFEXPlan(settings: settings, displayScale: 2).debugChannels, settings.debugChannels)
        for invalid in ["+dll\n", "+dll,", "+dll;echo", "++dll", "+" + String(repeating: "a", count: 1024)] {
            settings.debugChannels = invalid
            XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1))
        }
    }

    func testNativeWindowPreferencesAreSharedWithoutForwardingEnvironment() throws {
        var settings = PrefixSettings()
        let defaults = try DarwinFEXPlan(settings: settings, displayScale: 2)
        XCTAssertFalse(defaults.metalHUD)
        XCTAssertTrue(defaults.roundedWindows)
        settings.metalHUD = true
        settings.roundedWindows = false
        let changed = try DarwinFEXPlan(settings: settings, displayScale: 2)
        XCTAssertTrue(changed.metalHUD)
        XCTAssertFalse(changed.roundedWindows)
        XCTAssertEqual(changed.fex, defaults.fex)
        XCTAssertEqual(changed.dpi, defaults.dpi)
    }

    func testNativeMenuPlanUsesPrefixSwitchesAndOnlyTheDropdownOptOut() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        let defaults = try DarwinFEXPlan(settings: settings, displayScale: 1)
        XCTAssertTrue(defaults.macMenus && defaults.macMenuBar && defaults.macDropdowns)
        settings.environment = ["FINEWINE_MAC_MENUS", "FINEWINE_MAC_MENU_BAR", "FINEWINE_MENU_ANSWER",
                                "FINEWINE_MENU_ANSWER_DELAY", "FINEWINE_MAC_DROPDOWNS"].map {
            EnvironmentVariable(name: $0, value: "unwanted")
        }
        for menus in [false, true] {
            for bar in [false, true] {
                settings.macMenus = menus
                settings.macMenuBar = bar
                let saved = try JSONDecoder().decode(PrefixSettings.self, from: JSONEncoder().encode(settings))
                let plan = try DarwinFEXPlan(settings: saved, displayScale: 1)
                let data = try JSONEncoder().encode(plan)
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(wire["macMenus"] as? Bool, menus)
                XCTAssertEqual(wire["macMenuBar"] as? Bool, bar)
                XCTAssertEqual(wire["macDropdowns"] as? Bool, true)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("unwanted"))
            }
        }
        for value in ["0", "1", "0 ", ""] {
            settings.environment.append(EnvironmentVariable(name: "FINEWINE_MAC_DROPDOWNS", value: value))
            let plan = try DarwinFEXPlan(settings: settings, displayScale: 1)
            XCTAssertEqual(plan.macDropdowns, value != "0")
        }
    }

    func testNativeProgressUsesOnlyThePrefixSwitch() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(try DarwinFEXPlan(settings: settings, displayScale: 1).macProgressPanels)
        settings.environment = [EnvironmentVariable(name: "FINEWINE_NATIVE_PROGRESS", value: "0"),
                                EnvironmentVariable(name: "FINEWINE_WINEBOOT_WAIT", value: "0")]
        for enabled in [true, false] {
            settings.macProgressPanels = enabled
            let saved = try JSONDecoder().decode(PrefixSettings.self, from: JSONEncoder().encode(settings))
            let plan = try DarwinFEXPlan(settings: saved, displayScale: 1)
            let data = try JSONEncoder().encode(plan)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(wire["macProgressPanels"] as? Bool, enabled)
            XCTAssertTrue(plan.macMenus && plan.macMenuBar && plan.macDropdowns)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("FINEWINE_"))
        }
    }

    func testFullScreenModeUsesPrefixPolicyAndWireSpelling() throws {
        for (json, expected) in [("{}", "space"), (#"{"fullScreenMode":"unknown"}"#, "space"),
                                 (#"{"fullScreenMode":"space"}"#, "space"),
                                 (#"{"fullScreenMode":"borderless"}"#, "borderless"),
                                 (#"{"fullScreenMode":"exclusive"}"#, "exclusive")] {
            var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(json.utf8))
            settings.environment = [EnvironmentVariable(name: "FINEWINE_FULLSCREEN", value: "unwanted")]
            let plan = try DarwinFEXPlan(settings: settings, displayScale: 2)
            XCTAssertEqual(plan.fullScreenMode, settings.fullScreenMode)
            let data = try JSONEncoder().encode(plan)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(wire["fullScreenMode"] as? String, expected, json)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("unwanted"))
        }
    }

    func testDisplayPreferencesUseBooleansWithoutEnvironmentOrIdentityOverrides() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        let defaults = try DarwinFEXPlan(settings: settings, displayScale: 2)
        XCTAssertTrue(defaults.metalFXUpscaling)
        XCTAssertTrue(defaults.tuneShaderCompilation)
        XCTAssertTrue(defaults.macStyleIcons)
        settings.environment = ["FINEWINE_SHADER_OVERLAY", "FINEWINE_SHADER_NOTIFY", "FINEWINE_MAC_ICONS",
                                "FINEWINE_PROGRAM_NAME", "FINEWINE_METALFX_AUTO", "DXMT_CONFIG"].map {
            EnvironmentVariable(name: $0, value: "unwanted")
        }
        settings.skipUnrealShaderSetup = true
        settings.metalPipelineArchive = false
        for i in 0..<8 {
            settings.metalFXUpscaling = i & 1 != 0
            settings.tuneShaderCompilation = i & 2 != 0
            settings.macStyleIcons = i & 4 != 0
            let plan = try DarwinFEXPlan(settings: settings, displayScale: 2)
            let data = try JSONEncoder().encode(plan)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(wire["metalFXUpscaling"] as? Bool, settings.metalFXUpscaling)
            XCTAssertEqual(wire["tuneShaderCompilation"] as? Bool, settings.tuneShaderCompilation)
            XCTAssertEqual(wire["macStyleIcons"] as? Bool, settings.macStyleIcons)
            XCTAssertTrue(Set(wire.keys).isDisjoint(with: ["programName", "programIdentity", "environment", "metalPipelineArchive",
                                                          "skipUnrealShaderSetup", "shaderOverlay", "shaderNotify"]))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("unwanted"))
            XCTAssertEqual(plan.fex, defaults.fex)
            XCTAssertEqual(plan.registry, defaults.registry)
            XCTAssertEqual(plan.renderPercent, 100)
        }
    }

    func testFEXPresentationTextDescribesOnlyTheNativeGraphicsPath() throws {
        for language in AppLanguage.allCases where language != .system {
            let code = language.rawValue
            let bundle = try XCTUnwrap(LanguageManager.bundle(for: code))
            for key in ["metalfx", "tune_compile", "shader_overlay", "mac_icons"] {
                let detail = bundle.localizedString(forKey: "runner.fex.\(key)_desc", value: "missing", table: nil)
                XCTAssertNotEqual(detail, "missing", "\(code): \(key)")
                for other in ["Unreal", "Engine.ini", "Vulkan", "KosmicKrisp", "%@"] {
                    XCTAssertFalse(detail.contains(other), "\(code): \(detail)")
                }
                if key == "metalfx" { XCTAssertTrue(detail.contains("Direct3D") && detail.contains("MetalFX"), code) }
                if key == "tune_compile" { XCTAssertTrue(detail.contains("Metal") && detail.contains("DXMT"), code) }
            }
        }
    }

    func testManualScaleIsIndependentOfMetalFXAndDoesNotAlterNativeSettings() throws {
        var settings = PrefixSettings()
        XCTAssertEqual(try DarwinFEXPlan(settings: settings, displayScale: 2).renderPercent, 100)
        settings.renderSizeEnabled = true
        XCTAssertTrue(settings.metalFXUpscaling)
        XCTAssertNil(settings.effectiveRenderScale)
        for upscale in [true, false] {
            settings.metalFXUpscaling = upscale
            for (input, expected) in [(25, 50), (75, 75), (100, 95)] {
                settings.renderScale = input
                let plan = try DarwinFEXPlan(settings: settings, displayScale: 2)
                XCTAssertEqual(plan.metalFXUpscaling, upscale)
                XCTAssertEqual(plan.renderPercent, expected)
                XCTAssertEqual(plan.dpi, 192)
                XCTAssertEqual(settings.effectiveRenderScale, upscale ? nil : expected)
            }
        }
        settings.automaticDPI = false
        settings.dpi = 481
        XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 2))
    }
}
