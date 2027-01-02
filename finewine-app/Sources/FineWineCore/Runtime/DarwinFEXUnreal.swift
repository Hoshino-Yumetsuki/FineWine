// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Project only settings, never a host path, script or arbitrary ini lines. Wine's
/// video decoder uses the presence of the switch, independently of game detection.
public struct DarwinFEXUnreal: Codable, Equatable, Sendable {
    public let videos: Bool
    let ini: LaunchPlanner.UnrealPolicy

    public init(settings: PrefixSettings) {
        videos = settings.unrealEngineVideos
        ini = LaunchPlanner.UnrealPolicy(settings)
    }

    private struct Request: Decodable {
        let unreal: DarwinFEXUnreal
        let windowsPath: String
        let unrealGamePath: String?
        let steamAppID: String?
        let isCommand: Bool?
    }

    private typealias Directory = UnrealEngineConfig.Directory

    /// A read-only observation, not a token authorizing a later edit. An empty AppData
    /// result is just the first-launch fallback, not evidence that the game uses it.
    struct Inspection: Equatable {
        enum Root { case package, appData, ambiguous }
        let project: String
        let root: Root
        let platforms: [String]
        let engineIni: [String]
    }

    private struct Target {
        let inspection: Inspection
        let id: String?
        let user: Directory?
        let folders: [Directory]
    }

    /// For read-only acceptance against an already opened drive_c. No ownership claim,
    /// directory creation, INI content reads, or helper protocol for arbitrary host paths.
    /// Missing images fail inspection (not evidence that an installed launcher was ignored).
    static func inspect(windowsPath: String, driveFD: Int32, steamAppID: String? = nil) throws -> Inspection? {
        guard driveFD >= 3 else { throw invalid }
        return try target(executable(windowsPath), drive: Directory(taking: dup(driveFD)), steamAppID: steamAppID,
                          requireInstalled: true, detectedGame: { _ in })?.inspection
    }

    /// Separate helper invocation for an installed EXE, under runner.py's UUID claim.
    /// The inherited directory descriptor is the only authority. Never resolve dosdevices,
    /// enumerate Mac profiles or use a path supplied by a preset to locate the prefix.
    @discardableResult
    public static func apply(input: Data, stateFD: Int32, performanceCores: Int = HostMachine.performanceCores,
                             detectedGame: (String) -> Void = { _ in }) throws -> Int {
        guard stateFD >= 3, input.count <= 32 * 1024,
              let request = try? JSONDecoder().decode(Request.self, from: input) else { throw invalid }
        if request.isCommand == true { return 0 }
        let image = try executable(request.windowsPath)
        // A dup must share the runner's exclusive flock, not acquire a new claim on
        // an idle guest. A separate open must already be blocked even for a reader.
        let state = try Directory(taking: dup(stateFD))
        let probe = openat(state.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard probe >= 0 else { throw unsafe }
        defer { close(probe) }
        guard let owner = try state.regular("runner.owner"), owner.st_size > 0,
              flock(probe, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK,
              flock(state.fd, LOCK_EX | LOCK_NB) == 0 else { throw unsafe }
        guard let drive = try state.directory(["home", "prefix", "drive_c"]) else { return 0 }
        if let game = request.unrealGamePath {
            guard let selection = UnrealEngineProject.Selection(launcher: request.windowsPath, game: game) else { return 0 }
            // Missing or ambiguous installations are ordinary launcher runs. Never
            // project a launcher's Steam identity or overrides onto the game.
            return try selection.apply(to: drive, users: ["user"], policy: request.unreal.ini,
                                       performanceCores: performanceCores, requireAMD64: true)
        }
        guard let match = try target(image, drive: drive, steamAppID: request.steamAppID,
                                     requireInstalled: false, detectedGame: detectedGame),
              match.inspection.root != .ambiguous,
              let edits = request.unreal.ini.edits(steamAppID: match.id, performanceCores: performanceCores,
                                                   detectProject: { match.inspection.project }),
              edits.project == match.inspection.project else { return 0 }

        var folders = match.folders
        // Only the established AppData first-run policy can seed new platform trees.
        if folders.isEmpty, match.inspection.root == .appData, !edits.set.isEmpty,
           let config = try match.user?.directory(profilePath(edits.project), create: true) {
            folders = try UnrealEngineConfig.platforms.compactMap { try config.directory([$0], create: true) }
        }
        // Preflight both platforms before replacing either.
        let pending = try folders.compactMap {
            try $0.prepare(set: edits.set, remove: edits.remove, createIfMissing: match.inspection.root == .appData)
        }
        for publish in pending { try publish() }
        return pending.count
    }

    private static func profilePath(_ project: String) -> [String] {
        ["AppData", "Local", project, "Saved", "Config"]
    }

    private static func target(_ image: ([String], String), drive: Directory, steamAppID: String?, requireInstalled: Bool,
                               detectedGame: (String) -> Void) throws -> Target? {
        let (parts, exe) = image
        // Keep the project root open while checking a direct binary. Never walk back up
        // from Win64, or re-open a different tree to find the game's Saved directory.
        let platform = parts.count >= 2 && parts[parts.count - 2].lowercased() == "binaries" ? parts.last : nil
        let base = parts.dropLast(platform == nil ? 0 : 2)
        guard parts.first?.lowercased() != "windows", let anchor = try drive.directory(Array(base)),
              let folder = try anchor.directory(Array(parts.dropFirst(base.count))),
              try folder.regular(exe) != nil else {
            if requireInstalled { throw invalid }
            return nil
        }

        var lookup = SteamLookup()
        let id = try steamAppID ?? lookup.steamID(in: parts, drive: drive)
        if steamAppID == nil, let id, DarwinFEXLaunchPolicy.hasGuestFixes(id) { detectedGame(id) }
        // A bundled Steam fix names its project even on opt-out. It may identify a
        // differently named launcher, but never a different installation to search.
        let known = id.flatMap { GameFixes.fixes(forSteamAppID: $0).unrealEngine?.project }
        let stem = String(exe.dropLast(4))
        let name: String, package: Directory?
        if let platform {
            let direct = try UnrealEngineProject.packagedName(stem, platform: platform, parent: base.last)
            guard let project = known ?? direct else { return nil }
            name = project
            package = direct?.lowercased() == project.lowercased() ? anchor : nil
        } else {
            name = known ?? stem
            package = try UnrealEngineProject.launcherProject(name, beside: anchor)
            guard package != nil || known != nil else { return nil }
        }
        guard UnrealEngineConfig.validName(name) else { throw invalid }

        func platforms(in config: Directory?) throws -> [(String, Directory)] {
            try UnrealEngineConfig.platforms.compactMap { platform in
                try config?.directory([platform]).map { (platform, $0) }
            }
        }
        let local = try platforms(in: package?.directory(["Saved", "Config"]))
        let user = try drive.directory(["users", "user"])
        let profile = try platforms(in: user?.directory(profilePath(name)))
        if !local.isEmpty && !profile.isEmpty {
            let conflict = Inspection(project: name, root: .ambiguous, platforms: [], engineIni: [])
            return Target(inspection: conflict, id: id, user: nil, folders: [])
        }
        let root: Inspection.Root = local.isEmpty ? .appData : .package
        let selected = local.isEmpty ? profile : local
        let existing = try selected.filter { try $0.1.regular("Engine.ini") != nil }
        let inspection = Inspection(project: name, root: root, platforms: selected.map(\.0), engineIni: existing.map(\.0))
        return Target(inspection: inspection, id: id, user: user, folders: selected.map(\.1))
    }

    private static func executable(_ path: String) throws -> ([String], String) {
        guard path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#), path.utf8.count <= 4096 else { throw invalid }
        var parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        guard parts.count <= 64, parts.allSatisfy(UnrealEngineConfig.validName), let exe = parts.popLast(),
              exe.lowercased().hasSuffix(".exe"), exe.count > 4 else { throw invalid }
        return (parts, exe)
    }

    /// Read only the snapshot supplied by withState. No project detection, INI edits or library walk.
    static func knownFixes(stateFD: Int32, metadata: Data, kinds: Set<GameFixKind>) throws -> [KnownGameFix] {
        struct Saved: Decodable { let programs: [Program]; let steamAppID: String? }
        guard metadata.count <= 2 << 20 else { return [] }
        let saved = try JSONDecoder().decode(Saved.self, from: metadata)
        guard saved.programs.count <= 256,
              let drive = try Directory(taking: dup(stateFD)).directory(["home", "prefix", "drive_c"]) else { return [] }
        // Match runner.py's launch context: only a complete ASCII decimal ID overrides local detection.
        let explicit = saved.steamAppID.flatMap { id in
            (1...12).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) } ? id : nil
        }
        var lookup = SteamLookup(remainingProbes: 512, remainingBytes: 8 << 20)
        // Each path can be walked again for the three markers and the library root.
        var remainingComponents = 1024
        var paths = Set<String>(), seen = Set<KnownGameFix>(), result = [KnownGameFix]()
        for program in saved.programs where !program.isCommand && program.runnerKey == nil {
            guard let (parts, exe) = try? executable(program.windowsPath),
                  parts.first?.lowercased() != "windows", paths.insert(program.windowsPath).inserted else { continue }
            remainingComponents -= parts.count + 1
            guard remainingComponents >= 0 else { return [] }
            guard let folder = try? drive.directory(parts), (try? folder.regular(exe)) != nil else { continue }
            do {
                let id = try explicit ?? lookup.steamID(in: parts, drive: drive)
                let fixes = DarwinFEXLaunchPolicy.knownFixes(executable: exe, steamAppID: id, kinds: kinds)
                result += fixes.filter { seen.insert($0).inserted }
            } catch { continue } // An unsafe marker is not permission to try another folder.
        }
        return result
    }

    private static let invalid = FineWineError("invalid FEX Unreal Engine request")
    private static let unsafe = FineWineError("unsafe FEX Unreal Engine path or file")

    /// Probe only bundled IDs with guest consumers. Cache one complete set per steamapps
    /// directory during a preview; a partial scan cannot establish an unambiguous match.
    private struct SteamLookup {
        var remainingProbes = Int.max
        var remainingBytes = Int.max
        var libraries = [[String]: [(id: String, folder: String)]]()

        mutating func steamID(in parts: [String], drive: Directory) throws -> String? {
            for depth in 0...min(2, parts.count) {
                if let parent = try drive.directory(Array(parts.dropLast(depth))),
                   let marker = try parent.read("steam_appid.txt", limit: 256),
                   let text = String(data: marker.data, encoding: .utf8), let id = SteamAppIDFinder.digits(text) { return id }
            }
            guard let common = parts.lastIndex(where: { $0.lowercased() == "common" }), common > 0,
                  parts[common - 1].lowercased() == "steamapps", common + 1 < parts.count else { return nil }
            let library = Array(parts.prefix(common))
            if libraries[library] == nil {
                guard let steam = try drive.directory(library) else { return nil }
                var entries = [(id: String, folder: String)]()
                for (id, fixes) in GameFixTable.bundled.games {
                    guard fixes.unrealEngine != nil || DarwinFEXLaunchPolicy.hasGuestFixes(id) else { continue }
                    guard remainingProbes > 0 else { throw unsafe }
                    remainingProbes -= 1
                    let limit = min(remainingBytes, 1 << 20)
                    guard let manifest = try steam.read("appmanifest_\(id).acf", limit: limit) else { continue }
                    remainingBytes -= manifest.data.count
                    if let text = String(data: manifest.data, encoding: .utf8),
                       let folder = SteamAppIDFinder.installDir(inManifest: text) { entries.append((id, folder)) }
                }
                libraries[library] = entries
            }
            let matches = libraries[library]?.filter { $0.folder.caseInsensitiveCompare(parts[common + 1]) == .orderedSame }
            return matches?.count == 1 ? matches?.first?.id : nil
        }
    }
}
