// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// The native DXMT renderer and optional guest WineD3D/Mesa renderer have
/// separate caches. A budget is never a path or an arbitrary environment value.
public struct DarwinFEXGraphics: Encodable, Equatable, Sendable {
    /// A profile can carry a selection from another Wine build. Keep that value
    /// in storage, but use Neptune unless the optional Mesa renderer can serve it.
    public static let supportedBackends: [GraphicsBackend] = [.dxmt, .wined3d]

    public static func effectiveBackend(for selection: GraphicsBackend, mesaAvailable: Bool) -> GraphicsBackend {
        mesaAvailable && supportedBackends.contains(selection) ? selection : .dxmt
    }

    /// Omitted disables the Metal pipeline archive. Zero means unlimited, never
    /// disabled. Neither the switch nor this budget applies to DXMT's shader DB.
    public let pipelineArchiveMiB: Int?
    public let logArchive: Bool

    /// Absent on the default Neptune path. A runner must verify both the
    /// guest Wine implementation and Mesa libraries before activating these.
    public let wineD3D: Bool?
    /// Keep D3D10/11/12 on Neptune. WineD3D only supplies the older API.
    public let wineD3D9: Bool?
    public let mesaShaderMiB: Int?

    /// A binary capture is local to the renderer. Never inherit a host-specified directory.
    static let prepareVariable = "FINEWINE_FEX_PREPARE_SHADERS"

    /// The app and FineWineRunnerPlan have separate UserDefaults domains. Only
    /// pass the selected global size through the runner, never its cache path.
    public static let globalArchiveVariable = "FINEWINE_FEX_DXMT_ARCHIVE_GIB"
    public static var globalArchiveGiB: String { globalValue(ShaderPreparation.cacheLimits.archive) }
    public static let globalMesaVariable = "FINEWINE_FEX_MESA_GIB"
    public static var globalMesaGiB: String { globalValue(ShaderPreparation.cacheLimits.mesa) }

    private static func globalValue(_ limit: ShaderCacheLimit) -> String {
        limit.unlimited ? "0" : limit.input
    }

    private static func budget(_ limit: ShaderCacheLimit, inherited: String?) throws -> Int {
        var limit = limit
        if let inherited {
            limit.unlimited = inherited == "0"
            if !limit.unlimited { limit.input = inherited }
        }
        // Validate even the stored finite fallback behind Unlimited.
        guard let gib = limit.gib else {
            throw FineWineError(tr("validation.shader_cache_limit", String(ShaderCacheLimit.maximumGiB)))
        }
        return limit.unlimited ? 0 : gib * 1024
    }

    /// With a split-capable runner, a stored DXVK primary also runs on DXMT.
    public static func canSplitD3D9(_ settings: PrefixSettings) -> Bool {
        effectiveBackend(for: settings.graphicsBackend, mesaAvailable: true) == .dxmt
    }

    public static func separateD3D9(_ settings: PrefixSettings) -> Bool {
        canSplitD3D9(settings) && !settings.useDefaultD3D9 && settings.direct3D9Backend == .wined3d
    }

    public init(settings: PrefixSettings, splitD3D9: Bool = false,
                globalArchiveGiB: String? = ProcessInfo.processInfo.environment[Self.globalArchiveVariable],
                globalMesaGiB: String? = ProcessInfo.processInfo.environment[Self.globalMesaVariable]) throws {
        // The runner verifies the matching guest before using this software request.
        let software = Self.effectiveBackend(for: settings.graphicsBackend, mesaAvailable: true) == .wined3d
        let limits = settings.shaderCacheLimits(defaults: ShaderPreparation.cacheLimits)
        wineD3D = software ? true : nil
        let split = splitD3D9 && Self.separateD3D9(settings)
        wineD3D9 = split ? true : nil
        mesaShaderMiB = software || split ? try Self.budget(limits.mesa, inherited: settings.useGlobalMesaShaderLimit ? globalMesaGiB : nil) : nil
        let archive = !software && settings.metalPipelineArchive
        logArchive = archive && settings.debugLogging
        pipelineArchiveMiB = archive ? try Self.budget(limits.archive, inherited: settings.useGlobalPipelineArchiveLimit ? globalArchiveGiB : nil) : nil
    }
}

extension PrefixSettings {
    /// Keep an unavailable choice distinct from Default so the picker can label it
    /// and the user can explicitly reset it. Default leaves the Wine backend intact.
    public var fexD3D9Selection: Direct3D9Backend? {
        get { DarwinFEXGraphics.canSplitD3D9(self) && !useDefaultD3D9 ? direct3D9Backend : nil }
        set {
            guard DarwinFEXGraphics.canSplitD3D9(self), newValue == nil || newValue == .wined3d else { return }
            if let newValue { direct3D9Backend = newValue }
            useDefaultD3D9 = newValue == nil
        }
    }
}
