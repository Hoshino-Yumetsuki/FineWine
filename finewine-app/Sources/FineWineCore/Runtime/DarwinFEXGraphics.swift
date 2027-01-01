// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Settings for the native DXMT renderer, not Wine's guest environment. Neptune
/// loads a fixed backend; a prefix's other Wine graphics choices cannot change it.
public struct DarwinFEXGraphics: Encodable, Equatable, Sendable {
    /// Omitted disables the Metal pipeline archive. Zero means unlimited, never
    /// disabled. Neither the switch nor this budget applies to DXMT's shader DB.
    public let pipelineArchiveMiB: Int?
    public let logArchive: Bool

    /// A binary capture is local to the renderer. Never inherit a host-specified directory.
    static let prepareVariable = "FINEWINE_FEX_PREPARE_SHADERS"

    /// The app and FineWineRunnerPlan have separate UserDefaults domains. Only
    /// pass the selected global size through the runner, never its cache path.
    public static let globalArchiveVariable = "FINEWINE_FEX_DXMT_ARCHIVE_GIB"
    public static var globalArchiveGiB: String {
        let limit = ShaderPreparation.cacheLimits.archive
        return limit.unlimited ? "0" : limit.input
    }

    public init(settings: PrefixSettings,
                globalArchiveGiB: String? = ProcessInfo.processInfo.environment[Self.globalArchiveVariable]) throws {
        logArchive = settings.metalPipelineArchive && settings.debugLogging
        guard settings.metalPipelineArchive else {
            pipelineArchiveMiB = nil
            return
        }

        var limit = settings.pipelineArchiveLimit
        if settings.useGlobalPipelineArchiveLimit {
            limit = ShaderPreparation.cacheLimits.archive
            if let globalArchiveGiB {
                limit.unlimited = globalArchiveGiB == "0"
                if !limit.unlimited { limit.input = globalArchiveGiB }
            }
        }
        // ShaderCacheLimit bounds GiB by Int.max >> 30, including the saved
        // finite value behind Unlimited. Invalid input must not turn into zero.
        guard let gib = limit.gib else { throw FineWineError("invalid DXMT pipeline archive limit") }
        pipelineArchiveMiB = limit.unlimited ? 0 : gib * 1024
    }
}
