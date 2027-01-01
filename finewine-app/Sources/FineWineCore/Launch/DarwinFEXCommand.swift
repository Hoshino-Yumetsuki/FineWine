// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Classify the parsed command, not its raw text or any argument that happens to
/// end in .exe. File ownership and payload checks still belong to run-file.
public enum FEXCommandTarget: Equatable, Sendable {
    case guestEXE, localEXE, localMSI

    public init?(_ program: Program, hello: RunnerHello?) {
        guard let hello, hello.isDarwinFEX, program.isCommand, program.runnerKey == nil else { return nil }
        let path = program.windowsPath
        guard path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        // Match the argument budget of DarwinFEXLaunchPolicy.Invocation, including separators.
        var remaining = 32767
        for argument in program.arguments {
            remaining -= argument.utf16.count + 1
            guard remaining >= 0, !argument.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                return nil
            }
        }

        if path.hasPrefix("/") {
            let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard let file = parts.last, file.count > 4,
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            switch file.suffix(4).lowercased() {
            case ".exe": self = .localEXE
            case ".msi":
                guard hello.has("fex.msi.v1"), program.environment.isEmpty,
                      Self.acceptsMSIArguments(program.arguments) else { return nil }
                self = .localMSI
            default: return nil
            }
        } else {
            // The parser has already removed command-line quotes. Don't let the
            // installed-program editor trim or unquote an otherwise invalid path.
            var draft = FEXProgramDraft()
            draft.executable = path
            guard WindowsPath.driveLetter(path) == "c", path.lowercased().hasSuffix(".exe"),
                  !draft.suggestedName.isEmpty else { return nil }
            self = .guestEXE
        }
    }

    static func acceptsMSIArguments(_ arguments: [String]) -> Bool {
        arguments.isEmpty || (arguments.count == 1 && ["/qn", "/quiet"].contains(arguments[0].lowercased()))
    }
}

/// Per-invocation rows for an already negotiated fex.launch-policy.v1 command.
/// The log destination stays with the caller, never in argv or the environment.
enum DarwinFEXCommand {
    static func environment(for program: Program, settings: PrefixSettings,
                            log: CommandLog) throws -> [EnvironmentVariable] {
        guard program.isCommand, program.runnerKey == nil, program.windowsPath.lowercased().hasSuffix(".exe"),
              WindowsPath.lastComponent(program.windowsPath).utf8.count > 4 else {
            throw FineWineError(tr("command.invalid"))
        }

        var rows = program.environment
        let selected = rows.last { $0.name == "WINEDEBUG" }?.value ?? settings.wineDebugChannels
        // An explicit empty override means silence on FEX, even with debug logging on.
        let base = selected.isEmpty ? "-all" : selected
        let channels = log.wineDebugChannels(appendingTo: base)

        // DarwinFEXLaunchPolicy delegates the grammar and combined byte limit to
        // DarwinFEXPlan. Check only the winning channels here, without probing an
        // audio device or resolving the user's archive preferences in the app.
        var check = PrefixSettings()
        check.matchAudioDevicePeriod = false
        check.metalPipelineArchive = false
        check.debugChannels = channels
        _ = try DarwinFEXPlan(settings: check, displayScale: 1)

        guard channels != base else { return rows }
        rows.removeAll { $0.name == "WINEDEBUG" }
        rows.append(EnvironmentVariable(name: "WINEDEBUG", value: channels))
        return rows
    }
}
