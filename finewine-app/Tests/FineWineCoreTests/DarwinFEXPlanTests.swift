import XCTest
@testable import FineWineCore

final class DarwinFEXPlanTests: XCTestCase {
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

    func testManualScaleDoesNotGrantMetalFXOrAlterNativeSettings() throws {
        var settings = PrefixSettings()
        XCTAssertEqual(try DarwinFEXPlan(settings: settings, displayScale: 2).renderPercent, 100)
        settings.renderSizeEnabled = true
        XCTAssertTrue(settings.metalFXUpscaling)
        XCTAssertNil(settings.effectiveRenderScale)
        for (input, expected) in [(25, 50), (75, 75), (100, 95)] {
            settings.renderScale = input
            let plan = try DarwinFEXPlan(settings: settings, displayScale: 2)
            XCTAssertEqual(plan.renderPercent, expected)
            XCTAssertEqual(plan.dpi, 192)
            XCTAssertNil(settings.effectiveRenderScale)
        }
        settings.automaticDPI = false
        settings.dpi = 481
        XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 2))
    }
}
