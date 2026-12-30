// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// A narrow projection of the app's launch policy for the process runner.
/// The helper never forwards the user's environment, Wine version or architecture
/// controls to the native launcher. The same decoder handles old prefix metadata.
public struct DarwinFEXPlan: Encodable, Equatable, Sendable {
    public let retinaMode: Bool
    public let renderPercent: Int
    public let dpi: Int
    public let registry: Data
    public let debugChannels: String
    public let fex: [String]

    public init(settings: PrefixSettings, displayScale: Double) throws {
        guard displayScale.isFinite, displayScale > 0,
              settings.automaticDPI || PrefixSettings.dpiRange.contains(settings.dpi) else {
            throw FineWineError("invalid display scale or manual DPI")
        }
        retinaMode = settings.retinaMode
        renderPercent = settings.renderScaleForBackend(automaticUpscaling: false) ?? 100
        dpi = settings.effectiveDPI(displayScale: displayScale)
        registry = RegistryFile.data([settings.dpiEdit(displayScale: displayScale)])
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
    }
}
