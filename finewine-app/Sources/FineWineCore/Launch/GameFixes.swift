import Foundation

/// What a game is known to need to run, taken from Proton's own table of per-game settings
/// (the `proton` launch script) and expressed with the same switches, which the runtime reads
/// under Proton's names (runtime patch 0058). A game is recognised by its Steam app id.
///
/// Only what makes sense on a Mac is here. Proton's table also has entries for Linux's window
/// system, its synchronisation primitives, NVIDIA's libraries and its media converter.
public struct GameFixes: Equatable, Sendable {
    /// Environment variables for the game, by Proton's names.
    public var environment: [String: String] = [:]
    /// DLL load orders in `WINEDLLOVERRIDES` form.
    public var dllOverrides: [String: String] = [:]
    /// The game's programs whose start-up questions are answered for it: "Set Optimal
    /// Settings?" and "Run In Safe Mode?" get "No", which keeps the player's settings (see
    /// `runtime-extras/dialog-answerer`). The app starts the runtime's dialog answerer beside
    /// the game, watching these programs. Empty for games without such questions.
    ///
    /// Call of Duty games up to WWII ask in Windows message boxes, before they read their
    /// settings, whether to set "optimal" settings (their hardware check finds Wine's graphics
    /// adapter new) and, after a start that did not end normally, whether to run in safe mode.
    /// Either "Yes" replaces the player's video settings. The games and their programs are the
    /// ones Siliconium answers these questions for (kit/tools/steam-games.sh, dialog-guard.c).
    /// Not listed: Black Ops 4 and the games after it are not on Steam or will not run (page 36).
    public var startupDialogExecutables: [String] = []
    /// Unreal Engine console variables written into the game's own user settings before it
    /// starts (`UnrealEngineConfig`). Not from Proton's table: FineWine's own, for games that
    /// need a setting because something here is slower or different than on a Windows PC.
    public var unrealEngine: UnrealEngineSettings?

    public var isEmpty: Bool {
        environment.isEmpty && dllOverrides.isEmpty && startupDialogExecutables.isEmpty && unrealEngine == nil
    }

    /// The fixes for a Steam app id, or none. The games are listed in `game-fixes.json`.
    public static func fixes(forSteamAppID appID: String) -> GameFixes {
        GameFixTable.bundled.games[appID] ?? GameFixes()
    }

    /// The name of the game `windowsPath` is the program of, if it is one that stays on MoltenVK
    /// whatever Vulkan driver its prefix asks for. Unlike the fixes above this is not from
    /// Proton's table and does not go by Steam app id: the game is not started through Steam.
    public static func moltenVKOnlyGame(forWindowsPath windowsPath: String) -> String? {
        guard let program = programFix(forWindowsPath: windowsPath), program.moltenVKOnly else { return nil }
        return program.name
    }

    /// The game that keeps a whole prefix on MoltenVK: one of its programs. The driver is the
    /// same for every program of a prefix, so it is the prefix that is kept there, not one
    /// program. A prefix made for the game's installer has no entry for the game until it is
    /// installed, so until then its programs (the installer, the launcher) use the prefix's
    /// setting.
    public static func moltenVKOnlyGame(in prefix: Prefix) -> String? {
        for program in prefix.metadata.programs {
            if let game = moltenVKOnlyGame(forWindowsPath: program.windowsPath) { return game }
        }
        return nil
    }

    /// The arguments FineWine adds for the program at `windowsPath`, if it is one that needs some.
    /// They are added when FineWine starts the program and the prefix has Game fixes on; the
    /// program's own arguments come after them, and one it has already is not added again. A
    /// launcher that starts the game itself does not get them.
    public static func launchArguments(forWindowsPath windowsPath: String) -> [String] {
        programFix(forWindowsPath: windowsPath)?.launchArguments ?? []
    }

    /// The fix of `launchArguments`, to show it.
    static func knownArguments(forWindowsPath windowsPath: String) -> [KnownGameFix] {
        guard let program = programFix(forWindowsPath: windowsPath), !program.launchArguments.isEmpty else { return [] }
        return [KnownGameFix(kind: .launchArguments, detail: program.launchArguments.joined(separator: " "), source: program.source)]
    }

    private static func programFix(forWindowsPath windowsPath: String) -> GameFixTable.ProgramFix? {
        GameFixTable.bundled.programs[WindowsPath.lastComponent(windowsPath).lowercased()]
    }
}

/// Finds the Steam app id of a game that was not started by Steam: from a `steam_appid.txt`
/// beside the program or up to two folders above it, or from the Steam library the game is
/// installed in (`steamapps/appmanifest_<id>.acf` naming the game's folder).
public enum SteamAppIDFinder {
    public static func appID(forProgramAt url: URL, fileManager: FileManager = .default) -> String? {
        var folder = url.deletingLastPathComponent()
        var folders: [URL] = []
        for _ in 0..<3 {
            folders.append(folder)
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        for candidate in folders {
            if let text = try? String(contentsOf: candidate.appendingPathComponent("steam_appid.txt"), encoding: .utf8),
               let id = digits(text) { return id }
        }
        // <library>/steamapps/common/<game folder>/...
        let parts = url.standardizedFileURL.pathComponents
        guard let common = parts.lastIndex(where: { $0.lowercased() == "common" }), common >= 1,
              parts[common - 1].lowercased() == "steamapps", common + 1 < parts.count else { return nil }
        let gameFolder = parts[common + 1]
        let steamapps = URL(fileURLWithPath: NSString.path(withComponents: Array(parts[..<common])), isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(atPath: steamapps.path) else { return nil }
        for entry in entries where entry.hasPrefix("appmanifest_") && entry.hasSuffix(".acf") {
            guard let text = try? String(contentsOf: steamapps.appendingPathComponent(entry), encoding: .utf8),
                  installDir(inManifest: text)?.caseInsensitiveCompare(gameFolder) == .orderedSame else { continue }
            return digits(String(entry.dropFirst("appmanifest_".count).dropLast(".acf".count)))
        }
        return nil
    }

    static func digits(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 12 && trimmed.allSatisfy(\.isNumber) ? trimmed : nil
    }

    /// The value of `"installdir"` in an app manifest.
    static func installDir(inManifest text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\"", omittingEmptySubsequences: false)
            // <tabs>"installdir"<tabs>"<value>"
            if fields.count >= 5, fields[1].lowercased() == "installdir" { return String(fields[3]) }
        }
        return nil
    }
}
