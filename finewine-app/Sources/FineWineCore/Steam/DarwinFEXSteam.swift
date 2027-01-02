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
              request.count == 2, let path = request["windowsPath"], let id = request["steamAppID"] else { return nil }
        return verifiedAppID(id: id, path: path) {
            try DarwinFEXLaunchLookup(stateFD: stateFD, limit: 32_768, requireBootstrap: false)
        }
    }

    private static func verifiedAppID(id: String, path: String, open: () throws -> DarwinFEXLaunchLookup) -> String? {
        guard SteamClient.isCanonicalGameAppID(id), path.utf8.count <= 4096,
              path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#),
              FEXProgramDraft.guestPath(path, directory: false) == "C:\\" + path.dropFirst(3) else { return nil }
        let parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        let lower = parts.map { $0.lowercased() }
        guard parts.count <= 64, parts.allSatisfy({ $0.utf8.count <= 255 }),
              let apps = lower.firstIndex(of: "steamapps"), lower.lastIndex(of: "steamapps") == apps,
              apps + 3 < parts.count, lower[apps + 1] == "common",
              !lower.contains(where: { excludedFolders.contains($0) || $0.hasSuffix(".lnk") || $0.hasSuffix(".url") }),
              let exe = parts.last, isProgram(exe), var lookup = try? open() else { return nil }

        return (try? lookup.matchesSteamProgram(parts, apps: apps, id: id)) == true ? id : nil
    }

    /// Only switches with existing per-launch WSD consumers. This is not a list of
    /// environment variables a prefix or program may set.
    private enum Option: String {
        case hud = "FINEWINE_HUD", fullscreen = "FINEWINE_FULLSCREEN", rawMouse = "FINEWINE_RAW_MOUSE"
        case renderScale = "FINEWINE_RENDER_SCALE", metalFX = "FINEWINE_METALFX"

        func supported(by hello: RunnerHello) -> Bool {
            guard let display = hello.fexDisplayFeatures else { return false }
            switch self {
            case .hud: return display.contains(.metalHUD)
            case .fullscreen: return display.contains(.fullScreenModes)
            case .rawMouse: return hello.fexSettingsFeatures?.contains(.input) == true
            case .renderScale: return true // --render-percent is part of the base display contract.
            case .metalFX: return display.contains(.metalFX)
            }
        }
    }

    /// Unlike Mac Steam's collect(), never eat an unknown, malformed or unsupported game
    /// argument. Check the saved invocation and installation before consuming even one word.
    static func launchOptions(for program: Program, in prefix: Prefix, hello: RunnerHello,
                              states: DarwinFEXShaderCaches? = nil)
        -> (arguments: [String], values: [(name: String, value: String)])? {
        guard hello.has("fex.steam-app-id.v1"), FEXProgramDraft.supports(prefix.metadata),
              !program.isCommand, program.runnerKey == nil, let id = prefix.metadata.steamAppID,
              SteamClient.isCanonicalGameAppID(id) else { return nil }
        var values: [(name: String, value: String)] = []
        var arguments: [String] = []
        let end = program.arguments.firstIndex(of: "--") ?? program.arguments.endIndex
        for word in program.arguments[..<end] {
            guard let (name, raw) = SteamGameSettings.assignment(word), let option = Option(rawValue: name),
                  option.supported(by: hello), let setting = SteamGameSettings.setting(named: name),
                  let value = SteamGameSettings.normalized(setting, raw),
                  option != .renderScale || setting.normalized(raw) != nil || raw == value || raw == value + "%" else {
                arguments.append(word)
                continue
            }
            values.removeAll { $0.name == name }
            values.append((name, value))
        }
        guard !values.isEmpty else { return nil }
        arguments.append(contentsOf: program.arguments[end...])

        func matches(_ metadata: PrefixMetadata) -> Bool {
            metadata.steamAppID == id && metadata.programs.filter {
                !$0.isCommand && ($0.runnerKey ?? "").isEmpty &&
                    $0.windowsPath.caseInsensitiveCompare(program.windowsPath) == .orderedSame
            } == [program]
        }
        guard matches(prefix.metadata), let store = states ?? (try? DarwinFEXShaderCaches()) else { return nil }
        // One nonblocking app-side claim. The library lookup borrows this descriptor;
        // the runner makes its own independent claim only after Invocation returns.
        let installed: Bool? = try? store.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
            fd, url, data, verify -> Bool in
            let saved = try PrefixStore.decoder.decode(PrefixMetadata.self, from: data)
            guard matches(saved) else { return false }
            // withState already authenticated the owner and took LOCK_EX. Use its locked
            // drive, not the inherited-FD lock probe used by --check-steam-program.
            let checked = verifiedAppID(id: id, path: program.windowsPath) {
                let (state, drive) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
                var volume = statfs()
                guard fstatfs(fd, &volume) == 0,
                      volume.f_flags & UInt32(MNT_LOCAL | MNT_IGNORE_OWNERSHIP | MNT_EXPORTED) == UInt32(MNT_LOCAL),
                      try url.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal == true,
                      try !state.exists(DarwinFEXPlacement.journal) else { throw DarwinFEXShaderCaches.Failure.unsafeState }
                return DarwinFEXLaunchLookup(drive: drive, limit: 32_768)
            }
            guard checked == id else { return false }
            try verify()
            return true
        }
        guard installed == true else { return nil }
        return (arguments: arguments, values: values)
    }

    static func applyOption(name: String, value: String, to settings: inout PrefixSettings) {
        guard Option(rawValue: name) != nil, let setting = SteamGameSettings.setting(named: name),
              SteamGameSettings.normalized(setting, value) == value else { return }
        setting.apply(&settings, value)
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
