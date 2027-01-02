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
        if path.hasPrefix("/") {
            // run-file has no --cwd; never silently discard a guest working directory.
            guard program.workingDirectory.isEmpty else { return nil }
            let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard let file = parts.last, file.count > 4,
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            switch file.suffix(4).lowercased() {
            case ".exe":
                // runner.py stages the selected Mac file; the host path isn't part of argv.
                guard Self.acceptsCommandLine(executable: #"C:\FineWineInput\input.exe"#,
                                              arguments: program.arguments) else { return nil }
                self = .localEXE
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
                  !draft.suggestedName.isEmpty,
                  Self.acceptsCommandLine(executable: path, arguments: program.arguments) else { return nil }
            let cwd = program.workingDirectory
            if !cwd.isEmpty {
                guard cwd.utf16.count <= Self.inputLimit, WindowsPath.driveLetter(cwd) == "c",
                      cwd == cwd.trimmingCharacters(in: .whitespaces),
                      let directory = FEXProgramDraft.guestPath(cwd, directory: true),
                      directory.caseInsensitiveCompare(path) != .orderedSame else { return nil }
            }
            self = .guestEXE
        }
    }

    /// Unlike legacy shortcut import, the editable argument field must not silently
    /// convert a missing closing quote into a different saved command.
    public static func parsedArguments(_ text: String) -> [String]? {
        guard !text.contains("\0"), !text.contains(where: \.isNewline) else { return nil }
        let parsed = ProgramScanner.parseArguments(text)
        return parsed.balanced ? parsed.arguments : nil
    }

    // fex-x64-launch.c reserves a trailing NUL in each of its two UTF-16 buffers.
    private static let inputLimit = 32767 - 1

    /// Check both the NUL-delimited argv file (including its final NUL) and the
    /// escaped CreateProcessW line. `executable` is the actual guest-side path.
    public static func acceptsCommandLine(executable: String, arguments: [String]) -> Bool {
        var records = 0, line = 0
        func append(_ word: String) -> Bool {
            if records != 0 { line += 1 } // separator
            records += word.utf16.count + 1
            guard records <= inputLimit else { return false }
            // The helper examines code units, not composed Swift Characters. A
            // space or quote with an adjoining combining mark still needs quoting.
            var quoted = word.isEmpty, slashes = 0
            for unit in word.utf16 {
                // Saved argv bypasses the text parser. Refuse the same Unicode
                // line separators here as in the Run and Edit fields.
                guard unit >= 32, !(127...159).contains(unit), unit != 0x2028, unit != 0x2029 else { return false }
                line += 1
                if unit == 0x20 || unit == 0x22 { quoted = true }
                if unit == 0x22 { line += slashes + 1 }
                slashes = unit == 0x5c ? slashes + 1 : 0
            }
            if quoted { line += 2 + slashes }
            return line <= inputLimit
        }
        return !executable.isEmpty && append(executable) && arguments.allSatisfy(append)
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
