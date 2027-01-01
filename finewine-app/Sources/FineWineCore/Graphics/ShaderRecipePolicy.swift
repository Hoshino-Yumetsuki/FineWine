// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

extension ShaderPreparation {
    /// Gate KK replay, list discovery, upload and acceptance *before* looking up
    /// a cloud folder. A stale list directory or a name like dxmt/.../com.apple.metal
    /// inside a KK record is not evidence that the selected driver writes lists.
    public static func kosmicKrispRecipeDriver(for prefix: Prefix, runtime: WineRuntime?) -> String? {
        guard let runtime, !runtime.isRunner, !prefix.metadata.looksLikeRunnerPrefix,
              LaunchPlanner(runtime: runtime, prefix: prefix, baseEnvironment: [:]).vulkanChoice().driver == .kosmickrisp,
              let library = runtime.kosmicKrispLibrary, WineRuntime.fileContains(library, marker: recipesVariable)
        else { return nil }
        return machOUUID(of: library)
    }

    /// Unlike KosmicKrisp, a DXMT capture contains binary shader libraries. Never
    /// enable it through the sharing toggle or infer readiness from 0022 alone.
    public static func recordsDXMT(for settings: PrefixSettings, localReplayAvailable: Bool) -> Bool {
        localReplayAvailable && settings.metalPipelineArchive && prepares
    }

    /// Reject standard iCloud/File Provider locations lexically, without
    /// probing them or asking a provider to materialize any files.
    static func isLocalShaderPath(_ url: URL) -> Bool {
        let path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost", path.hasPrefix("/"),
              !path.utf8.contains(0) else { return false }
        let parts = path.lowercased().split(separator: "/").filter { $0 != "." }
        let normalized = "/" + parts.joined(separator: "/") + "/"
        return !parts.contains("..") && !normalized.contains("/library/mobile documents/") &&
            !normalized.contains("/library/cloudstorage/")
    }
}
