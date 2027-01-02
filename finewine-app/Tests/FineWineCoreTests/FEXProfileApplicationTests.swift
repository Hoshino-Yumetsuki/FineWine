// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class FEXProfileApplicationTests: XCTestCase {
    private var target: PrefixMetadata {
        var prefix = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        return prefix
    }

    private func application(_ settings: PrefixSettings, prefix: PrefixMetadata? = nil, draft: PrefixSettings? = nil,
                             shared: Bool = true, display: Set<RunnerHello.FEXDisplayFeature>? = nil,
                             features: Set<RunnerHello.FEXSettingsFeature> = []) throws -> FEXProfileApplication {
        try XCTUnwrap(FEXProfileApplication(prefix: prefix ?? target, edited: draft,
                                            profile: SettingsProfile(id: "fixture", name: "Example", settings: settings),
                                            shared: shared, display: display, features: features))
    }

    func testRejectsWineOtherRunnersAndWrongTarget() {
        let profile = SettingsProfile(name: "Example", settings: PrefixSettings())
        for (runtime, id) in [("wine", "x64"), ("vm", "x64"), (RuntimeStore.fexRunnerID, "other"),
                              (RuntimeStore.fexRunnerID, nil)] as [(String, String?)] {
            var prefix = target
            prefix.runtimeID = runtime
            prefix.runnerTarget = id
            XCTAssertNil(FEXProfileApplication(prefix: prefix, edited: nil, profile: profile, shared: true,
                                               display: [.metalFX], features: [.registry]))
        }
    }

    func testImportAndLocalCopyCannotGrantHostAccess() throws {
        var proposed = PrefixSettings()
        proposed.keepFEXDownloadsInPrefix = false
        proposed.foldersKeptInPrefix = [.documents]
        proposed.fastX87 = true
        for shared in [true, false] {
            let review = try application(proposed, draft: proposed, shared: shared, features: [.folders])
            XCTAssertTrue(review.profile.settings.keepFEXDownloadsInPrefix)
            XCTAssertTrue(review.profile.settings.fastX87)
            XCTAssertEqual(review.profile.id, "fixture")
        }
        var existing = target
        existing.settings.keepFEXDownloadsInPrefix = false
        let imported = try application(proposed, prefix: existing, features: [.folders])
        XCTAssertTrue(imported.profile.settings.keepFEXDownloadsInPrefix)
        XCTAssertFalse(try application(proposed, prefix: existing, shared: false).profile.settings.keepFEXDownloadsInPrefix)
        existing.settings.foldersKeptInPrefix.append(.downloads)
        let blocked = try application(proposed, prefix: existing, shared: false, features: [.folders])
        XCTAssertTrue(blocked.profile.settings.keepsFEXDownloadsPrivate)
        XCTAssertFalse(proposed.keepFEXDownloadsInPrefix)
    }

    func testPreviewDoesNotPromiseToReplaceLocalFolderChoices() throws {
        var existing = target
        existing.settings.foldersKeptInPrefix = [.documents, .desktop]
        existing.settings.keepFEXDownloadsInPrefix = false
        var proposed = PrefixSettings()
        proposed.foldersKeptInPrefix = [.documents, .downloads]
        for shared in [true, false] {
            let review = try application(proposed, prefix: existing, shared: shared, features: [.folders])
            XCTAssertTrue(review.changes.isEmpty)
            XCTAssertTrue(review.storedOnly.isEmpty)
            XCTAssertEqual(review.profile.settings, proposed, "The portable copy must not inherit a local grant")
            var draft = existing.settings
            draft.keepsFEXDownloadsPrivate = true
            let withDraft = try application(proposed, prefix: existing, draft: draft, shared: shared, features: [.folders])
            XCTAssertEqual(withDraft.storedOnly, SettingsChanges.summary(from: draft, to: existing.settings))
        }
    }

    func testFEXProfileMatchAndUpdateDoNotCopyLocalFolderChoicesBackToWine() {
        var original = PrefixSettings()
        original.foldersKeptInPrefix = [.documents, .desktop, .downloads]
        original.macFileDialogs = false
        let profile = SettingsProfile(name: "Portable", settings: original)
        var draft = original
        draft.foldersKeptInPrefix = [.documents]
        draft.keepsFEXDownloadsPrivate = false
        XCTAssertTrue(FEXProfileApplication.matches(profile, draft: draft))
        XCTAssertTrue(FEXProfileApplication.portableSettings(draft).keepFEXDownloadsInPrefix)
        draft.fastX87 = true
        XCTAssertFalse(FEXProfileApplication.matches(profile, draft: draft))
        let updated = FEXProfileApplication.portableSettings(draft, updating: profile)
        original.fastX87 = true
        XCTAssertEqual(updated, original)
        XCTAssertFalse(draft.keepsFEXDownloadsPrivate)
    }

    func testOnlyTheActualModeChangeIsReportedWhenDormantChoicesMoveBetweenGroups() throws {
        var stored = target
        stored.settings.dualSenseXInput = .pad
        stored.settings.dualSenseTriggerL2Strength = 6
        stored.settings.dualSenseTriggerReplace = true
        stored.settings.mesaShaderLimit.input = "8"
        stored.settings.pipelineArchiveLimit.input = "20"
        stored.settings.environment = [.init(name: DarwinFEXGuestOptions.mesa, value: "512M")]
        var proposed = stored.settings
        proposed.dualSenseAsDualShock4 = true
        proposed.dualSenseTriggerL2 = .weapon
        proposed.graphicsBackend = .wined3d
        for (old, new) in [(stored.settings, proposed), (proposed, stored.settings)] {
            var prefix = target
            prefix.settings = old
            let review = try application(new, prefix: prefix, features: [.dualSense, .guestOptions, .mesaGraphics, .pipelineArchive])
            XCTAssertTrue(review.storedOnly.isEmpty, "\(review.storedOnly)")
            XCTAssertEqual(review.changes, SettingsChanges.summary(from: old, to: new))
            XCTAssertEqual(review.profile.settings, new)
        }
    }

    func testFEXSyncPreviewUsesThePickerNameWithoutChangingPortableMSync() throws {
        var existing = target
        existing.settings.syncMode = .standard
        let settings = PrefixSettings()
        let review = try application(settings, prefix: existing, features: [.syncMode])
        XCTAssertEqual(review.changes, [tr("profile.change_value", tr("config.sync_label"), "NTSync")])
        XCTAssertEqual(review.profile.settings.syncMode, .msync)
        let wine = SettingsChanges.summary(from: existing.settings, to: settings)
        XCTAssertEqual(wine, [tr("profile.change_value", tr("config.sync_label"), SyncMode.msync.displayName)])
        let old = try application(settings, prefix: existing)
        XCTAssertTrue(old.changes.isEmpty)
        XCTAssertEqual(old.storedOnly, wine)
    }

    func testFEXPreviewUsesTheWindowsWinnerButKeepsThePortableRows() throws {
        var prefix = target
        let first = EnvironmentVariable(name: "GameFlag", value: "first")
        let last = EnvironmentVariable(name: "GAMEFLAG", value: "last")
        prefix.settings.environment = [first, last]
        var proposed = PrefixSettings()
        proposed.environment = [last, first]
        let review = try application(proposed, prefix: prefix, features: [.launchPolicy])
        XCTAssertEqual(review.changes, [tr("profile.change_env_set", "GameFlag=first")])
        XCTAssertTrue(review.storedOnly.isEmpty)
        XCTAssertEqual(review.profile.settings.environment, [last, first])
        XCTAssertTrue(SettingsChanges.summary(from: prefix.settings, to: proposed).isEmpty, "Wine names are case-sensitive")
        let removed = try application(PrefixSettings(), prefix: prefix, features: [.launchPolicy])
        XCTAssertEqual(removed.changes, [tr("profile.change_env_removed", "GAMEFLAG")])
        let discarded = try application(prefix.settings, prefix: prefix, draft: proposed, features: [.launchPolicy])
        XCTAssertEqual(discarded.changes, [tr("profile.change_env_set", "GAMEFLAG=last")])
    }

    func testNativeSyscallsPreviewMatchesTheExactLastPrefixValueNotAProgramOverride() throws {
        let key = "WINE_HACK_NATIVE_SYSCALLS"
        var settings = PrefixSettings()
        settings.environment = [.init(name: key, value: "0"), .init(name: key, value: "1"), .init(name: key.lowercased(), value: "0")]
        let review = try application(settings, features: [.launchPolicy])
        XCTAssertEqual(review.changes, [tr("profile.change_env_set", key + "=1")])
        XCTAssertEqual(review.storedOnly, [tr("profile.change_env_set", key.lowercased() + "=0")])
        XCTAssertEqual(review.profile.settings, settings)
        XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key, features: [.launchPolicy]))
        var checked = review.profile.settings
        checked.matchAudioDevicePeriod = false
        let launch: [String: Any] = ["executable": "Example.exe", "isCommand": false,
                                     "environment": [["name": key, "value": "0"]]]
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(checked))
        let data = try JSONSerialization.data(withJSONObject: ["settings": raw, "launch": launch])
        let wire = try JSONEncoder().encode(DarwinFEXLaunchPolicy(input: data, displayScale: 1))
        let plan = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: Any])
        XCTAssertEqual(plan["nativeSyscalls"] as? Bool, true)
        XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
    }

    func testDormantControllerChoicesSurviveProfileRoundTripWithoutBeingAdvertisedAsActive() throws {
        var settings = PrefixSettings()
        settings.dualSenseAsDualShock4 = true
        settings.dualSenseXInput = .pad
        settings.dualSenseTriggerL2Strength = 5
        settings.dualSenseTriggerReplace = true
        var active = PrefixSettings()
        active.dualSenseAsDualShock4 = true
        var other = settings
        other.dualSenseAsDualShock4 = false
        let review = try application(settings, features: [.dualSense])
        XCTAssertEqual(review.changes, SettingsChanges.summary(from: PrefixSettings(), to: active))
        XCTAssertEqual(review.storedOnly, SettingsChanges.summary(from: PrefixSettings(), to: other))
        XCTAssertTrue(review.storedOnly.contains { $0.contains(tr("config.ds_xinput_label")) })
        XCTAssertTrue(review.storedOnly.contains { $0.contains(tr("config.ds_trigger_l2_label")) && $0.contains("5") })
        let data = try JSONEncoder().encode(review.profile)
        var restored = try JSONDecoder().decode(SettingsProfile.self, from: data).settings
        XCTAssertEqual(restored, settings)
        XCTAssertEqual(restored.displayedXInput, .off)
        XCTAssertFalse(restored.dualSenseVariables().contains { $0.0 == "FINEWINE_DS_XINPUT" })
        restored.dualSenseAsDualShock4 = false
        restored.dualSenseTriggerL2 = .resist
        XCTAssertEqual(restored.displayedXInput, .pad)
        XCTAssertTrue(restored.dualSenseVariables().contains { $0.1 == "resist@5" })
        XCTAssertTrue(try application(restored, features: [.dualSense]).storedOnly.isEmpty)
    }

    func testDisplayReceiptsDoNotTurnBundledFeaturesIntoSwitches() throws {
        var supported = PrefixSettings()
        supported.metalHUD = true
        supported.automaticDPI = false
        supported.dpi = 144
        var profile = supported
        profile.macMenus = false
        profile.macSystemFont = false
        profile.metalFXUpscaling = false
        var unused = PrefixSettings()
        unused.macMenus = false
        unused.macSystemFont = false
        unused.metalFXUpscaling = false
        let result = try application(profile, display: [.metalHUD, .nativeMenus, .nativeFont])
        XCTAssertEqual(result.changes, SettingsChanges.summary(from: PrefixSettings(), to: supported))
        XCTAssertEqual(result.storedOnly, SettingsChanges.summary(from: PrefixSettings(), to: unused))
        XCTAssertEqual(result.profile.settings, profile)
        XCTAssertTrue(try application(profile).changes.isEmpty)
    }

    func testAppearanceReceiptOnlyMakesTheSystemPaletteEffective() throws {
        let baseline = PrefixSettings()
        var palette = baseline
        palette.macAppearance = false
        var other = baseline
        other.macStyleIcons = false
        other.macMenus = false
        other.macMenuBar = false
        other.macProgressPanels = false
        other.macSystemFont = false
        other.macFileDialogs = false
        other.macMessageBoxes = false
        other.macColorFontPanels = false
        other.liveMacControls = true
        var profile = other
        profile.macAppearance = false

        let native: Set<RunnerHello.FEXDisplayFeature> = [.nativeMenus, .nativeProgress, .nativeFont, .nativeFiles, .nativeAlerts]
        let old = try application(profile, display: native)
        XCTAssertTrue(old.changes.isEmpty)
        XCTAssertEqual(old.storedOnly, SettingsChanges.summary(from: baseline, to: profile))
        let supported = try application(profile, display: native, features: [.appearance])
        XCTAssertEqual(supported.changes, SettingsChanges.summary(from: baseline, to: palette))
        XCTAssertEqual(supported.storedOnly, SettingsChanges.summary(from: baseline, to: other))
        XCTAssertEqual(supported.profile.settings, profile)

        let draftOnly = try application(baseline, draft: palette, features: [.appearance])
        XCTAssertEqual(draftOnly.changes, SettingsChanges.summary(from: palette, to: baseline))
        XCTAssertTrue(draftOnly.storedOnly.isEmpty)
    }

    func testRegistryAndCompilerReachPlanWhileInactiveValuesSurvive() throws {
        var settings = PrefixSettings()
        settings.windowsVersion = .win10
        settings.windowsBuild = "19045"
        settings.checkRewrittenCode = true
        settings.useGlobalMesaShaderLimit = false
        settings.mesaShaderLimit.input = "invalid"
        settings.metalPipelineArchive = false
        settings.matchAudioDevicePeriod = false
        let result = try application(settings, features: [.registry])
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.profile.settings, settings)
        let encoded = try JSONEncoder().encode(result.profile)
        let decoded = try JSONDecoder().decode(SettingsProfile.self, from: encoded)
        let plan = try DarwinFEXPlan(settings: decoded.settings, displayScale: 1)
        XCTAssertTrue(plan.fex.contains("--smc=full"))
        XCTAssertTrue(plan.wineRegistry.state.managedBuild)
        XCTAssertTrue(try XCTUnwrap(String(data: plan.wineRegistry.data, encoding: .utf16LittleEndian)).contains("19045"))
        settings.windowsBuild = "invalid"
        XCTAssertNotNil(try application(settings, features: [.registry]).problem)
        XCTAssertNil(try application(settings).problem)
    }

    func testProfileUsesOnlyNegotiatedWindowsVariablesInTheLaunchBudget() throws {
        let features: Set<RunnerHello.FEXSettingsFeature> = [.launchPolicy, .streamlineLog]
        var settings = PrefixSettings()
        settings.streamlineLog = true
        settings.environment = (0..<61).map { EnvironmentVariable(name: "App\($0)", value: "ok") }
        settings.environment += [.init(name: "aPP0", value: "override"), .init(name: "sl_log_level", value: "off"),
                                 .init(name: "FINEWINE_PRIVATE", value: "ignored")]
        XCTAssertNil(try application(settings, features: features).problem)
        settings.environment.append(.init(name: "App61", value: "extra"))
        XCTAssertNotNil(try application(settings, features: features).problem)
        XCTAssertNil(try application(settings, features: [.launchPolicy]).problem)
        XCTAssertNil(try application(settings, features: [.streamlineLog]).problem)
        XCTAssertNil(try application(settings).problem)
    }

    func testLaunchVariablesAndGameFixesSplitBySupportedSubset() throws {
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: "LANG", value: "ja_JP.UTF-8"),
                                EnvironmentVariable(name: "EXAMPLE_SETTING", value: "blue"),
                                EnvironmentVariable(name: "FEX_MULTIBLOCK", value: "0")]
        settings.gameFixChanges.added = [.kosmicKrispFakeDepthBounds, .ignoreStartupShowWindow]
        settings.gameFixChanges.off = [.unrealEngine, .launchArguments]
        settings.gameFixChanges.processorLimit = 4
        var supported = PrefixSettings()
        supported.environment = [settings.environment[0]]
        let legacy = try application(settings, display: [.locale])
        XCTAssertEqual(legacy.changes, SettingsChanges.summary(from: PrefixSettings(), to: supported))
        supported.environment.append(settings.environment[1])
        supported.gameFixChanges.added = [.ignoreStartupShowWindow]
        supported.gameFixChanges.off = [.launchArguments]
        var unused = PrefixSettings()
        unused.environment = [settings.environment[2]]
        unused.gameFixChanges = GameFixChanges(off: [.unrealEngine], added: [.kosmicKrispFakeDepthBounds])
        if DarwinFEXLaunchPolicy.switches.contains(.processorLimit) { supported.gameFixChanges.processorLimit = 4 }
        else { unused.gameFixChanges.processorLimit = 4 }
        let result = try application(settings, display: [.locale], features: [.launchPolicy])
        XCTAssertEqual(result.changes, SettingsChanges.summary(from: PrefixSettings(), to: supported))
        XCTAssertEqual(result.storedOnly, SettingsChanges.summary(from: PrefixSettings(), to: unused))
        XCTAssertEqual(result.profile.settings, settings)
    }

    func testGameFixMasterAndKnownOnlyIniOptOutFollowTheirConsumers() throws {
        var ini = PrefixSettings(), other = PrefixSettings()
        ini.gameFixes = false
        ini.gameFixChanges.off = [.unrealEngine]
        other.gameFixChanges = GameFixChanges(off: [.startupDialogs, .dllOverrides],
                                              added: [.heapDelayFree, .kosmicKrispFakeDepthBounds], processorLimit: 3)
        var settings = other
        settings.gameFixes = false
        settings.gameFixChanges.off.insert(.unrealEngine)
        let review = try application(settings, features: [.unrealSettings])
        XCTAssertEqual(review.changes, SettingsChanges.summary(from: target.settings, to: ini))
        XCTAssertEqual(review.storedOnly, SettingsChanges.summary(from: target.settings, to: other))
        XCTAssertTrue(try application(settings, features: [.unrealVideos]).changes.isEmpty)
        let full = try application(settings, features: [.unrealSettings, .launchPolicy])
        other.gameFixChanges = GameFixChanges(off: [.startupDialogs], added: [.kosmicKrispFakeDepthBounds])
        XCTAssertEqual(full.storedOnly, SettingsChanges.summary(from: target.settings, to: other))
        XCTAssertEqual(full.profile.settings, settings)
    }

    func testCompatibilityOptionsArePreviewedOnlyWithTheirOwnReceipt() throws {
        var options = PrefixSettings()
        options.environment = [EnvironmentVariable(name: "FINEWINE_COMMAND_SHORTCUTS", value: "0"),
                               EnvironmentVariable(name: "FINEWINE_KEEP_CAMERA_ROWS", value: "1"),
                               EnvironmentVariable(name: "FINEWINE_DUALSTACK_IPV4_OPTIONS", value: "0")]
        var ordinary = PrefixSettings()
        ordinary.environment = [EnvironmentVariable(name: "GameSetting", value: "yes")]
        var settings = options
        settings.environment += ordinary.environment
        let optionChanges = SettingsChanges.summary(from: PrefixSettings(), to: options)
        let ordinaryChanges = SettingsChanges.summary(from: PrefixSettings(), to: ordinary)
        let old = try application(settings, display: [.fullScreenModes], features: [.launchPolicy, .input])
        XCTAssertEqual(old.changes, ordinaryChanges)
        XCTAssertEqual(old.storedOnly, optionChanges)
        XCTAssertEqual(old.profile.settings, settings)
        let prefixOnly = try application(settings, features: [.compatibilityOptions])
        XCTAssertEqual(prefixOnly.changes, optionChanges)
        XCTAssertEqual(prefixOnly.storedOnly, ordinaryChanges)
        let current = try application(settings, features: [.compatibilityOptions, .launchPolicy])
        XCTAssertEqual(current.changes, SettingsChanges.summary(from: PrefixSettings(), to: settings))
        XCTAssertTrue(current.storedOnly.isEmpty)
        XCTAssertNil(current.problem)
    }

    func testChromiumPreviewFollowsTheSeparateCapabilityEvenForPrefixOnlyTools() throws {
        let key = "FINEWINE_CHROMIUM_FLAGS"
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: key, value: "--invalid-private")]
        let old = try application(settings, features: [.launchPolicy, .compatibilityOptions])
        XCTAssertTrue(old.changes.isEmpty)
        XCTAssertEqual(old.storedOnly.count, 1)
        XCTAssertNil(old.problem)
        let message = try XCTUnwrap(application(settings, features: [.chromiumDefaults]).problem)
        XCTAssertFalse(message.contains("invalid-private"))
        settings.environment.append(EnvironmentVariable(name: key, value: "none"))
        for features: Set<RunnerHello.FEXSettingsFeature> in [[.chromiumDefaults], [.launchPolicy, .chromiumDefaults]] {
            let current = try application(settings, features: features)
            XCTAssertEqual(current.changes.count, 1)
            XCTAssertTrue(current.storedOnly.isEmpty)
            XCTAssertNil(current.problem)
            XCTAssertEqual(current.profile.settings, settings)
        }
    }

    func testFileMemoryProfileRequiresIndependentSupportAndValidatesOnlyActiveValues() throws {
        var settings = PrefixSettings()
        settings.environment = [.init(name: "WINE_RAM_REPORTING_BIAS", value: "private-invalid"),
                                .init(name: "WINE_DISABLE_SFN", value: "1")]
        let old = try application(settings, features: [.launchPolicy, .compatibilityOptions, .chromiumDefaults])
        XCTAssertEqual(old.storedOnly, SettingsChanges.summary(from: PrefixSettings(), to: settings))
        XCTAssertTrue(old.changes.isEmpty)
        XCTAssertNil(old.problem)
        let problem = try XCTUnwrap(application(settings, features: [.fileMemoryOptions]).problem)
        XCTAssertFalse(problem.contains("private-invalid"))
        settings.environment.append(.init(name: "WINE_RAM_REPORTING_BIAS", value: ""))
        for features: Set<RunnerHello.FEXSettingsFeature> in [[.fileMemoryOptions], [.fileMemoryOptions, .launchPolicy]] {
            let current = try application(settings, features: features)
            XCTAssertEqual(current.changes, SettingsChanges.summary(from: PrefixSettings(), to: settings))
            XCTAssertTrue(current.storedOnly.isEmpty)
            XCTAssertEqual(current.profile.settings, settings)
            XCTAssertNil(current.problem)
        }
        settings.environment.append(.init(name: "wine_disable_sfn", value: "0"))
        XCTAssertNotNil(try application(settings, features: [.fileMemoryOptions]).problem)
        XCTAssertNil(try application(settings, features: [.launchPolicy]).problem)
    }

    func testCompatibilityPreviewValidatesOnlyTheEffectiveNegotiatedValue() throws {
        let name = "FINEWINE_KEEP_CAMERA_ROWS"
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: name, value: "private-invalid")]
        XCTAssertNil(try application(settings, features: [.launchPolicy]).problem)
        let problem = try XCTUnwrap(application(settings, features: [.compatibilityOptions]).problem)
        XCTAssertFalse(problem.contains("private-invalid"))
        settings.environment.append(EnvironmentVariable(name: name, value: "0"))
        settings.environment.append(EnvironmentVariable(name: name.lowercased(), value: "1"))
        let review = try application(settings, features: [.compatibilityOptions, .launchPolicy])
        XCTAssertNil(review.problem)
        XCTAssertEqual(review.changes.count, 1)
        XCTAssertEqual(review.storedOnly.count, 1)
        XCTAssertEqual(review.profile.settings, settings)
    }

    func testReviewedSettingsReachTheLaunchPolicyWithoutForwardingHostKeys() throws {
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: "EXAMPLE_SETTING", value: "blue"),
                                EnvironmentVariable(name: "DYLD_LIBRARY_PATH", value: "private-test-value")]
        settings.gameFixChanges.added = [.ignoreStartupShowWindow]
        settings.metalPipelineArchive = false
        settings.matchAudioDevicePeriod = false
        let review = try application(settings, features: [.launchPolicy])
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(review.profile.settings))
        let data = try JSONSerialization.data(withJSONObject: ["settings": raw,
            "launch": ["executable": "Example.exe", "isCommand": false] as [String: Any]])
        let policy = try DarwinFEXLaunchPolicy(input: data, displayScale: 1)
        let output = try JSONEncoder().encode(policy)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let windows = try XCTUnwrap(values["windowsEnvironment"] as? [String: String])
        let guest = try XCTUnwrap(values["guestEnvironment"] as? [String: String])
        XCTAssertEqual(windows, ["EXAMPLE_SETTING": "blue"])
        XCTAssertEqual(guest["WINE_IGNORE_STARTUP_SHOW_WINDOW"], "1")
        XCTAssertNil(guest["EXAMPLE_SETTING"])
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("private-test-value"))
    }

    func testSharedSplitD3D9ProfileKeepsThePrimaryAndValidatesOnlyNegotiatedMesa() throws {
        let sandbox = Sandbox()
        let store = ProfileStore(paths: sandbox.paths)
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxvk
        settings.useDefaultD3D9 = false
        settings.mesaShaderLimit.input = "5"
        settings.environment = [.init(name: DarwinFEXGuestOptions.mesa, value: "256M")]
        let file = sandbox.root.appendingPathComponent("split.finewine")
        try store.export(SettingsProfile(name: "Mixed", settings: settings), to: file)
        let imported = try store.importProfile(from: file)
        let saved = try XCTUnwrap(store.profile(id: imported.id)).settings
        XCTAssertEqual(saved, settings)

        let features: Set<RunnerHello.FEXSettingsFeature> = [.mesaGraphics, .splitD3D9, .guestOptions]
        var active = saved, inactive = PrefixSettings()
        active.graphicsBackend = .dxmt
        inactive.graphicsBackend = .dxvk
        let review = try application(saved, features: features)
        XCTAssertEqual(review.changes, SettingsChanges.summary(from: target.settings, to: active))
        XCTAssertEqual(review.storedOnly, SettingsChanges.summary(from: target.settings, to: inactive))
        XCTAssertEqual(review.profile.settings, settings)
        XCTAssertNil(review.problem)
        settings.environment[0].value = "invalid"
        XCTAssertNotNil(try application(settings, features: features).problem)
        for missing in [RunnerHello.FEXSettingsFeature.mesaGraphics, .splitD3D9] {
            let old = try application(settings, features: features.subtracting([missing]))
            XCTAssertTrue(old.changes.isEmpty)
            XCTAssertNil(old.problem)
            XCTAssertEqual(old.storedOnly, SettingsChanges.summary(from: target.settings, to: settings))
        }
    }

    func testReplacingUnsupportedD3D9DoesNotAlsoReportAStoredReset() throws {
        var prefix = target
        prefix.settings.direct3D9Backend = .dxvk
        prefix.settings.useDefaultD3D9 = false
        var draft = prefix.settings
        draft.direct3D9Backend = .mtld3d
        var split = PrefixSettings()
        split.useDefaultD3D9 = false
        let features: Set<RunnerHello.FEXSettingsFeature> = [.mesaGraphics, .splitD3D9]
        let result = try application(split, prefix: prefix, draft: draft, features: features)
        XCTAssertEqual(result.changes, SettingsChanges.summary(from: target.settings, to: split))
        XCTAssertTrue(result.storedOnly.isEmpty, "\(result.storedOnly)")

        let reset = try application(PrefixSettings(), prefix: prefix, draft: split, features: features)
        XCTAssertEqual(reset.changes, SettingsChanges.summary(from: split, to: PrefixSettings()))
        XCTAssertTrue(reset.storedOnly.isEmpty, "\(reset.storedOnly)")

        let unsupported = try application(draft, draft: split, features: features)
        XCTAssertEqual(unsupported.changes, reset.changes)
        XCTAssertEqual(unsupported.storedOnly, SettingsChanges.summary(from: target.settings, to: draft))
        XCTAssertEqual(unsupported.profile.settings, draft)
    }

    func testChangingOnlyThePrimaryDoesNotInventAD3D9Change() throws {
        let features: Set<RunnerHello.FEXSettingsFeature> = [.mesaGraphics, .splitD3D9]
        var split = PrefixSettings()
        split.useDefaultD3D9 = false
        var software = split
        software.graphicsBackend = .wined3d
        for (from, to) in [(split, software), (software, split)] {
            var prefix = target
            prefix.settings = from
            let result = try application(to, prefix: prefix, features: features)
            XCTAssertEqual(result.changes, SettingsChanges.summary(from: from, to: to))
            XCTAssertTrue(result.storedOnly.isEmpty, "\(result.storedOnly)")
            XCTAssertEqual(result.profile.settings, to)
        }
    }

    func testGraphicsPreviewSeparatesUnsupportedBackendsAndInactiveBudgets() throws {
        let features: Set<RunnerHello.FEXSettingsFeature> = [.mesaGraphics, .pipelineArchive]
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxvk
        settings.mesaShaderLimit.input = "invalid"
        let dxvk = try application(settings, features: features)
        XCTAssertTrue(dxvk.changes.isEmpty)
        XCTAssertEqual(dxvk.storedOnly, SettingsChanges.summary(from: target.settings, to: settings))
        XCTAssertNil(dxvk.problem)
        XCTAssertEqual(dxvk.profile.settings, settings)

        settings.graphicsBackend = .wined3d
        XCTAssertNotNil(try application(settings, features: features).problem)
        settings.mesaShaderLimit.input = "4"
        var unsupported = PrefixSettings()
        unsupported.pipelineArchiveLimit.input = "invalid"
        var software = settings
        software.pipelineArchiveLimit = unsupported.pipelineArchiveLimit
        let active = try application(software, features: features)
        XCTAssertNil(active.problem)
        XCTAssertEqual(active.changes, SettingsChanges.summary(from: target.settings, to: settings))
        XCTAssertEqual(active.storedOnly, SettingsChanges.summary(from: target.settings, to: unsupported))
        XCTAssertEqual(active.profile.settings, software)
        XCTAssertNotNil(try application(software, features: [.pipelineArchive]).problem)
    }

    func testInheritedArchiveBudgetDoesNotValidateTheDormantManualInput() throws {
        var settings = PrefixSettings()
        settings.pipelineArchiveLimit.input = "invalid"
        settings.useGlobalPipelineArchiveLimit = true
        let inherited = try application(settings, features: [.pipelineArchive])
        XCTAssertNil(inherited.problem)
        XCTAssertTrue(inherited.storedOnly.isEmpty)
        XCTAssertTrue(inherited.profile.settings.useGlobalPipelineArchiveLimit)
        settings.useGlobalPipelineArchiveLimit = false
        let manual = try application(settings, features: [.pipelineArchive])
        XCTAssertNotNil(manual.problem)
        XCTAssertTrue(manual.storedOnly.isEmpty)
        XCTAssertEqual(manual.changes, SettingsChanges.summary(from: target.settings, to: settings))
        XCTAssertNil(try application(settings).problem)
    }

    func testDiscardedDraftIsShownInBothGroups() throws {
        var draft = PrefixSettings()
        draft.rawMouse = true
        draft.macFileDialogs = false
        let result = try application(PrefixSettings(), draft: draft, features: [.input])
        XCTAssertEqual(result.changes.count, 1)
        XCTAssertEqual(result.storedOnly.count, 1)
        XCTAssertNotEqual(result.changes, result.storedOnly)
        XCTAssertEqual(result.profile.settings, PrefixSettings())
    }
}
