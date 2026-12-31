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
        case nativeMenus = "fex.native-menus.v1"
        case nativeProgress = "fex.native-progress.v1"
        case nativeFont = "fex.native-font.v1"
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
/// The helper never forwards arbitrary environment, Wine version or architecture
/// controls to the native launcher. The same decoder handles old prefix metadata.
public struct DarwinFEXPlan: Encodable, Equatable, Sendable {
    public let retinaMode: Bool
    public let metalHUD: Bool
    public let fullScreenMode: FullScreenMode
    public let roundedWindows: Bool
    public let macStyleIcons: Bool
    public let macMenus: Bool
    public let macMenuBar: Bool
    public let macDropdowns: Bool
    public let macProgressPanels: Bool
    public let macSystemFont: Bool
    public let metalFXUpscaling: Bool
    public let tuneShaderCompilation: Bool
    public let renderPercent: Int
    public let dpi: Int
    public let registry: Data
    public let initialColors: Data?
    public let debugChannels: String
    public let fex: [String]
    public let locale: [String: String]

    /// Pass an appearance only when seeding a new prefix. These colours are prefix-wide.
    public init(settings: PrefixSettings, displayScale: Double, initialAppearance: MacAppearance? = nil) throws {
        guard displayScale.isFinite, displayScale > 0,
              settings.automaticDPI || PrefixSettings.dpiRange.contains(settings.dpi) else {
            throw FineWineError("invalid display scale or manual DPI")
        }
        retinaMode = settings.retinaMode
        metalHUD = settings.metalHUD
        fullScreenMode = settings.fullScreenMode
        roundedWindows = settings.roundedWindows
        macStyleIcons = settings.macStyleIcons
        macProgressPanels = settings.macProgressPanels
        macSystemFont = settings.macSystemFont
        macMenus = settings.macMenus
        macMenuBar = settings.macMenuBar
        // Drop-down lists have a documented prefix override, not a separate switch.
        // Only the last exact "0" opts out. Never pass the supplied string to the guest.
        macDropdowns = settings.environment.last { $0.name == "FINEWINE_MAC_DROPDOWNS" }?.value != "0"
        metalFXUpscaling = settings.metalFXUpscaling
        tuneShaderCompilation = settings.tuneShaderCompilation
        // WSD scales the D3D picture at presentation, independently of the guest desktop size.
        renderPercent = settings.renderScaleForBackend(automaticUpscaling: false) ?? 100
        dpi = settings.effectiveDPI(displayScale: displayScale)
        registry = RegistryFile.data([settings.dpiEdit(displayScale: displayScale)])
        if settings.macAppearance, let initialAppearance {
            initialColors = RegistryFile.data(MacStyle.colorEdits(for: initialAppearance) +
                                               [MacStyle.themeEdit(for: initialAppearance)])
        } else {
            initialColors = nil
        }
        debugChannels = settings.defaultWineDebugChannels
        guard debugChannels.utf8.count <= 1024,
              debugChannels.range(of: #"\A(?:(?:trace|warn|err|fixme)?[+-][a-zA-Z0-9_]+)(?:,(?:trace|warn|err|fixme)?[+-][a-zA-Z0-9_]+)*\z"#,
                                  options: .regularExpression) != nil else {
            throw FineWineError("invalid Wine debug channel list")
        }
        fex = settings.fexCompilerOptions.flatMap { name, value in
            if name == "FEX_SMCCHECKS" { return ["--smc=\(value)"] }
            return ["--fex-config", "\(name.dropFirst(4))=\(value)"]
        }
        locale = try Self.wineLocale(settings)
    }

    private static func wineLocale(_ settings: PrefixSettings) throws -> [String: String] {
        // Same precedence as LaunchPlanner: drop inherited LC_ALL for a manual
        // code page, then apply PrefixSettings (including explicit overrides last).
        let keys: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"]
        var env = ProcessInfo.processInfo.environment.filter {
            keys.contains($0.key) && LaunchPlanner.inheritedVariables.contains($0.key) && !$0.value.isEmpty
        }
        if settings.nonUnicodeLanguage.unixLocale != nil { env.removeValue(forKey: "LC_ALL") }
        for (key, value) in settings.environmentVariables(supporting: []) where keys.contains(key) {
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
