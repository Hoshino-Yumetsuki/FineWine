// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Settings can switch Wine builds, but cannot move a C: drive between Wine and Darwin FEX.
/// The stored ID owns this boundary, not a target name, a currently mounted disk or a hello.
public struct PrefixRuntimePolicy: Equatable, Sendable {
    public let isFEX: Bool
    private let target: String?

    public init(_ metadata: PrefixMetadata) {
        isFEX = metadata.runtimeID == RuntimeStore.fexRunnerID
        target = metadata.runnerTarget
    }

    /// Structural check for the picker. Never launch a runner from the view body.
    public func includes(_ runtime: WineRuntime) -> Bool {
        guard runtime.id == RuntimeStore.fexRunnerID else { return !isFEX }
        return isFEX && runtime.isRunner && runtime.manifest.runnerProtocol == RuntimeManifest.runnerProtocolVersion
    }

    /// An unavailable FEX prefix is still FEX. Conversely, a leftover "x64" target (or a VM
    /// using that name) never authorizes a Wine prefix to adopt the FEX runtime.
    public func allows(_ runtimeID: String?, in runtimes: [WineRuntime]) -> Bool {
        guard isFEX else { return runtimeID != RuntimeStore.fexRunnerID }
        guard runtimeID == RuntimeStore.fexRunnerID, target == RuntimeStore.fexTarget,
              let runtime = runtimes.first(where: { $0.id == runtimeID }) else { return false }
        return includes(runtime)
    }

    static var incompatible: FineWineError {
        FineWineError(tr("error.runtime_cant_use", RuntimeStore.fexRunnerID, tr("runner.fex.target_help")))
    }
}
