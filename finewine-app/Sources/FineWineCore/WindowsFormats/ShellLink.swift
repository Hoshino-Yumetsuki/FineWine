import Foundation

/// A Windows shortcut (`.lnk`), reduced to what FineWine needs to offer the program it points at.
public struct ShellLink: Equatable, Sendable {
    public var target: String
    public var arguments: String
    public var workingDirectory: String
    public var description: String
    /// The file the shortcut takes its icon from, when it names one other than its target.
    public var iconLocation: String

    /// Parses the Shell Link binary format ([MS-SHLLINK]). Returns `nil` for data that isn't a
    /// shortcut or that doesn't name a local file.
    public init?(data: Data) {
        let bytes = [UInt8](data)
        func u16(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        }
        func ansiString(at offset: Int) -> String? {
            guard offset >= 0, offset < bytes.count else { return nil }
            let end = bytes[offset...].firstIndex(of: 0) ?? bytes.count
            return String(bytes: bytes[offset..<end], encoding: .windowsCP1252)
        }
        func unicodeString(at offset: Int) -> String? {
            var units: [UInt16] = []
            var position = offset
            while let unit = u16(position), unit != 0 {
                units.append(UInt16(unit))
                position += 2
            }
            return String(decoding: units, as: UTF16.self)
        }

        guard u32(0) == 0x4C, bytes.count >= 0x4C,
              // The shortcut class id, {00021401-0000-0000-C000-000000000046}.
              Array(bytes[4..<20]) == [0x01, 0x14, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
                                       0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
              let flags = u32(0x14) else { return nil }
        let hasIDList = flags & 0x01 != 0
        let hasLinkInfo = flags & 0x02 != 0
        let isUnicode = flags & 0x80 != 0

        var offset = 0x4C
        if hasIDList {
            guard let size = u16(offset) else { return nil }
            offset += 2 + size
        }

        var localPath: String?
        if hasLinkInfo {
            guard let size = u32(offset), let headerSize = u32(offset + 4),
                  let infoFlags = u32(offset + 8), size >= 0x1C, offset + size <= bytes.count else { return nil }
            if infoFlags & 0x01 != 0 {   // VolumeIDAndLocalBasePath
                var base: String?
                if headerSize >= 0x24, let unicodeOffset = u32(offset + 0x1C), unicodeOffset != 0 {
                    base = unicodeString(at: offset + unicodeOffset)
                } else if let baseOffset = u32(offset + 0x10) {
                    base = ansiString(at: offset + baseOffset)
                }
                var suffix = ""
                if headerSize >= 0x24, let unicodeSuffix = u32(offset + 0x20), unicodeSuffix != 0 {
                    suffix = unicodeString(at: offset + unicodeSuffix) ?? ""
                } else if let suffixOffset = u32(offset + 0x18) {
                    suffix = ansiString(at: offset + suffixOffset) ?? ""
                }
                if let base { localPath = base + suffix }
            }
            offset += size
        }

        // StringData: counted strings, present in this order when their flag is set. Some
        // installers (miHoYo Launcher's) count the terminating null too; Windows stops at it.
        func readString() -> String? {
            guard let count = u16(offset) else { return nil }
            offset += 2
            if isUnicode {
                guard offset + count * 2 <= bytes.count else { return nil }
                var units: [UInt16] = []
                for i in 0..<count { units.append(UInt16(u16(offset + i * 2) ?? 0)) }
                offset += count * 2
                return String(decoding: units, as: UTF16.self).upToNull
            }
            guard offset + count <= bytes.count else { return nil }
            defer { offset += count }
            return String(bytes: bytes[offset..<offset + count], encoding: .windowsCP1252)?.upToNull
        }
        var strings: [Int: String] = [:]
        for bit in [0x04, 0x08, 0x10, 0x20, 0x40] where flags & bit != 0 {
            guard let string = readString() else { break }
            strings[bit] = string
        }

        guard let target = localPath, !target.isEmpty else { return nil }
        self.target = target
        self.description = strings[0x04] ?? ""
        self.workingDirectory = strings[0x10] ?? ""
        self.arguments = strings[0x20] ?? ""
        self.iconLocation = strings[0x40] ?? ""
    }
}

extension String {
    /// The text before the first null character, which is where Windows ends a string.
    var upToNull: String {
        guard let end = unicodeScalars.firstIndex(of: "\0") else { return self }
        return String(unicodeScalars[..<end])
    }
}

/// A program found in a prefix, from a shortcut or a Windows Steam installation.
public struct DiscoveredProgram: Equatable, Sendable {
    public var name: String
    public var windowsPath: String
    public var arguments: String
    public var workingDirectory: String
    /// The shortcut's own icon file, if it names one (an `.ico`, or another program).
    public var iconPath: String = ""
}

public enum ProgramScanner {
    /// Folders, relative to `drive_c`, where installers put shortcuts.
    static func shortcutFolders(driveC: URL) -> [URL] {
        var folders = [driveC.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu"),
                       driveC.appendingPathComponent("users/Public/Desktop")]
        let users = (try? FileManager.default.contentsOfDirectory(
            at: driveC.appendingPathComponent("users"), includingPropertiesForKeys: nil)) ?? []
        for user in users where user.lastPathComponent != "Public" {
            folders.append(user.appendingPathComponent("AppData/Roaming/Microsoft/Windows/Start Menu"))
            folders.append(user.appendingPathComponent("Desktop"))
        }
        return folders
    }

    /// The programs in a prefix, sorted by name. Keep shortcuts with different arguments:
    /// a launcher and "the launcher, opened on this game" are two programs to the user.
    public static func scan(prefix: URL, includeSteamManifests: Bool = true) -> [DiscoveredProgram] {
        let fm = FileManager.default
        var found: [String: DiscoveredProgram] = [:]
        for folder in shortcutFolders(driveC: prefix.appendingPathComponent("drive_c")) {
            guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walker where file.pathExtension.lowercased() == "lnk" {
                guard let data = try? Data(contentsOf: file), let link = ShellLink(data: data) else { continue }
                let name = file.deletingPathExtension().lastPathComponent
                guard isProgram(name: name, target: link.target) else { continue }
                // Launch validation needs a drive path, even when the Steam link uses %ProgramFiles(x86)%.
                let steamGame = WindowsSteam.appID(windowsPath: link.target, arguments: splitArguments(link.arguments)) != nil
                let target = steamGame ? SteamRun.helperWindowsPath : link.target
                let directory = steamGame ? expandingVariables(in: link.workingDirectory) : link.workingDirectory
                let key = target.lowercased() + "\u{0}" + link.arguments.trimmingCharacters(in: .whitespaces)
                if found[key] == nil {
                    found[key] = DiscoveredProgram(name: name, windowsPath: target,
                                                   arguments: link.arguments,
                                                   workingDirectory: directory,
                                                   iconPath: expandingVariables(in: link.iconLocation))
                }
            }
        }
        var programs = Array(found.values)
        let games = includeSteamManifests ? WindowsSteam.installedPrograms(in: prefix) : []
        if !games.isEmpty {
            // Prefer the installer's shortcuts, including their icons and launch options.
            func appID(_ program: DiscoveredProgram) -> String? {
                WindowsSteam.appID(windowsPath: program.windowsPath, arguments: splitArguments(program.arguments))
            }
            let linked = Set(programs.compactMap(appID))
            for game in games {
                if let id = appID(game), !linked.contains(id) { programs.append(game) }
            }
        }
        programs.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return programs
    }

    /// The Windows folders that icon paths in shortcuts are commonly written against.
    static let folderVariables: [String: String] = [
        "programfiles": #"C:\Program Files"#, "programw6432": #"C:\Program Files"#,
        "programfiles(x86)": #"C:\Program Files (x86)"#, "programdata": #"C:\ProgramData"#,
        "allusersprofile": #"C:\ProgramData"#, "systemroot": #"C:\windows"#, "windir": #"C:\windows"#,
        "systemdrive": "C:", "public": #"C:\users\Public"#,
    ]

    /// A path from a shortcut made usable: `%ProgramFiles%\Game\game.ico` spelled out, and
    /// forward slashes turned into backslashes. A variable that is not known is left as it is.
    static func expandingVariables(in path: String) -> String {
        var out = "", rest = Substring(path)
        while let open = rest.firstIndex(of: "%") {
            out += rest[..<open]
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "%") else { rest = rest[open...]; break }
            if let value = folderVariables[after[..<close].lowercased()] { out += value } else { out += rest[open...close] }
            rest = after[after.index(after: close)...]
        }
        return (out + rest).replacingOccurrences(of: "/", with: "\\")
    }

    static func isProgram(name: String, target: String) -> Bool {
        guard target.lowercased().hasSuffix(".exe") else { return false }
        let haystack = (name + " " + WindowsPath.lastComponent(target)).lowercased()
        return !["uninstall", "unins0", "uninst"].contains(where: haystack.contains)
    }

    public static func splitArguments(_ text: String) -> [String] {
        parseArguments(text).arguments
    }

    /// Backslashes are literal except just before a quote. There, pairs stand for one
    /// backslash, and an odd one left over makes the quote literal.
    static func parseArguments(_ text: String) -> (arguments: [String], balanced: Bool) {
        var out: [String] = []
        var current = ""
        var inQuotes = false, hasToken = false
        var slashes = 0
        for ch in text {
            if ch == "\\" { slashes += 1; continue }
            if slashes > 0 { current += String(repeating: "\\", count: ch == "\"" ? slashes / 2 : slashes) }
            if ch == "\"" {
                if slashes.isMultiple(of: 2) { inQuotes.toggle() } else { current.append(ch) }
                hasToken = true
            } else if ch == " " || ch == "\t", !inQuotes {
                if hasToken || slashes > 0 { out.append(current); current = ""; hasToken = false }
            } else {
                current.append(ch)
                hasToken = true
            }
            slashes = 0
        }
        if slashes > 0 { current += String(repeating: "\\", count: slashes) }
        if hasToken || slashes > 0 { out.append(current) }
        return (out, !inQuotes)
    }

    /// One argument as editable command-line text, including an empty argument or a path
    /// ending in a backslash before the closing quote.
    public static func quotedArgument(_ argument: String) -> String {
        guard argument.isEmpty || argument.contains(where: { $0 == " " || $0 == "\t" || $0 == "\"" }) else { return argument }
        var result = "\""
        var slashes = 0
        for ch in argument {
            if ch == "\"" { result += String(repeating: "\\", count: slashes + 1) }
            result.append(ch)
            slashes = ch == "\\" ? slashes + 1 : 0
        }
        return result + String(repeating: "\\", count: slashes) + "\""
    }
}
