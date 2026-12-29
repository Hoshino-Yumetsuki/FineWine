import Foundation

extension Program {
    /// The target and arguments of Windows Run. A Mac file on a VM goes through
    /// run-file rather than Wine's Z: drive.
    public static func command(_ text: String, in prefix: Prefix, onRunner: Bool = false,
                               environment: [EnvironmentVariable] = []) throws -> Program {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let (parts, balanced) = ProgramScanner.parseArguments(line)
        guard balanced, var path = parts.first, !path.trimmingCharacters(in: .whitespaces).isEmpty,
              !line.contains("\0"), !line.contains(where: \.isNewline) else {
            throw FineWineError(tr("command.invalid"))
        }
        if let problem = EnvironmentVariable.perProgramProblems(environment).first { throw FineWineError(problem) }
        // A pasted file or folder can contain spaces without being a command plus arguments.
        if parts.count > 1, !line.contains("\"") {
            let file = line.hasPrefix("/") ? URL(fileURLWithPath: line)
                : onRunner ? nil : WindowsPath.macURL(for: line, inPrefix: prefix.directory)
            if let file, FileManager.default.fileExists(atPath: file.path) { path = line }
        }
        let arguments = path == line ? [] : Array(parts.dropFirst())
        if path.hasPrefix("/") && !onRunner {
            path = WindowsPath.windowsPath(for: URL(fileURLWithPath: path), inPrefix: prefix.directory)
        }
        let file = WindowsPath.lastComponent(path)
        guard !file.isEmpty else { throw FineWineError(tr("command.invalid")) }
        let host = path.contains("://") ? URLComponents(string: path)?.host : nil
        var program = Program(name: host ?? (file as NSString).deletingPathExtension, windowsPath: path,
                              arguments: arguments, environment: environment)
        program.isCommand = true
        return program
    }

    /// Wine's start.exe opens shell associations and gives console programs their own
    /// input and window. /wait keeps the launch alive and returns the child's exit code.
    var wineCommand: [String] {
        ["start", "/wait", windowsPath] + arguments
    }
}

/// Output and additional WINEDEBUG channels for this invocation only, not part of a
/// saved program.
public struct CommandLog: Sendable {
    public let file: URL
    public let extraChannels: String

    public init(file: URL, extraChannels: String) {
        self.file = file
        self.extraChannels = extraChannels
    }

    private var channels: String {
        extraChannels.split(separator: ",").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ",")
    }

    public var requestsDriverTrace: Bool {
        LaunchPlanner.requestsDriverTrace(channels)
    }

    func wineDebugChannels(appendingTo base: String) -> String {
        let extra = channels
        if base.isEmpty { return extra }
        return extra.isEmpty ? base : base + "," + extra
    }

    func apply(to plan: inout LaunchPlan) {
        let base = plan.environment["WINEDEBUG"] ?? ""
        let effective = wineDebugChannels(appendingTo: base)
        if effective != base { plan.environment["WINEDEBUG"] = effective }
    }
}
