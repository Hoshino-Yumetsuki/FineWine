import Foundation

/// An installed program in the runner's C: drive, not a Mac file or a command line.
/// Only the runner knows the guest filesystem; validate the syntax without probing it.
public struct FEXProgramDraft: Equatable, Sendable {
    public var executable = ""
    public var name = ""
    public var workingDirectory = ""

    public init() {}

    public enum Problem: Error, Equatable {
        case unsupportedPrefix, executable, name, workingDirectory, alreadyAdded(String)
    }

    /// The caller also checks the runtime's negotiated FEX feature.
    public static func supports(_ prefix: PrefixMetadata) -> Bool {
        prefix.runtimeID == RuntimeStore.fexRunnerID && prefix.runnerTarget == RuntimeStore.fexTarget
    }

    private var path: String? {
        guard let path = Self.guestPath(executable, directory: false) else { return nil }
        let file = WindowsPath.lastComponent(path)
        guard file.lowercased().hasSuffix(".exe"), file.count > 4 else { return nil }
        return path
    }

    public var suggestedName: String { path.map { String(WindowsPath.lastComponent($0).dropLast(4)) } ?? "" }
    public var suggestedDirectory: String { path.map(WindowsPath.directory) ?? "" }

    public func program(in prefix: PrefixMetadata) -> Result<Program, Problem> {
        guard Self.supports(prefix) else { return .failure(.unsupportedPrefix) }
        guard let path else { return .failure(.executable) }
        let title = (name.isEmpty ? suggestedName : name).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, title != ".", title != "..", Self.singleLine(name),
              !title.contains("/"), !title.contains("\\") else { return .failure(.name) }
        let directory = workingDirectory.isEmpty ? WindowsPath.directory(path) : workingDirectory
        guard let cwd = Self.guestPath(directory, directory: true),
              cwd.caseInsensitiveCompare(path) != .orderedSame else { return .failure(.workingDirectory) }

        // addProgram merges installed entries by path. Never clear an existing
        // runner key (and its launch defaults) or overwrite a user's settings.
        if let existing = prefix.programs.first(where: {
            !$0.isCommand && $0.windowsPath.caseInsensitiveCompare(path) == .orderedSame
        }) { return .failure(.alreadyAdded(existing.name)) }
        return .success(Program(name: title, windowsPath: path, workingDirectory: cwd))
    }

    private static func singleLine(_ text: String) -> Bool {
        text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    /// `launch --path` and `--cwd` accept absolute C:\ paths only. Allow the
    /// surrounding quotes from Windows' Copy as Path, never arguments or a shell.
    private static func guestPath(_ input: String, directory: Bool) -> String? {
        guard singleLine(input) else { return nil }
        var value = input.trimmingCharacters(in: .whitespaces)
        if value.first == "\"", value.last == "\"" { value = String(value.dropFirst().dropLast()) }
        guard WindowsPath.driveLetter(value) == "c", value.dropFirst(2).first == "\\" else { return nil }
        var tail = String(value.dropFirst(3))
        if directory && tail.isEmpty { return "C:\\" }
        if directory && tail.last == "\\" { tail.removeLast() }
        guard tail.rangeOfCharacter(from: CharacterSet(charactersIn: "/:*?\"<>|")) == nil else { return nil }
        for part in tail.split(separator: "\\", omittingEmptySubsequences: false) {
            // Trailing dots/spaces alias other names on Windows, including . and .. .
            guard !part.isEmpty, part.last != ".", part.last != " " else { return nil }
        }
        return "C:\\" + tail
    }
}
