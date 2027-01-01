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
        let steamAppID: String?
        let isCommand: Bool?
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
        let (parts, exe) = try executable(request.windowsPath)
        // A dup shares the runner's flock. A distinct open of an active state cannot
        // acquire it. Do not explicitly unlock it: the runner owns the claim until exit.
        let state = try Directory(taking: dup(stateFD))
        guard let owner = try state.regular("runner.owner"), owner.st_size > 0,
              flock(state.fd, LOCK_EX | LOCK_NB) == 0 else { throw unsafe }
        guard let drive = try state.directory(["home", "prefix", "drive_c"]),
              let folder = try drive.directory(parts), try folder.regular(exe) != nil else { return 0 }

        var lookup = SteamLookup()
        let id = try request.steamAppID ?? lookup.steamID(in: parts, drive: drive)
        // Reuse this locked lookup even for non-Unreal games. The ini opt-out
        // is independent of ordinary guest fixes; the prefix ID always wins.
        if request.steamAppID == nil, let id, DarwinFEXLaunchPolicy.hasGuestFixes(id) { detectedGame(id) }
        guard let edits = try request.unreal.ini.edits(steamAppID: id, performanceCores: performanceCores, detectProject: {
            try project(for: String(exe.dropLast(4)), in: folder, path: parts)
        }) else { return 0 }
        return try edit(edits, drive: drive)
    }

    private static func executable(_ path: String) throws -> ([String], String) {
        guard path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#), path.utf8.count <= 4096 else { throw invalid }
        var parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        guard parts.count <= 64, parts.allSatisfy(validName), let exe = parts.popLast(),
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
    private static let failed = FineWineError("cannot update FEX Unreal Engine settings")
    private static let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters)

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasSuffix(".") && !name.hasSuffix(" ") &&
            name.rangeOfCharacter(from: forbidden) == nil
    }

    /// Same packaged-program and launcher layouts as UnrealEngineProject, with fixed
    /// relative probes rather than FileManager traversal of the guest's directories.
    private static func project(for stem: String, in folder: Directory, path: [String]) throws -> String? {
        let layout = path.suffix(2).map { $0.lowercased() }
        if layout == ["binaries", "win64"] || layout == ["binaries", "wingdk"] {
            for suffix in UnrealEngineProject.suffixes where stem.lowercased().hasSuffix(suffix.lowercased()) {
                return String(stem.dropLast(suffix.count))
            }
        }
        guard validName(stem), let bin = try folder.directory([stem, "Binaries", "Win64"]) else { return nil }
        for suffix in UnrealEngineProject.suffixes {
            let file = stem + suffix + ".exe"
            if file.utf8.count <= 255, try bin.regular(file) != nil { return stem }
        }
        return nil
    }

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

    private static func edit(_ edits: LaunchPlanner.UnrealPolicy.Edits, drive: Directory) throws -> Int {
        guard validName(edits.project) else { throw invalid }
        let create = !edits.set.isEmpty
        guard let user = try drive.directory(["users", "user"]),
              let config = try user.directory(["AppData", "Local", edits.project, "Saved", "Config"], create: create) else { return 0 }
        let platforms = ["Windows", "WindowsNoEditor"]
        var folders = try platforms.compactMap { try config.directory([$0]) }
        if folders.isEmpty && create { folders = try platforms.compactMap { try config.directory([$0], create: true) } }

        // Preflight both UE4 and UE5 files before replacing either. Never treat a
        // damaged, binary or unreadable file as an empty file to overwrite.
        var pending: [(Directory, Snapshot?, Data)] = []
        for folder in folders {
            let old = try folder.read("Engine.ini", limit: TextFileContents.sizeLimit)
            let data = old?.data ?? Data()
            guard var contents = TextFileContents.decode(data), !contents.text.utf8.contains(0) else { throw unsafe }
            // TextFileContents normally adds a BOM to unmarked UTF-16LE. Keep the
            // game's original encoding, and refuse any other lossy round trip.
            let omitBOM = contents.encoding == .utf16LE && !data.starts(with: [0xff, 0xfe])
            func encode(_ file: TextFileContents) -> Data {
                let bytes = file.encoded()
                return omitBOM ? Data(bytes.dropFirst(2)) : bytes
            }
            guard encode(contents) == data else { throw unsafe }
            for item in edits.remove {
                contents.text = UnrealEngineConfig.removing(contents.text, name: item.name, ifValue: item.value)
            }
            if create { contents.text = UnrealEngineConfig.updated(contents.text, with: edits.set) }
            let updated = encode(contents)
            guard updated.count <= TextFileContents.sizeLimit else { throw failed }
            if updated != data { pending.append((folder, old, updated)) }
        }
        for (folder, old, data) in pending { try folder.replaceIni(data, replacing: old) }
        return pending.count
    }

    private struct Snapshot: Equatable {
        let inode: ino_t
        let data: Data
    }

    /// Each lookup is a single component relative to an open, owned directory.
    /// Hold the final descriptor from preflight through publication, including cleanup.
    private final class Directory {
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
                  info.st_nlink == 1, info.st_size >= 0, info.st_size <= limit else { throw unsafe }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard data.count == info.st_size else { throw unsafe }
            return Snapshot(inode: info.st_ino, data: data)
        }

        func replaceIni(_ data: Data, replacing old: Snapshot?) throws {
            let stage = ".finewine-ue-\(UUID().uuidString)"
            let file = openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw failed }
            defer { close(file); unlinkat(fd, stage, 0) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            var staged = stat()
            guard try read("Engine.ini", limit: TextFileContents.sizeLimit) == old,
                  fstat(file, &staged) == 0, try regular(stage)?.st_ino == staged.st_ino,
                  renameatx_np(fd, stage, fd, "Engine.ini", old == nil ? UInt32(RENAME_EXCL) : 0) == 0 else { throw failed }
        }
    }
}
