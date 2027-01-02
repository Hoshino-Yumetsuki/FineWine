// SPDX-License-Identifier: LGPL-2.1-or-later
import FineWineCore
import Foundation

/// Keep the original entry and restore generation across SwiftUI redraws and modal panels.
/// Other programs and settings may change while the editor is open; never write them back.
struct ProgramEditTarget: Identifiable {
    let prefix: Prefix
    let original: Program
    let revision: Int
    var id: UUID { original.id }
    var keyed: Bool { prefix.isFEXMetadataPrefix && original.runnerKey != nil }
    var editsCommandLine: Bool { prefix.isFEXMetadataPrefix && original.isCommand && !keyed }

    var launchText: String {
        RunCommandTarget.line(original.windowsPath, arguments: original.arguments, fex: prefix.isFEXMetadataPrefix)
    }

    /// Saved FEX commands have one editable Open line, just like Run. Keep the
    /// entry's identity and options, not a newly constructed Program. A failed
    /// parse must invalidate the target, never fall back to the old executable.
    func launchInput(_ input: Program, text: String) -> (program: Program, arguments: String) {
        guard editsCommandLine else { return (input, text) }
        let command = RunCommandTarget.parseFEXLine(text, in: prefix)
        var program = input
        program.windowsPath = command?.windowsPath ?? ""
        program.arguments = command?.arguments ?? []
        if program.windowsPath != input.windowsPath, DarwinFEXDocument.validPath(program.windowsPath) {
            program.workingDirectory = "" // A document cannot inherit the previous EXE's cwd.
        }
        return (program, program.arguments.map(ProgramScanner.quotedArgument).joined(separator: " "))
    }

    func current(_ candidate: Prefix?, revision: Int, busy: Bool) -> Prefix? {
        guard !busy, revision == self.revision, let candidate, OpenedFilePresenter.sameTarget(prefix, candidate),
              candidate.metadata.programs.filter({ $0.id == id }) == [original] else { return nil }
        return candidate
    }

    func canLinkGame(hello: RunnerHello?) -> Bool {
        guard !keyed, !original.isCommand else { return false }
        if !prefix.isFEXMetadataPrefix { return !prefix.metadata.looksLikeRunnerPrefix }
        return hello?.isDarwinFEX == true && hello?.has("fex.launch-policy.v1") == true &&
            hello?.has("fex.unreal-settings.v1") == true && hello?.has("fex.unreal-launcher.v1") == true
    }

    /// Follow changes of the default folder, but keep an explicit working directory.
    static func replaceExecutable(_ path: String, in program: inout Program) {
        if program.isCommand && (path.hasPrefix("/") || DarwinFEXDocument.validPath(path)) {
            program.workingDirectory = ""
        } else if !program.workingDirectory.isEmpty,
                  program.workingDirectory.caseInsensitiveCompare(WindowsPath.directory(program.windowsPath)) == .orderedSame {
            program.workingDirectory = WindowsPath.directory(path)
        }
        program.windowsPath = path
    }

    func validated(_ input: Program, arguments: String, in current: Prefix, hello: RunnerHello?,
                   preview: Bool = false) throws -> Program {
        let unavailable = FineWineError(tr("error.destination_unavailable"))
        guard input.id == id, input.runnerKey == original.runnerKey, input.isCommand == original.isCommand,
              input.shortcutPath == original.shortcutPath, OpenedFilePresenter.sameTarget(prefix, current) else { throw unavailable }
        if let game = input.unrealGamePath, game != original.unrealGamePath || input.windowsPath != original.windowsPath {
            guard canLinkGame(hello: hello), UnrealEngineProject.acceptsGame(game, for: input.windowsPath) else {
                throw FineWineError(tr("editor.unreal_invalid"))
            }
        }
        var program = input
        guard prefix.isFEXMetadataPrefix else {
            program.name = input.name.trimmingCharacters(in: .whitespaces)
            guard !program.name.isEmpty else { throw FineWineError(tr("editor.name_label")) }
            guard !input.windowsPath.isEmpty else { throw FineWineError(tr("editor.executable_label")) }
            if let problem = EnvironmentVariable.perProgramProblems(input.environment).first { throw FineWineError(problem) }
            program.arguments = ProgramScanner.splitArguments(arguments)
            return ProgramIconEditor.edited(program, original: original)
        }
        guard FEXProgramDraft.supports(current.metadata), let hello, hello.isDarwinFEX else { throw unavailable }
        guard let name = FEXProgramDraft.displayName(input.name) else { throw FineWineError(tr("editor.name_label")) }
        program.name = name
        let invalid = FineWineError(tr(program.isCommand ? "command.fex_invalid" : "command.invalid"))
        if keyed {
            // The runner selects the actual executable and defaults by key, not by path.
            var renamed = original
            renamed.name = program.name
            guard renamed == program, !program.isCommand else { throw invalid }
            return renamed
        }
        guard let parsed = FEXCommandTarget.parsedArguments(arguments) else { throw invalid }
        program.arguments = parsed
        if program.isCommand {
            if program.windowsPath.hasPrefix("/") {
                // A hand-typed command bypasses the panel. Resolve aliases only
                // on save; rendering the editor must never probe the file system.
                if !preview, DarwinFEXDrive.isInState(URL(fileURLWithPath: program.windowsPath)) { throw invalid }
                program.workingDirectory = "" // run-file does not support --cwd
                if program.windowsPath.lowercased().hasSuffix(".msi") { program.environment = [] }
            }
            guard let target = FEXCommandTarget(program, hello: hello, settings: current.metadata.settings) else { throw invalid }
            if target == .localMSI { return ProgramIconEditor.edited(program, original: original) }
        } else {
            var draft = FEXProgramDraft()
            draft.name = program.name
            draft.executable = program.windowsPath
            draft.workingDirectory = program.workingDirectory
            switch draft.program(in: current.metadata, replacing: program) {
            case .success(let checked): program = checked
            case .failure(.unsupportedPrefix): throw unavailable
            case .failure(let problem): throw FineWineError(draft.pathHint(problem))
            }
            guard FEXCommandTarget.acceptsCommandLine(executable: program.windowsPath, arguments: parsed) else { throw invalid }
        }
        let runner = RunnerSettings(fexHello: hello)
        if runner.showsLaunchPolicy {
            // Hidden legacy rows are retained, not replaced with a filtered launch request.
            let hidden: (EnvironmentVariable) -> Bool = { !runner.showsFEXVariable($0.name) }
            guard program.environment.filter(hidden) == original.environment.filter(hidden) else { throw invalid }
            let visible = program.environment.filter { runner.showsFEXVariable($0.name) }
            if let problem = EnvironmentVariable.perProgramProblems(visible).first { throw FineWineError(problem) }
            try DarwinFEXLaunchPolicy.validateProgramEnvironment(visible, hello: hello, prefix: current.metadata.settings)
        } else if program.environment != original.environment { throw unavailable }
        return ProgramIconEditor.edited(program, original: original)
    }
}

extension FEXProgramDraft {
    func pathHint(_ problem: Problem) -> String {
        switch problem {
        case .unsupportedPrefix: return tr("runner.fex.targets_err")
        case .executable: return tr("editor.executable_label") + ": " + tr("command.fex_placeholder")
        case .name: return tr("editor.name_label") + ": " + suggestedName
        case .workingDirectory: return tr("editor.start_in_label") + ": " + suggestedDirectory
        case .alreadyAdded(let name): return tr("error.path_exists", name)
        }
    }
}
