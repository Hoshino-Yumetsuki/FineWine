// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Classify the parsed command, not its raw text or any argument that happens to
/// end in .exe. Only the runner can check the actual file and its ownership.
public enum FEXCommandTarget: Equatable, Sendable {
    case guestEXE, localEXE, localMSI, guestDocument

    /// Syntax only. Reject newlines before Program.command trims the input. The
    /// current receipt, sharing policy and locked guest lookup still apply.
    public static func parse(_ text: String, in prefix: Prefix) -> Program? {
        guard FEXProgramDraft.supports(prefix.metadata), !text.contains(where: \.isNewline),
              let parsed = try? Program.command(text, in: prefix, onRunner: true) else { return nil }
        guard !parsed.arguments.isEmpty else { return parsed }
        let editor = DarwinFEXDocument.isNotepad(parsed.windowsPath)
        if editor, parsed.arguments.count == 1 { return DarwinFEXDocument.notepadCommand(parsed) }
        if let document = DarwinFEXDocument.pastedCommand(parsed, line: text, afterEditor: editor) { return document }
        return editor ? nil : parsed
    }

    /// Re-evaluate the current folder policy when editing or running a saved
    /// command, not just when the original document was picked.
    public init?(_ program: Program, hello: RunnerHello?, settings: PrefixSettings) {
        self.init(program, hello: hello)
        if self == .guestDocument && !settings.keepsFEXDownloadsPrivate { return nil }
    }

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
        } else if DarwinFEXDocument.supported(by: hello), Self.acceptsDocument(program) {
            // Only a private launch policy conveys isCommand. Keep --path literal;
            // the runner checks the file and supplies the fixed Wine handler.
            self = .guestDocument
        } else {
            // A saved raw System32 editor + argv would bypass --check-document.
            // Only the normalized document may carry a filename to this handler.
            guard program.arguments.isEmpty || !DarwinFEXDocument.isNotepad(path) else { return nil }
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

    fileprivate static func acceptsDocument(_ program: Program) -> Bool {
        program.arguments.isEmpty && program.workingDirectory.isEmpty && DarwinFEXDocument.validPath(program.windowsPath)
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

/// The app can check the spelling. Only FineWineRunnerPlan, called inside claim(),
/// can verify a document and its fixed handler on the selected private drive.
public enum DarwinFEXDocument {
    public static let extensions = ["txt", "ini"]
    private static let handler = ["windows", "system32", "notepad.exe"]
    private static let handlerPath = "c:\\" + handler.joined(separator: "\\")

    /// Only the editor the runner actually verifies. No basename matching on
    /// arbitrary paths, %SystemRoot% substitution, current directory or PATH.
    fileprivate static func isNotepad(_ path: String) -> Bool {
        guard path.utf8.count <= handlerPath.utf8.count, path.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let name = path.lowercased()
        let executable = name.hasSuffix(".exe") ? name : name + ".exe"
        return executable == "notepad.exe" || executable == handlerPath
    }

    /// Syntax only. Run and Edit must agree on when a previous EXE's cwd no
    /// longer applies. Eligibility still requires both receipts and a locked lookup.
    public static func validPath(_ path: String) -> Bool { parts(path) != nil }

    /// Accept the ordinary Windows Run spelling, but never turn the editor name
    /// into an EXE launch. Persist just the document, like a selection in Browse.
    public static func notepadCommand(_ command: Program) -> Program? {
        guard isNotepad(command.windowsPath), command.arguments.count == 1 else { return nil }
        return document(command, path: command.arguments[0])
    }

    /// ARM can stat a pasted path with spaces. Here only the supervisor knows
    /// C:. Keep the literal spelling (including doubled spaces) and let it check
    /// the whole file under claim. Never retry a missing file as a shorter EXE.
    fileprivate static func pastedCommand(_ command: Program, line: String, afterEditor: Bool) -> Program? {
        guard afterEditor || WindowsPath.driveLetter(command.windowsPath) == "c" else { return nil }
        var raw = line.trimmingCharacters(in: .whitespaces)[...]
        if afterEditor {
            // Neither accepted editor spelling contains whitespace, even if quoted.
            raw = raw.drop(while: { $0 != " " && $0 != "\t" }).drop(while: { $0 == " " || $0 == "\t" })
        }
        let path = String(raw)
        guard let result = document(command, path: path),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "\"&;^`")) == nil else { return nil }
        // Don't swallow an EXE and its argv, a second document, or switches.
        // Ambiguous filenames still work when explicitly quoted.
        let words = path.split(separator: " ")
        guard words.count > 1,
              !words.dropLast().contains(where: { WindowsPath.lastComponent(String($0)).contains(".") }),
              !words.dropFirst().contains(where: { $0.hasPrefix("-") || $0.hasPrefix("\\") }) else { return nil }
        return result
    }

    private static func document(_ command: Program, path: String) -> Program? {
        guard command.isCommand, command.runnerKey == nil, command.workingDirectory.isEmpty,
              let file = parts(path)?.last else { return nil }
        var document = command
        document.name = (file as NSString).deletingPathExtension
        document.windowsPath = path
        document.arguments = []
        return document
    }

    public static func supported(by hello: RunnerHello?) -> Bool {
        guard let hello, hello.isDarwinFEX else { return false }
        return hello.has("fex.command-open.v1") && hello.has("fex.launch-policy.v1")
    }

    /// Only the command picker may select a document. Finder, Add Program
    /// and installer staging still require their normal executable checks.
    public static func commandPath(for file: URL, in prefix: Prefix, hello: RunnerHello?) -> String? {
        commandPath(for: file, in: prefix, hello: hello, drive: DarwinFEXDrive())
    }

    static func commandPath(for file: URL, in prefix: Prefix, hello: RunnerHello?, drive: DarwinFEXDrive) -> String? {
        guard supported(by: hello), prefix.metadata.settings.keepsFEXDownloadsPrivate,
              !file.hasDirectoryPath, file.query == nil, file.fragment == nil,
              extensions.contains(file.pathExtension.lowercased()), let path = try? DarwinFEXLocalDirectory.path(file)
        else { return nil }
        return drive.withDrive(for: prefix) { locked in
            let base = try DarwinFEXLocalDirectory.path(locked.url) + "/"
            guard path.hasPrefix(base) else { throw unsafe }
            let relative = path.dropFirst(base.count)
            guard !relative.contains("\\") else { throw unsafe }
            let guest = "C:\\" + relative.replacingOccurrences(of: "/", with: "\\")
            guard let parts = parts(guest) else { throw unsafe }
            var lookup = DarwinFEXLaunchLookup(drive: locked, limit: 65_536)
            try lookup.checkFile(parts)
            return guest
        }
    }

    public static let maxInputBytes = 3 * 259 // UTF-8 upper bound for 259 UTF-16 code units.
    private static let unsafe = DarwinFEXLocalDirectory.Failure.unsafe

    /// Wine's txtfile and inifile open verbs take one filename in Notepad's WCHAR[MAX_PATH].
    private static func parts(_ path: String) -> [String]? {
        guard path.utf16.count < 260, extensions.contains((path as NSString).pathExtension.lowercased()),
              WindowsPath.driveLetter(path) == "c", path.rangeOfCharacter(from: CharacterSet(charactersIn: "%~")) == nil,
              FEXProgramDraft.guestPath(path, directory: false) != nil else { return nil }
        let parts = path.unicodeScalars.dropFirst(3).split(separator: "\\").map(String.init)
        guard let file = parts.last, file.count > 4, parts.count <= 64,
              !DarwinFEXStorage.excluded(parts, privateDownloads: false) else { return nil }
        for part in parts {
            // Wine matches DOS devices before the first extension, ignoring trailing spaces.
            let stem = String(part.unicodeScalars.prefix { $0 != "." }).trimmingCharacters(in: .whitespaces).uppercased()
            guard part.utf8.count <= 255, !["AUX", "CLOCK$", "CON", "CONIN$", "CONOUT$", "NUL", "PRN"].contains(stem),
                  !(stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && stem.last?.isNumber == true)
            else { return nil }
        }
        return parts
    }

    /// The runner authenticates its package and sets cwd to ROOT. Neither the
    /// state location nor the reference PE is selectable by command input.
    public static func check(input: Data, stateFD: Int32) throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        try check(input: input, stateFD: stateFD, package: SnapshotDirectory(root))
    }

    static func check(input: Data, stateFD: Int32, package: SnapshotDirectory) throws {
        // Foundation's String(data:encoding:) can silently discard an initial BOM.
        guard input.count <= maxInputBytes, let path = String(validating: input, as: UTF8.self),
              let components = parts(path) else { throw unsafe }
        var walk = try DarwinFEXLaunchLookup(stateFD: stateFD, limit: 65_536, requireBootstrap: true)
        var wine = package
        for part in ["opt", "wine-devel", "lib", "wine", "x86_64-windows"] { wine = try wine.directory(part) }
        let reference = try wine.read("notepad.exe", limit: 8 << 20)
        guard reference.dropFirst(PrefixHealth.wineDLLMarkerOffset).starts(with: "Wine builtin DLL\0".utf8) else { throw unsafe }
        try walk.checkFile(components)
        try walk.checkFile(handler, builtin: reference)
    }
}

private extension DarwinFEXLaunchLookup {
    mutating func checkFile(_ parts: [String], builtin: Data? = nil) throws {
        var parent = try drive.directory([])
        for part in parts.dropLast() {
            let (name, inode) = try unique(part, in: parent)
            parent = try parent.directory(name)
            var info = stat()
            guard fstat(parent.fd, &info) == 0, info.st_dev == drive.device, info.st_ino == inode,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        }
        guard let leaf = parts.last else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        let (name, inode) = try unique(leaf, in: parent)
        func regular(_ info: stat) -> Bool {
            info.st_dev == drive.device && info.st_ino == inode && info.st_mode & S_IFMT == S_IFREG &&
            info.st_nlink == 1 && info.st_uid == getuid() && info.st_mode & 0o400 != 0 &&
            info.st_mode & 0o6022 == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
        }
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, regular(info) else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        let fd = openat(parent.fd, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, regular(info) else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        // Never read the document. Check the whole handler, not a forgeable DOS stub.
        if let builtin {
            let url = drive.url.appendingPathComponent(parts.joined(separator: "/"), isDirectory: false)
            guard info.st_size == builtin.count, OpenedFileInput(url, descriptor: fd)?.kind == .amd64,
                  try FileHandle(fileDescriptor: fd).read(upToCount: builtin.count + 1) == builtin else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        }
    }
}

/// Per-invocation rows for an already negotiated fex.launch-policy.v1 command.
/// The log destination stays with the caller, never in argv or the environment.
enum DarwinFEXCommand {
    static func environment(for program: Program, settings: PrefixSettings,
                            log: CommandLog) throws -> [EnvironmentVariable] {
        let executable = program.windowsPath.lowercased().hasSuffix(".exe") &&
            WindowsPath.lastComponent(program.windowsPath).utf8.count > 4
        guard program.isCommand, program.runnerKey == nil, executable || FEXCommandTarget.acceptsDocument(program) else {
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
