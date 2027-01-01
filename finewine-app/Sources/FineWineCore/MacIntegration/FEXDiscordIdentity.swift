// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Local hints for DiscordApplicationCatalog.match, not a guest process list. RunnerProcesses
/// knows the display name of the launch, not which executable a launcher may have started.
public enum FEXDiscordIdentity {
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
