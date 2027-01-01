// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// A profile, a copy of finewine.json, or ARM's historical folder defaults must
/// never grant a local runner access to the user's Downloads. Store consent on
/// this Mac, scoped to the UUID and the exact metadata folder, not in a profile.
public enum DarwinFEXDownloads {
    private static func key(_ prefix: Prefix) -> String {
        "FineWine.FEX.Downloads." + prefix.id.uuidString.lowercased()
    }

    public static func recordChoice(in prefix: Prefix, defaults: UserDefaults = .standard) {
        guard prefix.metadata.runtimeID == RuntimeStore.fexRunnerID,
              prefix.metadata.runnerTarget == RuntimeStore.fexTarget else { return }
        if prefix.metadata.settings.keepFEXDownloadsInPrefix {
            defaults.removeObject(forKey: key(prefix))
        } else {
            defaults.set(prefix.directory.standardizedFileURL.path, forKey: key(prefix))
        }
    }

    public static func isShared(in prefix: Prefix, defaults: UserDefaults = .standard) -> Bool {
        prefix.metadata.runtimeID == RuntimeStore.fexRunnerID && prefix.metadata.runnerTarget == RuntimeStore.fexTarget &&
            !prefix.metadata.settings.keepFEXDownloadsInPrefix &&
            defaults.string(forKey: key(prefix)) == prefix.directory.standardizedFileURL.path
    }
}
