// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// A profile is stored in full. Only the preview is split: unsupported preferences must
/// stay visible to the user and survive a later export, not be fed to the runner as overrides.
public struct FEXProfileApplication {
    /// Exact names read from the prefix by DarwinFEXPlan, not a general WINE_* grant.
    public static let nativeSyscalls = "WINE_HACK_NATIVE_SYSCALLS"
    public static let localeVariables: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"]

    public let profile: SettingsProfile
    public let changes: [String]
    public let storedOnly: [String]
    public let problem: String?

    /// Only Apply on the prefix's Folders card owns the local access decision.
    /// Keep the portable Wine folder list when updating a profile from FEX.
    public static func portableSettings(_ draft: PrefixSettings, updating profile: SettingsProfile? = nil) -> PrefixSettings {
        var copy = draft
        if let profile { copy.foldersKeptInPrefix = profile.settings.foldersKeptInPrefix }
        copy.keepFEXDownloadsInPrefix = true
        return copy
    }

    public static func matches(_ profile: SettingsProfile, draft: PrefixSettings) -> Bool {
        var applied = profile.settings
        applied.preserveFEXFolders(from: draft)
        return applied == draft
    }

    /// The caller supplies the capabilities of the confirmed runner for this prefix.
    public init?(prefix: PrefixMetadata, edited: PrefixSettings?, profile: SettingsProfile, shared: Bool,
                 display: Set<RunnerHello.FEXDisplayFeature>?, features: Set<RunnerHello.FEXSettingsFeature>) {
        guard FEXProgramDraft.supports(prefix) else { return nil }
        var reviewed = profile
        // Never transfer a grant, including from an old local copy of an imported profile.
        // A pending edit is not consent. Only the prefix's own settings can enable sharing.
        if shared || prefix.settings.keepsFEXDownloadsPrivate { reviewed.settings.keepFEXDownloadsInPrefix = true }
        self.profile = reviewed

        // Compare the picker in one group across the saved, edited and proposed settings.
        // Moving it between groups would also report an imaginary reset to Default.
        let split = DarwinFEXGraphics.separateD3D9
        let compareSplit = features.isSuperset(of: [.mesaGraphics, .splitD3D9])
            && DarwinFEXGraphics.canSplitD3D9(reviewed.settings)
            && (split(reviewed.settings) || split(prefix.settings) || edited.map(split) == true)
        let partition = Partition(display: display, features: features, target: reviewed.settings,
                                  splitTarget: compareSplit ? reviewed.settings.direct3D9Backend : nil)
        let before = partition.split(prefix.settings)
        let draft = edited.map(partition.split)
        // The imported copy stays portable. AppModel.apply keeps both local folder
        // preferences, so neither can be a change caused by the proposed profile.
        var applied = reviewed.settings
        applied.preserveFEXFolders(from: prefix.settings)
        let after = partition.split(applied)
        changes = SettingsChanges.summary(from: before.used, edited: draft?.used, to: after.used, fex: true)
        storedOnly = SettingsChanges.summary(from: before.other, edited: draft?.other, to: after.other)
        do {
            _ = try DarwinFEXLaunchPolicy.compatibilityOptions(from: after.used.environment)
            _ = try DarwinFEXLaunchPolicy.disableChromiumDefaults(from: after.used.environment)
            _ = try DarwinFEXLaunchPolicy.fileMemoryOptions(from: after.used.environment)
            try Self.validateEnvironment(after.used, display: display, features: features)
            if features.contains(.registry), after.used.validationProblems().isEmpty {
                try Self.validateRegistry(after.used)
            }
            problem = DarwinFEXPlan.debugChannelsProblem(for: after.used) ?? after.used.validationProblems().first
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Wine's shared checks do not reject multiline DLL names or desktop sizes
    /// outside the runner's Int32 range. Use its encoder, never import the script.
    public static func validateRegistry(_ settings: PrefixSettings) throws {
        guard !settings.dllOverrides.isEmpty || settings.virtualDesktop != nil else { return }
        _ = try DarwinFEXRegistry(settings: settings, displayScale: 1)
    }

    /// The normal prefix budget check only projects ordinary Windows names. Feed
    /// the explicit Wine controls through the same validator as program overrides
    /// so a bad winning value fails before Apply, not on the next EXE launch.
    public static func validateEnvironment(_ settings: PrefixSettings, display: Set<RunnerHello.FEXDisplayFeature>?,
                                           features: Set<RunnerHello.FEXSettingsFeature>) throws {
        let launch = features.contains(.launchPolicy)
        let controls = launch ? settings.environment.filter { DarwinFEXLaunchPolicy.allowedNames.contains($0.name) } : []
        try DarwinFEXLaunchPolicy.validatePrefixEnvironment(settings, features: features, adding: controls)
        if !launch, display?.contains(.locale) == true {
            var locale = PrefixSettings()
            locale.environment = settings.environment.filter { localeVariables.contains($0.name) }
            guard !locale.environment.isEmpty else { return }
            locale.nonUnicodeLanguage = settings.nonUnicodeLanguage
            locale.matchAudioDevicePeriod = false
            locale.metalPipelineArchive = false
            _ = try DarwinFEXPlan(settings: locale, displayScale: 1)
        }
    }

    private struct Partition {
        let display: Set<RunnerHello.FEXDisplayFeature>?
        let features: Set<RunnerHello.FEXSettingsFeature>
        // Compare the same fields in all three snapshots. Moving a retained
        // preference between groups would invent both a removal and a reset.
        let target: PrefixSettings
        let splitTarget: Direct3D9Backend?

        /// Partition typed data, not localized summary strings. New fields default to stored-only.
        func split(_ source: PrefixSettings) -> (used: PrefixSettings, other: PrefixSettings) {
            var used = PrefixSettings(), other = source
            func take<T>(_ key: WritableKeyPath<PrefixSettings, T>) {
                swap(&used[keyPath: key], &other[keyPath: key])
            }
            take(\.compactBlockRecords)
            take(\.checkRewrittenCode)
            take(\.translateSingleBlocks)
            take(\.fastX87)
            take(\.debugChannels)
            take(\.debugLogging)
            if let display {
                take(\.retinaMode)
                take(\.automaticDPI)
                take(\.dpi)
                take(\.renderSizeEnabled)
                take(\.renderScale)
                if display.contains(.metalHUD) { take(\.metalHUD) }
                if display.contains(.roundedWindows) { take(\.roundedWindows) }
                if display.contains(.fullScreenModes) { take(\.fullScreenMode) }
                if display.contains(.locale) { take(\.nonUnicodeLanguage) }
                if display.contains(.metalFX) { take(\.metalFXUpscaling) }
                if display.contains(.shaderOverlay) { take(\.tuneShaderCompilation) }
                if display.contains(.metalFX) || display.contains(.shaderOverlay) { take(\.macStyleIcons) }
            }
            if features.contains(.registry) {
                take(\.windowsVersion)
                take(\.windowsBuild)
                take(\.dllOverrides)
                take(\.virtualDesktop)
            }
            if features.contains(.syncMode) { take(\.syncMode) }
            if features.contains(.appearance) { take(\.macAppearance) }
            if features.contains(.gameMode) { take(\.gameMode) }
            if features.contains(.wineAhead) { take(\.startWineAhead) }
            if features.contains(.zeroPages) { take(\.zeroPages) }
            if features.contains(.streamlineLog) { take(\.streamlineLog) }
            if features.contains(.nativeDisplayMode) { take(\.nativeDisplayMode) }
            if features.contains(.restoreGamma) { take(\.restoreGamma) }
            if features.contains(.nativeShell) { take(\.macDockAndNotifications) }
            if features.contains(.liveControls) { take(\.liveMacControls) }
            if features.contains(.dualSense) {
                take(\.dualSenseAsDualShock4)
                take(\.dualSenseBluetoothAsWired)
                take(\.dualSenseEdgeAsDualSense)
                take(\.dualSenseImprovedRumble)
                take(\.dualSenseTriggerL2)
                if target.dualSenseTriggerL2 != .off { take(\.dualSenseTriggerL2Strength) }
                take(\.dualSenseTriggerR2)
                if target.dualSenseTriggerR2 != .off { take(\.dualSenseTriggerR2Strength) }
                if target.dualSenseTriggerL2 != .off || target.dualSenseTriggerR2 != .off { take(\.dualSenseTriggerReplace) }
                if target.dualSenseXInput == target.displayedXInput { take(\.dualSenseXInput) }
            }
            let mesa = features.contains(.mesaGraphics)
            let backend = DarwinFEXGraphics.effectiveBackend(for: target.graphicsBackend, mesaAvailable: mesa)
            if mesa && DarwinFEXGraphics.supportedBackends.contains(source.graphicsBackend) { take(\.graphicsBackend) }
            let split = mesa && features.contains(.splitD3D9) && DarwinFEXGraphics.separateD3D9(target)
            if let splitTarget {
                // FEX can only switch between Default and WineD3D. Report a retained
                // DXVK/mtld3d backend separately, never as the active renderer.
                used.useDefaultD3D9 = source.useDefaultD3D9 || source.direct3D9Backend != .wined3d
                other.useDefaultD3D9 = true
                if splitTarget == .wined3d { other.direct3D9Backend = .wined3d }
            }
            if backend == .wined3d || split {
                used.mesaShaderLimit = source.mesaShaderLimit
                used.useGlobalMesaShaderLimit = source.useGlobalMesaShaderLimit
                other.mesaShaderLimit = PrefixSettings().mesaShaderLimit
                other.useGlobalMesaShaderLimit = true
            }
            if features.contains(.unrealSettings) { take(\.skipUnrealShaderSetup) }
            if features.contains(.unrealVideos) { take(\.unrealEngineVideos) }
            if features.contains(.input) {
                take(\.rawMouse)
                take(\.leftOptionIsAlt)
                take(\.rightOptionIsAlt)
            }
            if features.contains(.audioPeriod) { take(\.matchAudioDevicePeriod) }
            if features.contains(.pipelineArchive) && backend == .dxmt { take(\.metalPipelineArchive) }
            if features.contains(.pipelineArchive) && backend == .dxmt && target.metalPipelineArchive {
                // The manual limit's didSet clears inheritance, even when assigned through a key path.
                used.pipelineArchiveLimit = source.pipelineArchiveLimit
                used.useGlobalPipelineArchiveLimit = source.useGlobalPipelineArchiveLimit
                other.pipelineArchiveLimit = PrefixSettings().pipelineArchiveLimit
                other.useGlobalPipelineArchiveLimit = true
            }
            let fixes = Set(DarwinFEXLaunchPolicy.gameFixKinds(for: features))
            if !fixes.isEmpty {
                take(\.gameFixes)
                if fixes.contains(.processorLimit) { take(\.gameFixChanges.processorLimit) }
                used.gameFixChanges.added = source.gameFixChanges.added.intersection(fixes).intersection(GameFixKind.switches)
                used.gameFixChanges.off = source.gameFixChanges.off.intersection(fixes)
                other.gameFixChanges.added.subtract(used.gameFixChanges.added)
                other.gameFixChanges.off.subtract(used.gameFixChanges.off)
            }
            let launch = features.contains(.launchPolicy)
            let locale = display?.contains(.locale) == true
            let compatibility = features.contains(.compatibilityOptions)
            other.environment = []
            for variable in source.environment {
                let supported: Bool
                if variable.name == FEXProfileApplication.nativeSyscalls {
                    // The bare plan reads the prefix even when there is no launch envelope.
                    supported = true
                } else if DarwinFEXGuestOptions.names.contains(variable.name) {
                    supported = DarwinFEXGuestOptions.supportedNames(features).contains(variable.name)
                        && (variable.name != DarwinFEXGuestOptions.mesa || backend == .wined3d || split)
                } else if DarwinFEXLaunchPolicy.fileMemoryOptionNames.contains(variable.name.uppercased()) {
                    supported = features.contains(.fileMemoryOptions)
                } else if variable.name == DarwinFEXLaunchPolicy.chromiumFlags {
                    supported = features.contains(.chromiumDefaults)
                } else if launch {
                    supported = DarwinFEXLaunchPolicy.supportsEnvironmentVariable(variable.name, features: features)
                } else {
                    // Tools use prefix options even without a per-program launch policy.
                    supported = (compatibility && DarwinFEXLaunchPolicy.compatibilityOptionNames.contains(variable.name)
                                 && EnvironmentVariable.isValidName(variable.name))
                        || (locale && FEXProfileApplication.localeVariables.contains(variable.name))
                }
                if supported { used.environment.append(variable) }
                else { other.environment.append(variable) }
            }
            return (used, other)
        }
    }
}
