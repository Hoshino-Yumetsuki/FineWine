// SPDX-License-Identifier: LGPL-2.1-or-later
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

    /// Only settings with a real consumer in this launch. Neither prefix nor
    /// program environment rows can opt in to the Steam argument syntax.
    private enum Option: String {
        case hud = "FINEWINE_HUD", fullscreen = "FINEWINE_FULLSCREEN", rawMouse = "FINEWINE_RAW_MOUSE"
        case renderScale = "FINEWINE_RENDER_SCALE", metalFX = "FINEWINE_METALFX"
        case gameMode = "FINEWINE_GAME_MODE", sync = "FINEWINE_SYNC", graphics = "FINEWINE_GRAPHICS"

        func supported(_ value: String, by hello: RunnerHello) -> Bool {
            guard let display = hello.fexDisplayFeatures, let settings = hello.fexSettingsFeatures else { return false }
            switch self {
            case .hud: return display.contains(.metalHUD)
            case .fullscreen: return display.contains(.fullScreenModes)
            case .rawMouse: return settings.contains(.input)
            case .renderScale: return true // --render-percent is part of the base display contract.
            case .metalFX: return display.contains(.metalFX)
            case .gameMode: return settings.contains(.gameMode)
            case .sync: return settings.contains(.syncMode)
            case .graphics:
                guard let backend = GraphicsBackend(rawValue: value) else { return false }
                return DarwinFEXGraphics.effectiveBackend(for: backend, mesaAvailable: settings.contains(.mesaGraphics)) == backend
            }
        }
    }

    /// An invitation to check, not an installation proof. Keep all original words
    /// until the supervisor owns the UUID, including on a stale or legacy runner.
    static func optionRequest(for program: Program, in prefix: Prefix, hello: RunnerHello) -> String? {
        guard hello.has("fex.steam-app-id.v1"), hello.has("fex.steam-options.v1"), FEXProgramDraft.supports(prefix.metadata),
              !program.isCommand, program.runnerKey == nil, let id = prefix.metadata.steamAppID,
              SteamClient.isCanonicalGameAppID(id), program.arguments.prefix(while: { $0 != "--" }).contains(where: {
                  guard let (name, _) = SteamGameSettings.assignment($0) else { return false }
                  return Option(rawValue: name) != nil
              }), prefix.metadata.programs.filter({
                  !$0.isCommand && ($0.runnerKey ?? "").isEmpty &&
                      $0.windowsPath.caseInsensitiveCompare(program.windowsPath) == .orderedSame
              }) == [program] else { return nil }
        return id
    }

    /// The runner supplies the original saved argv and its current receipts, not
    /// a list of environment overrides. Return only indices: no new game arguments.
    struct LaunchOptions: Decodable {
        let arguments: [String]
        let features: [String]

        func apply(to settings: inout PrefixSettings) -> [Int] {
            let hello = RunnerHello(protocol: RuntimeManifest.runnerProtocolVersion, runner: RuntimeStore.fexRunnerID,
                                    features: features)
            guard hello.has("fex.steam-app-id.v1"), hello.has("fex.steam-options.v1") else { return [] }
            var indices = [Int]()
            var values = [(setting: SteamGameSetting, value: String)]()
            for (index, word) in arguments.enumerated() {
                if word == "--" { break }
                guard let (name, raw) = SteamGameSettings.assignment(word), let option = Option(rawValue: name),
                      let setting = SteamGameSettings.setting(named: name), let value = SteamGameSettings.normalized(setting, raw),
                      option.supported(value, by: hello),
                      option != .renderScale || setting.normalized(raw) != nil || raw == value || raw == value + "%" else { continue }
                indices.append(index)
                // Last occurrence wins. Do not let an earlier scale disable MetalFX
                // if a later word explicitly cancels that scale.
                values.removeAll { $0.setting.name == name }
                values.append((setting, value))
            }
            for (setting, value) in values { setting.apply(&settings, value) }
            return indices
        }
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
