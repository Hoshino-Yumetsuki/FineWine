// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

extension RunnerHello {
    /// The app and the launch environment must agree on the exact display contract.
    public enum FEXDisplayFeature: String, CaseIterable, Sendable {
        case d3d12 = "fex.d3d12.v1"
        case metalHUD = "fex.metal-hud.v1"
        case roundedWindows = "fex.rounded-windows.v1"
        case locale = "fex.locale.v1"
        case fullScreenModes = "fex.fullscreen.v1"
        case shaderOverlay = "fex.shader-overlay.v1"
        case metalFX = "fex.metalfx.v1"
        case liveMetalFX = "fex.live-metalfx.v1"
        // Built into supporting runners; these describe the payload for diagnostics, not settings.
        case nativeMenus = "fex.native-menus.v1"
        case nativeProgress = "fex.native-progress.v1"
        case nativeFont = "fex.native-font.v1"
        case nativeAlerts = "fex.native-alerts.v1"
        case nativeFiles = "fex.native-files.v1"
        case nativeControls = "fex.native-controls.v1"
        case nativeColor = "fex.native-color.v1"
        case nativeFontPicker = "fex.native-font-picker.v1"
        case nativeTray = "fex.native-tray.v1"
        case nativeDockProgress = "fex.native-dock-progress.v1"
    }

    /// Per-prefix controls require a matching settings adapter and its backend.
    /// Do not infer them from the display contract or the Wine version.
    public enum FEXSettingsFeature: String, CaseIterable, Sendable {
        case registry = "fex.registry.v1"
        case appearance = "fex.appearance.v1"
        case launchPolicy = "fex.launch-policy.v1"
        case compatibilityOptions = "fex.compatibility-options.v1"
        case chromiumDefaults = "fex.chromium-defaults.v1"
        case fileMemoryOptions = "fex.file-memory-options.v1"
        case wineAhead = "fex.wine-ahead.v1"
        case zeroPages = "fex.zero-pages.v1"
        case streamlineLog = "fex.streamline-log.v1"
        case nativeDisplayMode = "fex.native-display-mode.v1"
        case restoreGamma = "fex.restore-gamma.v1"
        case nativeShell = "fex.native-shell.v1"
        case liveControls = "fex.live-controls.v1"
        case winetricksSettings = "fex.winetricks-settings.v1"
        case dualSense = "fex.dualsense.v1"
        case activationFixes = "fex.activation-fixes.v1"
        case displayResync = "fex.display-resync.v1"
        case gameInputSource = "fex.game-input-source.v1"
        case guestOptions = "fex.guest-options.v1"
        case splitD3D9 = "fex.d3d9-split.v1"
        case mesaGraphics = "fex.mesa-graphics.v1"
        case folders = "fex.folders.v1"
        case input = "fex.input.v1"
        case audioPeriod = "fex.audio-period.v1"
        case pipelineArchive = "fex.pipeline-archive.v1"
        case syncMode = "fex.sync-mode.v1"
        case gameMode = "fex.game-mode.v1"
        case unrealSettings = "fex.unreal-settings.v1"
        case unrealVideos = "fex.unreal-videos.v1"
    }

    public var fexSettingsFeatures: Set<FEXSettingsFeature>? {
        guard isDarwinFEX else { return nil }
        return Set(FEXSettingsFeature.allCases.filter { has($0.rawValue) })
    }

    public var isDarwinFEX: Bool {
        self.protocol == RuntimeManifest.runnerProtocolVersion && runner == RuntimeStore.fexRunnerID && has("fex.darwin.v1")
    }

    public var fexDisplayFeatures: Set<FEXDisplayFeature>? {
        guard isDarwinFEX, has("fex.display.v1") else { return nil }
        return Set(FEXDisplayFeature.allCases.filter { has($0.rawValue) })
    }
}

/// A narrow projection of the app's launch policy for the process runner.
/// The helper never forwards arbitrary host environment or architecture
/// controls to the native launcher. The same decoder handles old prefix metadata.
public struct DarwinFEXPlan: Encodable, Equatable, Sendable {
    public let retinaMode: Bool
    public let metalHUD: Bool
    public let fullScreenMode: FullScreenMode
    public let roundedWindows: Bool
    public let macStyleIcons: Bool
    public let drawMacControls: Bool
    public let metalFXUpscaling: Bool
    public let tuneShaderCompilation: Bool
    public let renderPercent: Int
    public let dpi: Int
    public let registry: Data
    public let wineRegistry: DarwinFEXRegistry
    public let input: DarwinFEXInput
    public let dxmt: DarwinFEXGraphics
    public let activationFixes: Bool?
    public let displayResync: String?
    public let gameInputSource: Bool
    public let guestOptions: DarwinFEXGuestOptions?
    public let startWineAhead: Bool
    public let zeroPages: Bool
    public let streamlineLog: Bool
    public let nativeDisplayMode: Bool
    public let restoreGamma: Bool
    public let macDockAndNotifications: Bool
    public let liveMacControls: Bool
    public let dualSense: [String: String]
    public let keepDownloads: Bool
    public let ntSync: Bool
    public let gameMode: Bool
    public let unreal: DarwinFEXUnreal
    public let debugChannels: String
    /// Absent keys keep the consumer's defaults. These are not Windows child variables.
    public let compatibilityOptions: [String: Bool]
    /// 0058's short-name bit and reported memory reduction (MiB), not host environment rows.
    public let fileMemoryOptions: [String: Int]
    /// `true` opts out of kernelbase's defaults; an explicit empty override resets to `false`.
    public let disableChromiumDefaults: Bool?
    public let fex: [String]
    public let nativeSyscalls: Bool
    public let locale: [String: String]

    /// Only the runner knows whether the prefix predates palette ownership.
    public init(settings: PrefixSettings, displayScale: Double, initialAppearance: MacAppearance? = nil,
                previousRegistry: DarwinFEXRegistry.State? = nil, existingPrefix: Bool = false,
                splitD3D9: Bool = false) throws {
        guard displayScale.isFinite, displayScale > 0,
              settings.automaticDPI || PrefixSettings.dpiRange.contains(settings.dpi) else {
            throw FineWineError("invalid display scale or manual DPI")
        }
        retinaMode = settings.retinaMode
        metalHUD = settings.metalHUD
        fullScreenMode = settings.fullScreenMode
        roundedWindows = settings.roundedWindows
        macStyleIcons = settings.macStyleIcons
        drawMacControls = settings.macAppearance
        metalFXUpscaling = settings.metalFXUpscaling
        tuneShaderCompilation = settings.tuneShaderCompilation
        // WSD scales the D3D picture at presentation, independently of the guest desktop size.
        renderPercent = settings.renderScaleForBackend(automaticUpscaling: false) ?? 100
        dpi = settings.effectiveDPI(displayScale: displayScale)
        // Leave the DPI-only field readable by legacy launchers. The versioned
        // settings adapter imports the combined script, not both copies.
        registry = RegistryFile.data([settings.dpiEdit(displayScale: displayScale)])
        wineRegistry = try DarwinFEXRegistry(settings: settings, displayScale: displayScale, replacing: previousRegistry,
                                             appearance: initialAppearance, existingPrefix: existingPrefix)
        input = DarwinFEXInput(settings: settings)
        dxmt = try DarwinFEXGraphics(settings: settings, splitD3D9: splitD3D9)
        activationFixes = try DarwinFEXGuestOptions.toggle(DarwinFEXGuestOptions.activationFixes, in: settings.environment)
        displayResync = try DarwinFEXGuestOptions.displayResync(in: settings.environment)
        gameInputSource = try DarwinFEXGuestOptions.toggle(DarwinFEXGuestOptions.gameInput, in: settings.environment) ?? true
        guestOptions = try DarwinFEXGuestOptions(settings.environment, software: dxmt.mesaShaderMiB != nil)
        startWineAhead = settings.startWineAhead
        zeroPages = settings.zeroPages
        streamlineLog = settings.streamlineLog
        nativeDisplayMode = settings.nativeDisplayMode && !settings.retinaMode
        restoreGamma = settings.restoreGamma
        macDockAndNotifications = settings.macDockAndNotifications
        liveMacControls = settings.macAppearance && settings.liveMacControls
        dualSense = Dictionary(uniqueKeysWithValues: settings.dualSenseVariables())
        // The common list may veto sharing; it can never authorize a host mount.
        keepDownloads = settings.keepsFEXDownloadsPrivate
        // Preserve the existing fast/standard preference. LKD implements the
        // NTSync device, not the Mach MSync used by the native Wine runtime.
        ntSync = settings.syncMode != .standard
        gameMode = settings.gameMode
        unreal = DarwinFEXUnreal(settings: settings)
        compatibilityOptions = try DarwinFEXLaunchPolicy.compatibilityOptions(from: settings.environment)
        fileMemoryOptions = try DarwinFEXLaunchPolicy.fileMemoryOptions(from: settings.environment)
        disableChromiumDefaults = try DarwinFEXLaunchPolicy.disableChromiumDefaults(from: settings.environment)
        guard let channels = Self.validatedDebugChannels(for: settings) else {
            throw FineWineError("invalid Wine debug channel list")
        }
        debugChannels = channels
        fex = settings.fexCompilerOptions.flatMap { name, value in
            if name == "FEX_SMCCHECKS" { return ["--smc=\(value)"] }
            return ["--fex-config", "\(name.dropFirst(4))=\(value)"]
        }
        let variables = settings.environmentVariables(supporting: [])
        // Only the prefix can opt in. As in LaunchPlanner, the last assignment wins.
        nativeSyscalls = variables.last { $0.name == "WINE_HACK_NATIVE_SYSCALLS" }?.value == "1"
        locale = try Self.wineLocale(variables, manualCodePage: settings.nonUnicodeLanguage.unixLocale != nil)
    }

    public static func debugChannelsProblem(for settings: PrefixSettings) -> String? {
        validatedDebugChannels(for: settings) == nil ? tr("config.fex_debug_invalid") : nil
    }

    private static func validatedDebugChannels(for settings: PrefixSettings) -> String? {
        let channels = settings.defaultWineDebugChannels
        guard channels.utf8.count <= 1024,
              channels.range(of: #"\A(?:(?:trace|warn|err|fixme)?[+-][a-zA-Z0-9_]+)(?:,(?:trace|warn|err|fixme)?[+-][a-zA-Z0-9_]+)*\z"#,
                             options: .regularExpression) != nil else { return nil }
        return channels
    }

    private static func wineLocale(_ variables: [(name: String, value: String)],
                                   manualCodePage: Bool) throws -> [String: String] {
        // Same precedence as LaunchPlanner: drop inherited LC_ALL for a manual
        // code page, then apply PrefixSettings (including explicit overrides last).
        let keys: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"]
        var env = ProcessInfo.processInfo.environment.filter {
            keys.contains($0.key) && LaunchPlanner.inheritedVariables.contains($0.key) && !$0.value.isEmpty
        }
        if manualCodePage { env.removeValue(forKey: "LC_ALL") }
        for (key, value) in variables where keys.contains(key) {
            env[key] = value.isEmpty ? nil : value
        }

        // Linux ntdll lacks Wine's __APPLE__ fallback. The current language and
        // region select the system LCID; the first preferred language selects UI.
        // A bare Darwin encoding names no language. Wine also looks up the Mac
        // defaults for setlocale() == "C" when LC_ALL wasn't explicitly set.
        env = env.filter { !["UTF-8", "UTF8"].contains($0.value.uppercased()) }
        if env["LC_ALL"] == nil, env["LANG"] == "C" { env.removeValue(forKey: "LANG") }
        if env["LANG"] == nil {
            let current = Locale.current
            let region = current.region?.identifier
            let system = [current.language.languageCode?.identifier, region].compactMap { $0 }.joined(separator: "_")
            env["LANG"] = env["LC_ALL"] ?? system
            if env["LC_ALL"] == nil, env["LC_MESSAGES"] == nil, let first = Locale.preferredLanguages.first {
                let ui = Locale.Components(identifier: first).languageComponents
                env["LC_MESSAGES"] = [ui.languageCode?.identifier, ui.script?.identifier, ui.region?.identifier ?? region]
                    .compactMap { $0 }.joined(separator: "-")
            }
        }
        return try env.mapValues { value in
            // Wine uses the name for NLS. The guest Unix filesystem always uses UTF-8.
            guard value.utf8.count <= 64,
                  value.range(of: #"\A(?:C|POSIX|[A-Za-z]{2,3}(?:[-_][A-Za-z]{4})?(?:[-_](?:[A-Za-z]{2}|[0-9]{3}))?)(?:\.[A-Za-z0-9_-]+)?(?:@[a-z]{1,32})?\z"#,
                              options: .regularExpression) != nil else {
                throw FineWineError("invalid Wine locale")
            }
            let parts = value.split(separator: "@")
            let name = String(parts[0].prefix { $0 != "." })
            if name == "C" || name == "POSIX" { return "en_US.UTF-8" }
            let tag = name.split(whereSeparator: { $0 == "-" || $0 == "_" })
            let separator = tag.count > 1 && tag[1].count == 4 ? "-" : "_"
            return tag.joined(separator: separator) + ".UTF-8" + (parts.count == 2 ? "@" + parts[1] : "")
        }
    }
}
