// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXRegistryTests: XCTestCase {
    private typealias Plan = DarwinFEXRegistry

    private func text(_ data: Data) throws -> String {
        XCTAssertEqual(Array(data.prefix(2)), [0xff, 0xfe])
        return try XCTUnwrap(String(data: data.dropFirst(2), encoding: .utf16LittleEndian))
    }

    func testUntrackedPrefixGetsOnlySelectedWindowsValuesAndDPI() throws {
        for version in WindowsVersion.allCases {
            var settings = PrefixSettings()
            settings.windowsVersion = version
            settings.environment = [EnvironmentVariable(name: "not for this runner", value: "private")]
            settings.leftOptionIsAlt.toggle()
            let plan = try Plan(settings: settings, displayScale: 2)
            var expected: [RegistryEdit] = [.string(PrefixSettings.wineKey, "Version", version.rawValue)]
            if let build = version.defaultBuild {
                expected += [.dword(PrefixSettings.wineKey, "VersionBuild", try XCTUnwrap(UInt32(build))),
                             .string(PrefixSettings.currentVersionKey, "CurrentBuild", build),
                             .string(PrefixSettings.currentVersionKey, "CurrentBuildNumber", build)]
            }
            expected.append(.dword(PrefixSettings.desktopKey, "LogPixels", 192))
            XCTAssertEqual(plan.data, RegistryFile.data(expected))
            XCTAssertEqual(plan.cacheData, plan.data)
            XCTAssertEqual(plan.state.managedBuild, version.defaultBuild != nil)
            XCTAssertFalse(plan.state.managedDesktop)
            XCTAssertTrue(plan.state.overrides.isEmpty)
        }
    }

    func testPaletteSeedingRefreshAndRemovalAreSeparateFromSystemFontAndDPI() throws {
        var settings = PrefixSettings()
        let dark = MacAppearance(isDark: true, accentRed: 1, accentGreen: 2, accentBlue: 3)
        func next(_ previous: Plan.State?, appearance: MacAppearance) throws -> Plan {
            try Plan(settings: settings, displayScale: appearance.displayScale, replacing: previous, appearance: appearance)
        }
        let first = try next(nil, appearance: .standard)
        XCTAssertTrue(try text(first.data).contains(#""ButtonFace"="236 236 236""#))
        let changed = try next(first.state, appearance: dark)
        XCTAssertNotEqual(changed.cacheData, first.cacheData)
        XCTAssertTrue(try text(changed.data).contains(#""Hilight"="1 2 3""#))
        XCTAssertTrue(try text(changed.data).contains(#""ThemeActive"="0""#))
        var scale = dark
        scale.displayScale = 1
        let dpi = try next(changed.state, appearance: scale)
        XCTAssertFalse(try text(dpi.data).contains("Hilight"))
        XCTAssertNotEqual(dpi.cacheData, changed.cacheData)
        let same = try next(dpi.state, appearance: scale)
        XCTAssertEqual(same.cacheData, dpi.cacheData)
        XCTAssertEqual(same.state, dpi.state)
        settings.macAppearance = false
        let off = try next(changed.state, appearance: dark)
        XCTAssertTrue(try text(off.data).contains(#""ButtonFace"=-"#))
        XCTAssertTrue(try text(off.data).contains(#""ThemeActive"="1""#))
        for key in ["FontSubstitutes", "WindowMetrics", "MenuFont", "FontSmoothing", "Codepages"] {
            XCTAssertFalse(try text(off.data).contains(key))
        }
        let repeatOff = try next(off.state, appearance: .standard)
        XCTAssertEqual(repeatOff.data, off.cacheData)
        XCTAssertFalse(try text(repeatOff.data).contains("ButtonFace"))
        settings.macAppearance = true
        XCTAssertEqual(try next(off.state, appearance: .standard).data, first.data)
    }

    func testOldOrLostReceiptsDoNotAssumeOwnershipOfExistingColors() throws {
        let legacy = try JSONDecoder().decode(Plan.State.self, from: Data(
            #"{"version":1,"overrides":[],"managedBuild":false,"managedDesktop":false}"#.utf8))
        for old in [nil, legacy] {
            var settings = PrefixSettings()
            let kept = try Plan(settings: settings, displayScale: 2, replacing: old, appearance: .standard,
                                existingPrefix: true)
            XCTAssertEqual(kept.state.palette, .preserved)
            XCTAssertFalse(try text(kept.data).contains("ButtonFace"))
            settings.macAppearance = false
            let off = try Plan(settings: settings, displayScale: 2, replacing: kept.state, appearance: .standard)
            XCTAssertEqual(off.state.palette, .disabled)
            XCTAssertFalse(try text(off.data).contains("ButtonFace"))
            settings.macAppearance = true
            let on = try Plan(settings: settings, displayScale: 2, replacing: off.state, appearance: .standard)
            XCTAssertTrue(try text(on.data).contains("ButtonFace"))
        }
    }

    func testBuildRollbackIsOneShotAndUsesTheDestinationVersion() throws {
        var settings = PrefixSettings()
        let initial = try Plan(settings: settings, displayScale: 1)
        settings.windowsBuild = "22555"
        let custom = try Plan(settings: settings, displayScale: 1, replacing: initial.state)
        XCTAssertTrue(try text(custom.data).contains("\"CurrentBuild\"=\"22555\"\r\n"))
        XCTAssertTrue(try text(custom.data).contains("\"CurrentBuildNumber\"=\"22555\"\r\n"))
        settings.windowsBuild = ""
        XCTAssertEqual(try Plan(settings: settings, displayScale: 1, replacing: custom.state), initial)

        for previous in [initial.state, custom.state] {
            settings.windowsVersion = .win7
            let reset = try Plan(settings: settings, displayScale: 1, replacing: previous)
            let build = settings.windowsVersion.wineBuild
            XCTAssertEqual(reset.data, RegistryFile.data([
                .string(PrefixSettings.wineKey, "Version", settings.windowsVersion.rawValue),
                .delete(PrefixSettings.wineKey, "VersionBuild"),
                .string(PrefixSettings.currentVersionKey, "CurrentBuild", build),
                .string(PrefixSettings.currentVersionKey, "CurrentBuildNumber", build),
                settings.dpiEdit(displayScale: 1)
            ]))
            let settled = try Plan(settings: settings, displayScale: 1, replacing: reset.state)
            XCTAssertFalse(try text(settled.data).contains("CurrentBuild"))
            XCTAssertEqual(reset.cacheData, settled.data)
            XCTAssertEqual(settled.cacheData, reset.cacheData)
        }
    }

    func testOverridesReplaceDisableAndRemoveOnlyPreviouslyOwnedNames() throws {
        var settings = PrefixSettings()
        settings.dllOverrides = [DLLOverride(name: " Net.DLL ", order: .native),
                                 DLLOverride(name: "net.dll.dll", order: .nativeThenBuiltin),
                                 DLLOverride(name: "helper.EXE", order: .disabled)]
        let first = try Plan(settings: settings, displayScale: 1)
        XCTAssertEqual(first.state.overrides, ["helper.exe", "net", "net.dll"])
        XCTAssertTrue(try text(first.data).contains("\"helper.exe\"=\"\"\r\n"))

        settings.dllOverrides = [DLLOverride(name: "NET", order: .builtinThenNative),
                                 DLLOverride(name: "新增.DLL", order: .disabled)]
        let changed = try Plan(settings: settings, displayScale: 1, replacing: first.state)
        let script = try text(changed.data)
        XCTAssertTrue(script.contains("\"helper.exe\"=-\r\n"))
        XCTAssertTrue(script.contains("\"net.dll\"=-\r\n"))
        XCTAssertFalse(script.contains("\"net\"=-"))
        XCTAssertTrue(script.contains("\"net\"=\"builtin,native\"\r\n"))
        XCTAssertTrue(script.contains("\"新增\"=\"\"\r\n"))
        XCTAssertFalse(script.contains("[-"))
        let settled = try Plan(settings: settings, displayScale: 1, replacing: changed.state)
        XCTAssertFalse(try text(settled.data).contains("=-"))
        XCTAssertEqual(changed.cacheData, settled.data)
    }

    func testCacheIgnoresRowIDsAndOrderingButNotOrderPolicyOrDPI() throws {
        var settings = PrefixSettings()
        settings.dllOverrides = [DLLOverride(name: "B.dll", order: .builtin), DLLOverride(name: "a", order: .native)]
        let first = try Plan(settings: settings, displayScale: 1)
        settings.dllOverrides = [DLLOverride(name: "A.dll", order: .native), DLLOverride(name: " b ", order: .builtin)]
        XCTAssertEqual(try Plan(settings: settings, displayScale: 1, replacing: first.state), first)
        XCTAssertNotEqual(try Plan(settings: settings, displayScale: 2).cacheData, first.cacheData)
        settings.dllOverrides[0].order = .disabled
        let disabled = try Plan(settings: settings, displayScale: 1, replacing: first.state)
        XCTAssertEqual(first.state, disabled.state)
        XCTAssertNotEqual(first.cacheData, disabled.cacheData)
        XCTAssertEqual(disabled.data, disabled.cacheData)
    }

    func testTransitionMatchesSharedEditsWithoutMacDriverFontsOrAppearance() throws {
        var before = PrefixSettings()
        before.virtualDesktop = VirtualDesktop(width: 1280, height: 720)
        before.dllOverrides = [DLLOverride(name: #"C:\Tools\Old.dll"#, order: .native)]
        let applied = try Plan(settings: before, displayScale: 2)
        var after = PrefixSettings()
        after.windowsVersion = .win10
        after.macAppearance = false
        after.dllOverrides = [DLLOverride(name: "Example.exe", order: .builtin)]
        let plan = try Plan(settings: after, displayScale: 1, replacing: applied.state)
        let allowed = [PrefixSettings.wineKey, PrefixSettings.currentVersionKey, PrefixSettings.overridesKey,
                       PrefixSettings.desktopKey, PrefixSettings.explorerKey, PrefixSettings.desktopsKey]
        let shared = after.registryEdits(replacing: before, displayScale: 1).filter { allowed.contains($0.key) }
        XCTAssertEqual(plan.data, RegistryFile.data(shared + [.delete(PrefixSettings.wineKey, "VersionBuild")]))
        XCTAssertTrue(try text(plan.data).contains(#""c:\\tools\\old"=-"#))
        XCTAssertFalse(try text(plan.cacheData).contains("old"))
    }

    func testVirtualDesktopMatchesWineAndOnlyClearsTheManagedSelector() throws {
        var settings = PrefixSettings()
        let legacy = try Plan(settings: settings, displayScale: 1)
        XCTAssertFalse(try text(legacy.data).contains("Explorer"))
        XCTAssertTrue(settings.registryEdits().contains(.delete(PrefixSettings.explorerKey, "Desktop")))
        settings.virtualDesktop = VirtualDesktop(width: 1600, height: 900)
        let enabled = try Plan(settings: settings, displayScale: 1, replacing: legacy.state)
        XCTAssertTrue(try text(enabled.data).contains("\"Desktop\"=\"Default\""))
        XCTAssertTrue(try text(enabled.data).contains("\"Default\"=\"1600x900\""))
        settings.virtualDesktop?.width = 1440
        let resized = try Plan(settings: settings, displayScale: 1, replacing: enabled.state)
        XCTAssertNotEqual(resized.cacheData, enabled.cacheData)
        XCTAssertTrue(try text(resized.data).contains("\"Default\"=\"1440x900\""))
        settings.virtualDesktop = nil
        let off = try Plan(settings: settings, displayScale: 1, replacing: resized.state)
        XCTAssertTrue(try text(off.data).contains("\"Desktop\"=-\r\n"))
        XCTAssertFalse(try text(off.data).contains("\\Desktops"))
        XCTAssertEqual(off.cacheData, legacy.data)
        XCTAssertEqual(try Plan(settings: settings, displayScale: 1, replacing: off.state), legacy)
    }

    func testOldManualDPIAndAutomaticRetinaFollowSharedWinePolicy() throws {
        for json in [#"{"dpi":144}"#, #"{"automaticDPI":true,"dpi":144}"#, #"{"retinaMode":false}"#] {
            let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(json.utf8))
            let plan = try Plan(settings: settings, displayScale: 2)
            let expected = settings.registryEdits(displayScale: 2).filter {
                [PrefixSettings.wineKey, PrefixSettings.currentVersionKey, PrefixSettings.desktopKey].contains($0.key)
            }
            XCTAssertEqual(plan.data, RegistryFile.data(expected + [.dword(PrefixSettings.wineKey, "VersionBuild", 26100)]))
        }
    }

    func testWireCarriesOnlyVersionedOwnershipAndBase64Scripts() throws {
        var settings = PrefixSettings()
        settings.dllOverrides = [DLLOverride(name: "Old.DLL", order: .native)]
        let plan = try Plan(settings: settings, displayScale: 1)
        let encoded = try JSONEncoder().encode(plan)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(wire.keys), ["data", "cacheData", "state"])
        XCTAssertEqual(wire["data"] as? String, plan.data.base64EncodedString())
        XCTAssertEqual(wire["cacheData"] as? String, plan.cacheData.base64EncodedString())
        let state = try XCTUnwrap(wire["state"] as? [String: Any])
        XCTAssertEqual(Set(state.keys), ["version", "managedBuild", "overrides", "managedDesktop"])
        XCTAssertEqual(state["version"] as? Int, 1)
        XCTAssertEqual(Plan.feature, "fex.registry.v1")
        let saved = try JSONDecoder().decode(Plan.State.self, from: JSONSerialization.data(withJSONObject: state))
        settings.dllOverrides = []
        let next = try Plan(settings: settings, displayScale: 1, replacing: saved)
        XCTAssertTrue(try text(next.data).contains("\"old\"=-\r\n"))
    }

    func testRejectsInvalidSettingsAndUntrustedRemovalNames() throws {
        var settings = PrefixSettings()
        for scale in [0, -1, Double.nan, Double.infinity] {
            XCTAssertThrowsError(try Plan(settings: settings, displayScale: scale))
        }
        settings.automaticDPI = false
        settings.dpi = PrefixSettings.dpiRange.upperBound + 1
        XCTAssertThrowsError(try Plan(settings: settings, displayScale: 1))
        settings.automaticDPI = true
        settings.windowsBuild = "1\r\n[bad]"
        XCTAssertThrowsError(try Plan(settings: settings, displayScale: 1))
        settings.windowsBuild = ""
        for width in [1, Int.max] {
            settings.virtualDesktop = VirtualDesktop(width: width, height: 768)
            XCTAssertThrowsError(try Plan(settings: settings, displayScale: 1))
        }
        settings.virtualDesktop = nil
        for names in [[""], [".dll"], ["A", " a.dll "], ["a\0b"], ["a\r\n[bad]"], ["a\u{2028}b"]] {
            settings.dllOverrides = names.map { DLLOverride(name: $0, order: .native) }
            XCTAssertThrowsError(try Plan(settings: settings, displayScale: 1))
        }
        settings.dllOverrides = []
        for old in [Plan.State(version: Plan.version + 1, managedBuild: true, overrides: [], managedDesktop: true),
                    Plan.State(version: Plan.version, managedBuild: false, overrides: ["a\n[bad]"], managedDesktop: false)] {
            XCTAssertThrowsError(try Plan(settings: settings, displayScale: 1, replacing: old))
        }
    }
}
