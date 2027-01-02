import Foundation
import Darwin

extension Program {
    var windowsSteamAppID: String? {
        isCommand ? nil : WindowsSteam.appID(windowsPath: windowsPath, arguments: arguments)
    }
}

/// Games installed by the Windows client inside a prefix, not by the Mac Steam client.
enum WindowsSteam {
    static func appID(windowsPath: String, arguments: [String]) -> String? {
        guard arguments.count >= 2, arguments[0].caseInsensitiveCompare("-applaunch") == .orderedSame,
              let id = decimal(arguments[1]), id > 0,
              ProgramScanner.expandingVariables(in: windowsPath).caseInsensitiveCompare(SteamRun.helperWindowsPath) == .orderedSame else { return nil }
        return String(id)
    }

    /// Stay in the client's own library. An imported prefix can have links out to the Mac
    /// anywhere below it, including in place of drive_c or the Steam folder itself.
    static func installedPrograms(in prefix: URL) -> [DiscoveredProgram] {
        let root = open(prefix.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { return [] }
        defer { close(root) }
        let directory = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let steam = openat(root, SteamRun.steamFolderInPrefix, directory)
        guard steam >= 0 else { return [] }
        defer { close(steam) }

        var info = stat()
        guard fstatat(steam, "steam.exe", &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return [] }
        let apps = openat(steam, "steamapps", directory)
        guard apps >= 0 else { return [] }
        guard let entries = fdopendir(apps) else { close(apps); return [] }
        defer { closedir(entries) } // also closes apps
        let common = openat(apps, "common", directory)
        guard common >= 0 else { return [] }
        defer { close(common) }

        var programs: [DiscoveredProgram] = []
        let workingDirectory = WindowsPath.directory(SteamRun.helperWindowsPath)
        while let entry = readdir(entries) {
            let length = Int(entry.pointee.d_namlen)
            let file = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard file.hasPrefix("appmanifest_"), file.hasSuffix(".acf") else { continue }
            let id = String(file.dropFirst("appmanifest_".count).dropLast(".acf".count))
            guard SteamClient.isCanonicalGameAppID(id), let state = appState(file, in: apps),
                  let folder = installedFolder(in: state, appID: id),
                  let name = state["name"]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  fstatat(common, folder, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            programs.append(DiscoveredProgram(name: name, windowsPath: SteamRun.helperWindowsPath,
                                               arguments: "-applaunch \(id)", workingDirectory: workingDirectory))
        }
        return programs
    }

    private static let invalidFolderCharacters = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters)
    static let manifestLimit = 1 << 20

    static func installedFolder(in state: [String: String], appID: String) -> String? {
        guard state["appid"] == appID,
              let flags = decimal(state["stateflags"]), flags & 4 != 0, // FullyInstalled, possibly with an update pending
              let folder = state["installdir"], !folder.isEmpty, !folder.hasSuffix("."), !folder.hasSuffix(" "),
              folder.rangeOfCharacter(from: invalidFolderCharacters) == nil else { return nil }
        return folder
    }

    private static func decimal(_ value: String?) -> UInt32? {
        guard let value, value.first?.isNumber == true else { return nil } // UInt32 also accepts a leading +
        return UInt32(value)
    }

    private static func appState(_ file: String, in apps: Int32) -> [String: String]? {
        let fd = openat(apps, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= manifestLimit,
              let data = try? FileHandle(fileDescriptor: fd).read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { return nil }
        return appState(data)
    }

    /// FEX supplies bytes read through its own locked, no-follow directory descriptors.
    static func appState(_ data: Data) -> [String: String]? {
        guard data.count <= manifestLimit, let text = String(data: data, encoding: .utf8) else { return nil }

        // Only direct values in AppState count. In particular, a depot or user setting
        // with the same key must not make an incomplete download look installed.
        var rest = text[...]
        if rest.first == "\u{feff}" { rest.removeFirst() }
        func take(_ token: Character) -> Bool {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.first == token else { return false }
            rest.removeFirst()
            return true
        }
        func quoted() -> String? {
            guard take("\"") else { return nil }
            var value = ""
            while let ch = rest.popFirst() {
                if ch == "\"" { return value }
                if ch.isNewline || ch == "\0" { return nil }
                if ch == "\\", rest.first == "\\" || rest.first == "\"" { value.append(rest.removeFirst()) }
                else { value.append(ch) }
            }
            return nil
        }
        guard quoted()?.lowercased() == "appstate", take("{") else { return nil }
        var fields: [String: String] = [:]
        var keys = Set<String>()
        var depth = 1
        while depth > 0 {
            if take("}") { depth -= 1; continue }
            guard let key = quoted(), !key.isEmpty else { return nil }
            if depth == 1, !keys.insert(key.lowercased()).inserted { return nil }
            if take("{") { depth += 1; continue }
            guard let value = quoted() else { return nil }
            if depth == 1 { fields[key.lowercased()] = value }
        }
        return rest.allSatisfy(\.isWhitespace) ? fields : nil
    }
}
