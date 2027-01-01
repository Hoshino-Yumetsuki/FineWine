import Foundation

extension PrefixService {
    /// The known fixes of the prefix's games that work with its runtime, each once. It reads the
    /// games' files, so not for the main thread.
    public func knownGameFixes(_ prefix: Prefix) -> [KnownGameFix] {
        if prefix.metadata.runtimeID == RuntimeStore.fexRunnerID {
            guard let states = try? DarwinFEXShaderCaches() else { return [] }
            return knownFEXGameFixes(prefix, states: states)
        }
        guard let planner = try? planner(for: prefix) else { return [] }
        var seen: Set<KnownGameFix> = []
        return prefix.metadata.programs.flatMap { planner.knownFixes(for: $0) }.filter { seen.insert($0).inserted }
    }

    func knownFEXGameFixes(_ prefix: Prefix, states: DarwinFEXShaderCaches) -> [KnownGameFix] {
        // Negotiate once, outside the launch lock. A preview needn't wait the full VM query timeout.
        struct Targets: Decodable { let targets: [RunnerTarget] }
        guard FEXProgramDraft.supports(prefix.metadata), let runtime = try? runtime(for: prefix),
              let features = runtime.runnerHello?.fexSettingsFeatures, let client = runtime.runnerClient else { return [] }
        let kinds = Set(DarwinFEXLaunchPolicy.gameFixKinds(for: features))
        guard !kinds.isEmpty, let targets = try? client.decodeQuery(Targets.self, ["targets"], timeout: 1).targets,
              targets.count == 1, targets[0].id == RuntimeStore.fexTarget, targets[0].isAvailable else { return [] }
        return (try? states.withState(id: prefix.id, directory: prefix.directory, exclusive: true) { fd, _, data, verify in
            let fixes = try DarwinFEXUnreal.knownFixes(stateFD: fd, metadata: data, kinds: kinds)
            try verify()
            return fixes
        }) ?? []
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
