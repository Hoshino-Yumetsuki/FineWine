// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Only the runner can verify an installed --path against the saved prefix and the consumer
/// receipt. It supplies the original metadata ID separately from the game-fix lookup, which
/// may instead come from a local marker. Neither a basename nor a fix identifies an app.
public enum DarwinFEXSteam {
    static func appID(saved: String?, lookup: String?, executable: String, isCommand: Bool) -> String? {
        guard !isCommand, let saved, saved == lookup, SteamClient.isCanonicalGameAppID(saved),
              isProgram(executable) else { return nil }
        return saved
    }

    private static func isProgram(_ executable: String) -> Bool {
        let name = executable.lowercased()
        return name.count > 4 && executable == WindowsPath.lastComponent(executable)
            && ProgramScanner.isProgram(name: "", target: executable)
            && WineTool(rawValue: String(name.dropLast(4))) == nil && !name.hasPrefix("fex-x64-")
            && !helpers.contains(name)
    }

    private static let helpers: Set<String> = [
        "steam.exe", "fwsteam.exe", "steamservice.exe", "steamwebhelper.exe", "iscriptevaluator.exe",
        "explorer.exe", "reg.exe", "wineboot.exe", "wineconsole.exe", "msiexec.exe", "setup.exe", "install.exe",
        "input.exe", "rundll32.exe", "powershell.exe", "wscript.exe", "cscript.exe", "start.exe"
    ]

    private static let excludedFolders: Set<String> = [
        "windows", "system32", "syswow64", "dosdevices", "finewineinput", "downloads", "downloading", "staging",
        "legacycompat", "_commonredist", "steamworks shared"
    ]

    /// The runner checks the registered prefix, saved program and invocation type under its claim.
    /// This second check proves the installation on that same drive, never by a steam_appid.txt,
    /// a shortcut, a host library or a path read out of runner.owner. Failure is an ordinary launch.
    public static func verifiedAppID(input: Data, stateFD: Int32) throws -> String? {
        guard input.count <= 32 << 10, let request = try? JSONDecoder().decode([String: String].self, from: input),
              request.count == 2, let path = request["windowsPath"], let id = request["steamAppID"],
              SteamClient.isCanonicalGameAppID(id), path.utf8.count <= 4096,
              path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#),
              FEXProgramDraft.guestPath(path, directory: false) == "C:\\" + path.dropFirst(3) else { return nil }
        let parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        let lower = parts.map { $0.lowercased() }
        guard parts.count <= 64, parts.allSatisfy({ $0.utf8.count <= 255 }),
              let apps = lower.firstIndex(of: "steamapps"), lower.lastIndex(of: "steamapps") == apps,
              apps + 3 < parts.count, lower[apps + 1] == "common",
              !lower.contains(where: { excludedFolders.contains($0) || $0.hasSuffix(".lnk") || $0.hasSuffix(".url") }),
              let exe = parts.last, isProgram(exe),
              var lookup = try? DarwinFEXLaunchLookup(stateFD: stateFD, limit: 32_768, requireBootstrap: false) else { return nil }

        return (try? lookup.matchesSteamProgram(parts, apps: apps, id: id)) == true ? id : nil
    }
}

private extension DarwinFEXLaunchLookup {
    mutating func matchesSteamProgram(_ parts: [String], apps: Int, id: String) throws -> Bool {
        var folder = try drive.directory([])
        var physical = [String]()
        for (index, part) in parts.enumerated() {
            if index == apps + 1 {
                let (file, _) = try unique("appmanifest_\(id).acf", in: folder)
                let data = try folder.read(file, limit: WindowsSteam.manifestLimit)
                guard let state = WindowsSteam.appState(data),
                      let installed = WindowsSteam.installedFolder(in: state, appID: id),
                      installed.caseInsensitiveCompare(parts[apps + 2]) == .orderedSame else { return false }
            }
            let (name, _) = try unique(part, in: folder)
            physical.append(name)
            if index < parts.count - 1 {
                folder = try folder.directory(name)
                guard try folder.device() == drive.device else { return false }
            }
        }
        // Repeat the no-follow walk from the locked drive and check a single-link AMD64 PE,
        // not just a regular file with an .exe suffix.
        _ = try drive.executable(physical)
        return true
    }
}
