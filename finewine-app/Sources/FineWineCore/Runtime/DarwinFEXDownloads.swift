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
        guard FEXProgramDraft.supports(prefix.metadata) else { return }
        if prefix.metadata.settings.keepsFEXDownloadsPrivate {
            defaults.removeObject(forKey: key(prefix))
        } else {
            defaults.set(prefix.directory.standardizedFileURL.path, forKey: key(prefix))
        }
    }

    public static func isShared(in prefix: Prefix, defaults: UserDefaults = .standard) -> Bool {
        FEXProgramDraft.supports(prefix.metadata) && !prefix.metadata.settings.keepsFEXDownloadsPrivate &&
            defaults.string(forKey: key(prefix)) == prefix.directory.standardizedFileURL.path
    }
}
