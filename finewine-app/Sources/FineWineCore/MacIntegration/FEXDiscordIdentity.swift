// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Local hints for DiscordApplicationCatalog.match, not a guest process list. RunnerProcesses
/// knows the display name of the launch, not which executable a launcher may have started.
public enum FEXDiscordIdentity {
    /// Reads the explicit Wine helper opt-out for this launch, not permission to publish
    /// Rich Presence. Use the actual program, never a lookup by a possibly shared label.
    public static let presenceVariable = "FINEWINE_GAME_PRESENCE"

    public static func requestsWineHelperOptOut(for program: Program, in prefix: PrefixMetadata) -> Bool {
        guard FEXProgramDraft.supports(prefix) else { return false }
        let key = presenceVariable
        let row = LaunchPlanner.programVariables(program).kept.last { $0.name == key }
            ?? prefix.settings.environment.last { $0.name == key }
        // winemac patch 0039 checks off[0], not a parsed boolean or an exact string.
        return row?.value.utf8.first == UInt8(ascii: "0")
    }

    /// `nil` delegates to the existing non-FEX path. An empty array is a final answer for FEX:
    /// never inspect host processes or guess a saved executable from a stale session name.
    public static func executableNames(in prefix: PrefixMetadata, running: [String]) -> [String]? {
        guard prefix.runtimeID == RuntimeStore.fexRunnerID else { return nil }
        guard FEXProgramDraft.supports(prefix), running.count == 1, let name = running.first,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        // Resolve before filtering. A command or a keyed probe with the same name as an
        // installed program makes the identity ambiguous, not a match for the program.
        let matches = prefix.programs.filter { $0.name == name }
        guard matches.count == 1, let program = matches.first, !program.isCommand,
              (program.runnerKey ?? "").isEmpty else { return [] }

        // Use the guest form's path validation, never a Mac URL, shortcut, icon or argv.
        // RunningPrograms also rejects Wine tools and crash helpers. Its command parser
        // stops at the first .exe: require the extracted name to be the actual final leaf.
        var draft = FEXProgramDraft()
        draft.executable = program.windowsPath
        let file = DiscordApplicationCatalog.executableBasename(program.windowsPath)
        guard !draft.suggestedName.isEmpty, file != "msedgewebview2.exe",
              RunningPrograms.executableNames(commands: [program.windowsPath]) == [file] else { return [] }
        return [file]
    }
}
