import Foundation

extension PrefixService {
    /// Whether one of the prefix's programs is a game with known fixes that work with its
    /// runtime. It reads the games' files, so not for the main thread.
    public func hasKnownGameFixes(_ prefix: Prefix) -> Bool {
        guard let planner = try? planner(for: prefix) else { return false }
        return prefix.metadata.programs.contains { planner.hasKnownFixes(for: $0) }
    }

    /// Turns the known fixes on or off for the prefix's games, from their next start. Nothing in
    /// the registry depends on it, so Wine is not run and other settings that still wait to be
    /// applied keep waiting.
    public func setGameFixes(_ on: Bool, in prefix: Prefix) throws -> Prefix {
        var updated = prefix
        updated.metadata.settings.gameFixes = on
        updated.metadata.appliedSettings?.gameFixes = on
        try prefixes.save(updated)
        return updated
    }
}
