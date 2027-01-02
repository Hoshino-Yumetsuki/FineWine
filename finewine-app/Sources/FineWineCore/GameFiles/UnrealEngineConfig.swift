import Darwin
import Foundation

/// Console variables for one Unreal Engine game, set in the `[SystemSettings]` section of its
/// user `Engine.ini` (`drive_c/users/<user>/AppData/Local/<project>/Saved/Config/Windows/`),
/// which the engine reads at start-up and keeps when it writes the file back.
public struct UnrealEngineSettings: Equatable, Sendable {
    /// The game's project name: the folder under `AppData/Local` (`MGSDelta`).
    public var project: String
    /// Console variable names and values, in the order they are written.
    public var systemSettings: [(name: String, value: String)]

    public init(project: String, systemSettings: [(String, String)]) {
        self.project = project
        self.systemSettings = systemSettings.map { (name: $0.0, value: $0.1) }
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.project == b.project && a.systemSettings.map(\.name) == b.systemSettings.map(\.name)
            && a.systemSettings.map(\.value) == b.systemSettings.map(\.value)
    }
}

public enum UnrealEngineConfig {
    static let section = "[SystemSettings]"
    static let platforms = ["Windows", "WindowsNoEditor"]

    /// The user `Engine.ini` files the settings go into: one for each Windows user of the
    /// prefix (normally one), whether or not the game has made the file yet.
    public static func engineIniFiles(for settings: UnrealEngineSettings, inPrefix directory: URL,
                                      fileManager: FileManager = .default) -> [URL] {
        guard validName(settings.project) else { return [] }
        let users = directory.appendingPathComponent("drive_c/users", isDirectory: true)
        let names = ((try? fileManager.contentsOfDirectory(atPath: users.path)) ?? [])
            .filter { $0.lowercased() != "public" && !$0.hasPrefix(".") }.sorted()
        return names.map {
            users.appendingPathComponent($0, isDirectory: true)
                .appendingPathComponent("AppData/Local/\(settings.project)/Saved/Config/Windows/Engine.ini")
        }
    }

    /// Writes the settings into every user `Engine.ini` of the prefix. Returns the files changed.
    @discardableResult
    public static func apply(_ settings: UnrealEngineSettings, inPrefix directory: URL,
                             fileManager: FileManager = .default) -> [URL] {
        return edit(engineIniFiles(for: settings, inPrefix: directory, fileManager: fileManager),
                    inPrefix: directory, set: settings.systemSettings, remove: [])
    }

    /// The text of an ini file with each `name=value` set in `[SystemSettings]`: an existing line
    /// for the name there is replaced, a missing one added at the end of the section, and a
    /// missing section added at the end of the file. Everything else is left as it was,
    /// line endings included.
    public static func updated(_ text: String, with values: [(name: String, value: String)]) -> String {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.isEmpty ? [] : text.components(separatedBy: newline)
        // A file that ends with a newline splits into a last empty element; keep it last.
        let endedWithNewline = lines.last == ""
        if endedWithNewline { lines.removeLast() }

        var start = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(section) == .orderedSame }
        if start == nil {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty { lines.append("") }
            lines.append(section)
            start = lines.count - 1
        }
        for (name, value) in values {
            let begin = start! + 1
            var end = lines.count
            for i in begin..<lines.count where lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") { end = i; break }
            let wanted = "\(name)=\(value)"
            if let i = (begin..<end).first(where: { key(of: lines[$0])?.caseInsensitiveCompare(name) == .orderedSame }) {
                lines[i] = wanted
            } else {
                // After the section's last non-empty line.
                var at = end
                while at > begin, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
                lines.insert(wanted, at: at)
            }
        }
        return lines.joined(separator: newline) + newline
    }

    static func key(of line: String) -> String? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = line[..<eq].trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.hasPrefix(";") ? nil : name
    }
}

extension UnrealEngineConfig {
    /// Text operation only. Matching a value does not establish ownership; the launch
    /// editor checks the file's receipt before requesting a removal.
    public static func removing(_ text: String, name: String, ifValue value: String) -> String {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: newline)
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(section) == .orderedSame
        }) else { return text }
        var i = start + 1
        while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("[") {
            if key(of: lines[i])?.caseInsensitiveCompare(name) == .orderedSame,
               let eq = lines[i].firstIndex(of: "="),
               lines[i][lines[i].index(after: eq)...].trimmingCharacters(in: .whitespaces) == value {
                lines.remove(at: i)
                continue
            }
            i += 1
        }
        return lines.joined(separator: newline)
    }

    /// The Engine.ini files of an Unreal Engine project in the prefix: `Windows` (Unreal
    /// Engine 5) and `WindowsNoEditor` (4), whichever exist, or both when the game has not run.
    public static func engineIniFiles(project: String, inPrefix directory: URL,
                                      fileManager: FileManager = .default) -> [URL] {
        guard validName(project) else { return [] }
        let users = directory.appendingPathComponent("drive_c/users", isDirectory: true)
        let names = ((try? fileManager.contentsOfDirectory(atPath: users.path)) ?? [])
            .filter { $0.lowercased() != "public" && !$0.hasPrefix(".") }.sorted()
        var out: [URL] = []
        for name in names {
            let config = users.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("AppData/Local/\(project)/Saved/Config", isDirectory: true)
            let existing = platforms.filter {
                fileManager.fileExists(atPath: config.appendingPathComponent($0).path)
            }
            for folder in existing.isEmpty ? platforms : existing {
                out.append(config.appendingPathComponent("\(folder)/Engine.ini"))
            }
        }
        return out
    }

    /// Sets and removes values in the project's Engine.ini files. Returns the files changed.
    @discardableResult
    public static func edit(project: String, inPrefix directory: URL,
                            set values: [(name: String, value: String)],
                            removeIfFineWines removals: [(name: String, value: String)],
                            fileManager: FileManager = .default) -> [URL] {
        return edit(engineIniFiles(project: project, inPrefix: directory, fileManager: fileManager),
                    inPrefix: directory, set: values, remove: removals)
    }

    private static func edit(_ files: [URL], inPrefix directory: URL,
                             set values: [(name: String, value: String)],
                             remove: [(name: String, value: String)]) -> [URL] {
        guard let prefix = try? Directory(taking: open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
        else { return [] }
        var changed: [URL] = []
        for file in files {
            let parent = file.deletingLastPathComponent().pathComponents
            guard parent.starts(with: directory.pathComponents) else { continue }
            let relative = Array(parent.dropFirst(directory.pathComponents.count))
            guard let folder = try? prefix.directory(relative, create: !values.isEmpty),
                  let publish = try? folder.prepare(set: values, remove: remove) else { continue }
            do {
                try publish()
                changed.append(file)
            } catch { continue }
        }
        return changed
    }
}

extension UnrealEngineConfig {
    private static let unsafe = FineWineError("unsafe Unreal Engine path or file")
    private static let failed = FineWineError("cannot update Unreal Engine settings")
    private static let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters).union(.newlines)

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasSuffix(".") && !name.hasSuffix(" ") &&
            name.rangeOfCharacter(from: forbidden) == nil
    }

    struct Snapshot: Equatable {
        let inode: ino_t
        let mode: mode_t
        let data: Data
        let receipt: Data
    }

    // Keep the exact lines we supplied on the inode we publish. An unmarked file
    // (including an older installation or one rewritten by the game) is player-owned.
    // The attribute can never supply a new setting, value, path or removal command.
    private static let attribute = "org.finewine.unreal-settings.v1"
    private static let receiptLimit = 4096

    // Copies may carry extended attributes, and an in-place rewrite may leave them
    // untouched. Neither transfers ownership to the new copy or revision.
    private static func revision(_ info: stat) -> Data {
        Data("\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)\n".utf8)
    }

    private static func managedEdit(_ text: String, receipt: Data, set values: [(name: String, value: String)],
                                    remove: [(name: String, value: String)]) -> (text: String, receipt: Data)? {
        let previous = Set((String(data: receipt, encoding: .utf8) ?? "").split(separator: "\n"))
        let names = Set((values + remove).map { $0.name.lowercased() })
        var present = Set<String>(), owned = Set<String>()
        var inside = false, found = false
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        for line in text.components(separatedBy: newline) {
            // The line editor must not consume an unrelated key across mixed line endings.
            guard !line.contains(where: \.isNewline) else { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inside = trimmed.caseInsensitiveCompare(section) == .orderedSame
                if inside && found { return nil }
                found = found || inside
            } else if inside, let key = key(of: line),
                      let name = names.first(where: { key.caseInsensitiveCompare($0) == .orderedSame }) {
                guard present.insert(name).inserted else { return nil }
                if previous.contains(line[...]) { owned.insert(name) }
            }
        }
        let allowed = values.filter { !present.contains($0.name.lowercased()) || owned.contains($0.name.lowercased()) }
        var result = text
        for item in remove where owned.contains(item.name.lowercased()) {
            result = removing(result, name: item.name, ifValue: item.value)
        }
        if !allowed.isEmpty { result = updated(result, with: allowed) }
        guard result != text else { return nil }
        let lines = allowed.map { "\($0.name)=\($0.value)" }.joined(separator: "\n")
        return (result, Data(lines.utf8))
    }

    /// Each lookup is a single component relative to an open, owned directory.
    /// Hold the final descriptor from preflight through publication, including cleanup.
    final class Directory {
        let fd: Int32
        let device: dev_t

        init(taking fd: Int32, on volume: dev_t? = nil) throws {
            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o022 == 0, volume == nil || volume == info.st_dev else {
                if fd >= 0 { close(fd) }
                throw unsafe
            }
            self.fd = fd
            device = info.st_dev
        }

        deinit { close(fd) }

        func directory(_ components: [String], create: Bool = false) throws -> Directory? {
            var parent = self
            for name in components {
                guard validName(name) else { throw unsafe }
                if create && mkdirat(parent.fd, name, 0o700) != 0 && errno != EEXIST { throw failed }
                let next = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                if next < 0 && errno == ENOENT && !create { return nil }
                parent = try Directory(taking: next, on: device)
            }
            return parent
        }

        func regular(_ name: String) throws -> stat? {
            guard validName(name) else { throw unsafe }
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw unsafe
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_dev == device, info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_mode & 0o022 == 0 else { throw unsafe }
            return info
        }

        func read(_ name: String, limit: Int) throws -> Snapshot? {
            guard let entry = try regular(name) else { return nil }
            let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { throw unsafe }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_dev == device, info.st_ino == entry.st_ino,
                  info.st_uid == getuid(), info.st_mode == entry.st_mode,
                  info.st_nlink == 1, info.st_size >= 0, info.st_size <= limit else { throw unsafe }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard data.count == info.st_size else { throw unsafe }
            var receipt = Data()
            if name == "Engine.ini" {
                var bytes = [UInt8](repeating: 0, count: receiptLimit)
                let count = fgetxattr(file, attribute, &bytes, receiptLimit, 0, 0)
                let prefix = revision(info)
                if count > prefix.count, bytes.starts(with: prefix) {
                    receipt = Data(bytes[prefix.count..<count])
                }
            }
            return Snapshot(inode: info.st_ino, mode: info.st_mode, data: data, receipt: receipt)
        }

        func prepare(set values: [(name: String, value: String)],
                     remove: [(name: String, value: String)], createIfMissing: Bool = true) throws -> (() throws -> Void)? {
            let old = try read("Engine.ini", limit: TextFileContents.sizeLimit)
            // Never seed a game installation just because it contains a platform directory.
            if old == nil && (!createIfMissing || values.isEmpty) { return nil }
            if let old, old.mode & 0o200 == 0 || old.mode & 0o111 != 0 { return nil }
            let data = old?.data ?? Data()
            guard var contents = TextFileContents.decode(data), !contents.text.utf8.contains(0) else { throw unsafe }
            // Keep unmarked UTF-16LE unmarked, and refuse any other lossy round trip.
            let omitBOM = contents.encoding == .utf16LE && !data.starts(with: [0xff, 0xfe])
            func encode(_ file: TextFileContents) -> Data {
                let bytes = file.encoded()
                return omitBOM ? Data(bytes.dropFirst(2)) : bytes
            }
            guard encode(contents) == data else { throw unsafe }
            guard let change = managedEdit(contents.text, receipt: old?.receipt ?? Data(), set: values, remove: remove)
            else { return nil }
            contents.text = change.text
            let updated = encode(contents)
            guard updated.count <= TextFileContents.sizeLimit else { throw failed }
            return { try self.replaceIni(updated, receipt: change.receipt, replacing: old) }
        }

        private func replaceIni(_ data: Data, receipt: Data, replacing old: Snapshot?) throws {
            let stage = ".finewine-ue-\(UUID().uuidString)"
            let file = openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw failed }
            defer { close(file); unlinkat(fd, stage, 0) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            var staged = stat()
            guard fstat(file, &staged) == 0 else { throw failed }
            if !receipt.isEmpty {
                let record = revision(staged) + receipt
                guard record.count <= receiptLimit else { throw failed }
                let result = record.withUnsafeBytes { fsetxattr(file, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE) }
                guard result == 0 else { throw failed }
            }
            guard try read("Engine.ini", limit: TextFileContents.sizeLimit) == old,
                  try regular(stage)?.st_ino == staged.st_ino,
                  renameatx_np(fd, stage, fd, "Engine.ini", old == nil ? UInt32(RENAME_EXCL) : 0) == 0 else { throw failed }
        }
    }
}

/// Finds the Unreal Engine project a program belongs to, from its files: a packaged game's
/// `<Project>/Binaries/Win64/<Project>-Win64-Shipping.exe`, or the small start-up program
/// beside the `<Project>` folder (`MGSDelta.exe` next to `MGSDelta/Binaries/Win64`).
public enum UnrealEngineProject {
    static let builds = [(platform: "Win64", suffixes: ["-Win64-Shipping", "-Win64-Test", "-Win64-DebugGame"]),
                         (platform: "WinGDK", suffixes: ["-WinGDK-Shipping"])]
    static let suffixes = builds.flatMap(\.suffixes)

    typealias Directory = UnrealEngineConfig.Directory

    static func packagedName(_ stem: String, platform: String, parent: String?) throws -> String? {
        guard let build = builds.first(where: { $0.platform.lowercased() == platform.lowercased() }),
              let suffix = build.suffixes.first(where: { stem.lowercased().hasSuffix($0.lowercased()) }) else { return nil }
        let name = String(stem.dropLast(suffix.count))
        guard UnrealEngineConfig.validName(name) else { throw FineWineError("invalid Unreal Engine project name") }
        return parent?.lowercased() == name.lowercased() ? name : nil
    }

    /// Only a fixed, named package beside the requested image. A lone UE game somewhere
    /// under a launcher (or a saved program in the same prefix) isn't a launch target.
    static func launcherProject(_ name: String, beside folder: Directory) throws -> Directory? {
        guard UnrealEngineConfig.validName(name), let root = try folder.directory([name]),
              let binaries = try root.directory(["Binaries"]) else { return nil }
        for build in builds {
            guard let bin = try binaries.directory([build.platform]) else { continue }
            for suffix in build.suffixes {
                let file = name + suffix + ".exe"
                if file.utf8.count <= 255, try bin.regular(file) != nil { return root }
            }
        }
        return nil
    }

    public static func name(forProgramAt exe: URL, fileManager _: FileManager = .default) -> String? {
        guard exe.isFileURL, exe.pathExtension.lowercased() == "exe" else { return nil }
        let stem = exe.deletingPathExtension().lastPathComponent
        let folder = exe.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        let binary = parent.lastPathComponent.lowercased() == "binaries"
        let base = binary ? parent.deletingLastPathComponent() : folder
        guard let anchor = try? Directory(taking: open(base.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
              let bin = try? anchor.directory(binary ? [parent.lastPathComponent, folder.lastPathComponent] : []),
              (try? bin.regular(exe.lastPathComponent)) != nil else { return nil }
        if binary { return try? packagedName(stem, platform: folder.lastPathComponent, parent: base.lastPathComponent) }
        return (try? launcherProject(stem, beside: anchor)) == nil ? nil : stem
    }

    /// The executables of the project that draw: the shipping program the start-up program
    /// starts, for caches kept by executable name.
    public static func drawingExecutables(forProgramAt exe: URL, fileManager: FileManager = .default) -> [String] {
        guard let project = name(forProgramAt: exe, fileManager: fileManager) else { return [] }
        let stem = exe.deletingPathExtension().lastPathComponent
        let folder = stem == project
            ? exe.deletingLastPathComponent().appendingPathComponent("\(project)/Binaries/Win64", isDirectory: true)
            : exe.deletingLastPathComponent()
        let files = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.filter { name in suffixes.contains { name.lowercased() == (project + $0 + ".exe").lowercased() } }.sorted()
    }
}

/// This Mac's processors, for settings chosen to fit it.
public enum HostMachine {
    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, value > 0 else { return nil }
        return Int(value)
    }

    /// Performance cores (all cores on a Mac without efficiency cores).
    public static var performanceCores: Int {
        sysctlInt("hw.perflevel0.physicalcpu") ?? sysctlInt("hw.physicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount
    }
}
