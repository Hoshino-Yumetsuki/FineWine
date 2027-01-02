// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// A profile is stored in full. Only the preview is split: unsupported preferences must
/// stay visible to the user and survive a later export, not be fed to the runner as overrides.
public struct FEXProfileApplication {
    public let profile: SettingsProfile
    public let changes: [String]
    public let storedOnly: [String]
    public let problem: String?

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
        let partition = Partition(display: display, features: features,
                                  splitTarget: compareSplit ? reviewed.settings.direct3D9Backend : nil)
        let before = partition.split(prefix.settings)
        let draft = edited.map(partition.split)
        let after = partition.split(reviewed.settings)
        changes = SettingsChanges.summary(from: before.used, edited: draft?.used, to: after.used)
        storedOnly = SettingsChanges.summary(from: before.other, edited: draft?.other, to: after.other)
        do {
            _ = try DarwinFEXLaunchPolicy.compatibilityOptions(from: after.used.environment)
            _ = try DarwinFEXLaunchPolicy.disableChromiumDefaults(from: after.used.environment)
            _ = try DarwinFEXLaunchPolicy.fileMemoryOptions(from: after.used.environment)
            try DarwinFEXLaunchPolicy.validatePrefixEnvironment(after.used, features: features)
            problem = DarwinFEXPlan.debugChannelsProblem(for: after.used) ?? after.used.validationProblems().first
        } catch {
            problem = error.localizedDescription
        }
    }

    private struct Partition {
        let display: Set<RunnerHello.FEXDisplayFeature>?
        let features: Set<RunnerHello.FEXSettingsFeature>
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
                take(\.dualSenseTriggerL2Strength)
                take(\.dualSenseTriggerR2)
                take(\.dualSenseTriggerR2Strength)
                take(\.dualSenseTriggerReplace)
                take(\.dualSenseXInput)
            }
            let mesa = features.contains(.mesaGraphics)
            let backend = DarwinFEXGraphics.effectiveBackend(for: source.graphicsBackend, mesaAvailable: mesa)
            if mesa && backend == source.graphicsBackend { take(\.graphicsBackend) }
            let split = mesa && features.contains(.splitD3D9) && DarwinFEXGraphics.separateD3D9(source)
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
            // Even with the folders feature, AppModel.apply keeps the local consent instead
            // of applying the profile's Downloads preference. Leave it in the second group.
            if features.contains(.pipelineArchive) && backend == .dxmt { take(\.metalPipelineArchive) }
            if features.contains(.pipelineArchive) && backend == .dxmt && source.metalPipelineArchive {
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
                if DarwinFEXGuestOptions.names.contains(variable.name) {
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
                        || (locale && ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"].contains(variable.name))
                }
                if supported { used.environment.append(variable) }
                else { other.environment.append(variable) }
            }
            return (used, other)
        }
    }
}
