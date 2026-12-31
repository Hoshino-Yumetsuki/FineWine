import Foundation

extension PrefixService {
    /// The known fixes of the prefix's games that work with its runtime, each once. It reads the
    /// games' files, so not for the main thread.
    public func knownGameFixes(_ prefix: Prefix) -> [KnownGameFix] {
        guard let planner = try? planner(for: prefix) else { return [] }
        var seen: Set<KnownGameFix> = []
        return prefix.metadata.programs.flatMap { planner.knownFixes(for: $0) }.filter { seen.insert($0).inserted }
    }

    /// Turns the game fixes on or off for the prefix's games, and with `changes` says which, from
    /// their next start. Nothing in the registry depends on it, so Wine is not run and other
    /// settings that still wait to be applied keep waiting.
    public func setGameFixes(_ on: Bool, changes: GameFixChanges? = nil, in prefix: Prefix) throws -> Prefix {
        var updated = prefix
        let changes = changes ?? prefix.metadata.settings.gameFixChanges
        updated.metadata.settings.gameFixes = on
        updated.metadata.settings.gameFixChanges = changes
        updated.metadata.appliedSettings?.gameFixes = on
        updated.metadata.appliedSettings?.gameFixChanges = changes
        try prefixes.save(updated)
        return updated
    }
}
