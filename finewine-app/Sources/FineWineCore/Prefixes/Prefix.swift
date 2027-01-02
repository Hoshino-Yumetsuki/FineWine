import Darwin
import Foundation

/// A Windows program installed in a prefix that FineWine can launch.
public struct Program: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// The executable as Windows sees it, e.g. `C:\Program Files\Game\Game.exe`.
    public var windowsPath: String = "" {
        didSet { if oldValue != windowsPath { unrealGamePath = nil } }
    }
    /// An explicitly selected packaged game, not another program to run.
    /// Never infer a project from the other EXEs in a launcher's folder.
    public var unrealGamePath: String?
    /// Extra command-line arguments, one per element.
    public var arguments: [String]
    /// Windows working directory; empty uses the executable's folder.
    public var workingDirectory: String
    /// Variables for this program only, on top of the prefix's.
    public var environment: [EnvironmentVariable]
    /// The generated shortcut app's path, if one exists.
    public var shortcutPath: String?
    /// A Windows file to take the icon from in place of the executable's own: what the
    /// installer's shortcut named, when it named one.
    public var iconPath: String?
    /// Run the program's OpenGL 1.x on Direct3D 9 with GLDirect (and DXVK): for 32-bit OpenGL
    /// games of the Quake III era. See `GLDirect`. Off by default.
    public var openGLThroughDirect3D9: Bool
    /// For a prefix on a runner runtime: the program's `key` from `runner programs`. When set,
    /// it is started with `--app-key`; else with `--path windowsPath` (runner contract §2A.2).
    public var runnerKey: String?
    /// A command entered by the user, not a game to hand back to Steam or an installed
    /// program to merge by executable. Its first argument can be a name on the Windows PATH.
    public var isCommand = false

    public init(id: UUID = UUID(), name: String, windowsPath: String, arguments: [String] = [],
                workingDirectory: String = "", environment: [EnvironmentVariable] = [],
                shortcutPath: String? = nil, iconPath: String? = nil, openGLThroughDirect3D9: Bool = false,
                runnerKey: String? = nil) {
        self.runnerKey = runnerKey
        self.iconPath = iconPath
        self.openGLThroughDirect3D9 = openGLThroughDirect3D9
        self.id = id
        self.name = name
        self.windowsPath = windowsPath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.shortcutPath = shortcutPath
    }

    // Decoded field by field so a program saved by an older FineWine still loads. Older versions
    // kept the null character some shortcuts end their strings with: it is dropped here, or the
    // next scan would not recognise the program and would add it again.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        windowsPath = try c.decode(String.self, forKey: .windowsPath)
        arguments = Self.upToNull(try c.decodeIfPresent([String].self, forKey: .arguments) ?? [])
        workingDirectory = (try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "").upToNull
        environment = try c.decodeIfPresent([EnvironmentVariable].self, forKey: .environment) ?? []
        shortcutPath = try c.decodeIfPresent(String.self, forKey: .shortcutPath)
        iconPath = try c.decodeIfPresent(String.self, forKey: .iconPath)?.upToNull
        openGLThroughDirect3D9 = try c.decodeIfPresent(Bool.self, forKey: .openGLThroughDirect3D9) ?? false
        runnerKey = try? c.decodeIfPresent(String.self, forKey: .runnerKey)
        isCommand = try c.decodeIfPresent(Bool.self, forKey: .isCommand) ?? false
        unrealGamePath = try? c.decodeIfPresent(String.self, forKey: .unrealGamePath)
    }

    /// Arguments split from a command line that had a null in it: those before the null.
    private static func upToNull(_ arguments: [String]) -> [String] {
        guard let last = arguments.firstIndex(where: { $0.unicodeScalars.contains("\0") }) else { return arguments }
        let rest = arguments[last].upToNull
        return Array(arguments[..<last]) + (rest.isEmpty ? [] : [rest])
    }
}

/// `finewine.json` inside a prefix folder: what FineWine knows about the prefix beyond what Wine
/// stores in it.
public struct PrefixMetadata: Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var runtimeID: String?
    /// The profile the prefix was made from or last switched to (`SettingsProfile.id`), if any.
    /// Its settings may have been changed since.
    public var profileID: String?
    public var createdAt: Date
    public var settings: PrefixSettings
    /// The settings as last written to the registry, used to remove overrides that were deleted.
    public var appliedSettings: PrefixSettings?
    /// The Mac appearance the styling was last written for, so it can be refreshed when the
    /// Mac switches between light and dark or its accent colour changes.
    public var appliedAppearance: MacAppearance?
    public var programs: [Program]
    /// The Steam app this prefix was made for, when the Mac Steam client started the game
    /// through FineWine's Steam tool. Each Steam game gets a prefix of its own.
    public var steamAppID: String?
    /// The user's tags on this prefix (`PrefixTag` ids, defined in the app's preferences).
    /// Unknown ids are kept, since the tag may belong to another Mac that uses the same drive,
    /// but not shown.
    public var tagIDs: [UUID] = []
    /// The user chose "Don't ask again" when FineWine offered to move this prefix from an older
    /// runtime to the newest one, at a program's start. Then it is never offered for this prefix.
    public var neverAskToUpgradeRuntime: Bool = false
    /// For a prefix on a runner runtime: the target (VM) its programs run in, an `id` from
    /// `runner targets` (runner contract §2A.2). Ignored for Wine runtimes.
    public var runnerTarget: String?

    public init(id: UUID = UUID(), name: String, runtimeID: String? = nil, profileID: String? = nil,
                createdAt: Date = Date(), settings: PrefixSettings = PrefixSettings(),
                appliedSettings: PrefixSettings? = nil, programs: [Program] = [], tagIDs: [UUID] = []) {
        self.id = id
        self.name = name
        self.runtimeID = runtimeID
        self.profileID = profileID
        self.createdAt = createdAt
        self.settings = settings
        self.appliedSettings = appliedSettings
        self.programs = programs
        self.tagIDs = tagIDs
    }

    // Decoded field by field so a file written by an older FineWine (no tags) still loads.
    // The keys that were required before stay required.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        runtimeID = try c.decodeIfPresent(String.self, forKey: .runtimeID)
        profileID = try c.decodeIfPresent(String.self, forKey: .profileID)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        settings = try c.decode(PrefixSettings.self, forKey: .settings)
        appliedSettings = try c.decodeIfPresent(PrefixSettings.self, forKey: .appliedSettings)
        appliedAppearance = try c.decodeIfPresent(MacAppearance.self, forKey: .appliedAppearance)
        programs = try c.decode([Program].self, forKey: .programs)
        steamAppID = try c.decodeIfPresent(String.self, forKey: .steamAppID)
        // A damaged value must not make the prefix disappear from the list: no tags then.
        tagIDs = ((try? c.decodeIfPresent([UUID].self, forKey: .tagIDs)) ?? nil)?.withoutRepeats() ?? []
        neverAskToUpgradeRuntime = ((try? c.decodeIfPresent(Bool.self, forKey: .neverAskToUpgradeRuntime)) ?? nil) ?? false
        runnerTarget = (try? c.decodeIfPresent(String.self, forKey: .runnerTarget)) ?? nil
    }
}

/// A prefix on disk: its metadata and folder. Only local Wine uses the folder as `WINEPREFIX`.
public struct Prefix: Equatable, Identifiable, Sendable {
    public var metadata: PrefixMetadata
    public var directory: URL
    /// Where it is kept: this Mac, or a drive (see `PrefixDriveStore`).
    public var place: PrefixPlace

    public var id: UUID { metadata.id }
    public var name: String { metadata.name }
    public var driveC: URL { directory.appendingPathComponent("drive_c", isDirectory: true) }

    /// FEX keeps Windows files in a private UUID tree. The original local owner
    /// is path-bound; a moved tree is bound by volume and directory identities.
    /// A missing runner or target does not turn the folder into a portable Wine prefix.
    public var isFEXMetadataPrefix: Bool { metadata.runtimeID == RuntimeStore.fexRunnerID }

    /// True once Wine has set the prefix up (wineboot has run). Wine writes `.update-timestamp`
    /// straight away; the registry files only appear when its server exits, so either counts.
    public var isInitialized: Bool {
        [".update-timestamp", "system.reg"].contains {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    public init(metadata: PrefixMetadata, directory: URL, place: PrefixPlace = .thisMac) {
        self.metadata = metadata
        self.directory = directory
        self.place = place
    }

    public func program(id: UUID) -> Program? { metadata.programs.first { $0.id == id } }
}

/// Creates, lists, saves and deletes prefixes.
public struct PrefixStore {
    public static let metadataName = "finewine.json"
    /// The free space a new prefix needs: about 750 MB for the prefix, and room to install.
    public static let minimumFreeBytes: Int64 = 1_500_000_000

    public let paths: FineWinePaths
    /// The drives prefixes can also be kept on.
    public let drives: PrefixDriveStore
    private let fm = FileManager.default
    // Test seam for an isolated runner HOME and a simulated capacity, never a prefix setting.
    var fexCreationVolume: DarwinFEXCreationVolume?
    var fexSnapshotStates: DarwinFEXShaderCaches?

    public init(paths: FineWinePaths, volumes: VolumeProviding = SystemVolumes()) {
        self.paths = paths
        self.drives = PrefixDriveStore(paths: paths, volumes: volumes)
    }

    /// Every place with a prefixes folder there right now: this Mac, and each known drive
    /// that is plugged in.
    func availableFolders() -> [(place: PrefixPlace, folder: URL)] {
        var out: [(PrefixPlace, URL)] = [(.thisMac, paths.prefixes)]
        for drive in drives.drives {
            if let folder = drives.prefixesFolder(for: .drive(drive.uuid)) { out.append((.drive(drive.uuid), folder)) }
        }
        for folder in drives.customFolders {
            if fm.fileExists(atPath: folder.path) {
                out.append((.customFolder(folder), folder))
            }
        }
        return out
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Every prefix on this Mac and on the drives plugged in, sorted by name. Folders without
    /// readable metadata are skipped.
    public func list() -> [Prefix] {
        availableFolders().flatMap { place, folder in
            // Hidden folders are a move, snapshot restore or copy under way (see `recoverInterruptedWork`).
            ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }.compactMap {
                load(directory: $0).map { var prefix = $0; prefix.place = place; return prefix }
            }
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Names taken: by the prefixes here, and by those on drives that are unplugged (a name
    /// used twice would be confusing once the drive is back).
    func takenNames(except id: UUID? = nil) -> [String] {
        let here = list().filter { $0.id != id }
        let hereIDs = Set(here.map(\.id))
        let away = drives.drives.flatMap(\.prefixes).filter { $0.id != id && !hereIDs.contains($0.id) }
        return here.map(\.name) + away.map(\.name)
    }

    /// Looks for drives with FineWine prefixes that aren't known yet, and records what is on
    /// each one plugged in. Call it when drives come and go.
    @discardableResult
    public func refreshDrives() -> [PrefixDrive] {
        let added = drives.discover()
        recoverInterruptedWork()
        var byDrive: [String: [Prefix]] = [:]
        for prefix in list() {
            if case .drive(let uuid) = prefix.place { byDrive[uuid, default: []].append(prefix) }
        }
        drives.record(byDrive)
        return added
    }

    public func prefix(id: UUID) -> Prefix? { list().first { $0.id == id } }

    public func load(directory: URL) -> Prefix? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.metadataName)),
              let metadata = try? Self.decoder.decode(PrefixMetadata.self, from: data) else { return nil }
        return Prefix(metadata: metadata, directory: directory)
    }

    // Read just the discriminator, even when unrelated settings are too new or damaged.
    func hasFEXMetadata(at directory: URL) -> Bool {
        struct Identity: Decodable { let runtimeID: String? }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.metadataName)),
              let identity = try? Self.decoder.decode(Identity.self, from: data) else { return false }
        return identity.runtimeID == RuntimeStore.fexRunnerID
    }

    /// Check both the caller's value and the current folder before any copy, move, swap or deletion.
    /// Services can also preflight this before stopping programs or removing shortcuts.
    public func requireDirectoryOperation(_ prefix: Prefix) throws {
        if prefix.isFEXMetadataPrefix || hasFEXMetadata(at: prefix.directory) {
            throw FineWineError(tr("runner.err_wine_only", prefix.name, RuntimeStore.fexRunnerID))
        }
    }

    /// Creates the prefix folder and its metadata. Wine itself fills the folder in when
    /// `wineboot` first runs against it.
    /// `place` is this Mac or a drive FineWine knows (`PrefixDriveStore.use`); a drive must be
    /// plugged in.
    public func create(name: String, runtimeID: String?, profile: SettingsProfile? = nil,
                       place: PrefixPlace = .thisMac) throws -> Prefix {
        let name = try Self.validatedName(name)
        let fex = runtimeID == RuntimeStore.fexRunnerID
        let destination = drives.prefixesFolder(for: place)
        // Only metadata goes to the selected folder. Check the actual Windows volume before
        // registering a custom folder or creating anything, even on the very first launch.
        if fex, let destination {
            let volume = fexCreationVolume ?? DarwinFEXCreationVolume()
            let free = try volume.freeBytes(metadataFolder: destination)
            try Self.requireSpace(free, on: "FEX " + tr("tools.c_drive_label"))
        }
        guard !takenNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw FineWineError(tr("error.prefix_exists", name))
        }
        if case .customFolder(let url) = place {
            try drives.addCustomFolder(url)
        }
        try paths.ensureDirectories()
        guard let folder = destination else {
            let driveName = { if case .drive(let uuid) = place { return drives.drive(uuid)?.name ?? "" }; return "" }()
            throw FineWineError(tr("location.err_not_connected", driveName))
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // A new prefix is about 750 MB before anything is installed in it. On a full drive Wine
        // fails part way with errors that never mention space, so say so first.
        if !fex, let volume = drives.volumes.volume(containing: folder), let free = volume.availableBytes {
            try Self.requireSpace(free, on: place == .thisMac ? tr("drive.this_mac") : volume.name)
        }
        let metadata = PrefixMetadata(name: name, runtimeID: runtimeID, profileID: profile?.id,
                                      createdAt: Self.now(), settings: profile?.settings ?? PrefixSettings())
        let directory = folder.appendingPathComponent(Self.folderName(for: name, id: metadata.id), isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let prefix = Prefix(metadata: metadata, directory: directory, place: place)
        try save(prefix)
        return prefix
    }

    private static func requireSpace(_ free: Int64, on volume: String) throws {
        guard free < minimumFreeBytes else { return }
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        throw FineWineError(tr("location.err_low_space", volume, format(free), format(minimumFreeBytes)))
    }

    public func save(_ prefix: Prefix) throws {
        try save(prefix, replacingFEX: nil)
    }

    /// A program picker can outlive changes to the listing. Compare the source
    /// metadata under the same lock as the write, never before acquiring it.
    func save(_ prefix: Prefix, replacingFEX expected: PrefixMetadata?) throws {
        let data = try Self.encoder.encode(prefix.metadata)
        let url = prefix.directory.appendingPathComponent(Self.metadataName)
        guard prefix.isFEXMetadataPrefix || hasFEXMetadata(at: prefix.directory) else {
            return try data.write(to: url, options: .atomic)
        }
        // The launch claim is not a metadata lock: a program can be running
        // when a tag changes. A restore, in contrast, must preserve the exact
        // metadata inode for rollback, including while a drive is disconnected.
        try fexSnapshotOperation {
            let entry = try DarwinFEXLocalDirectory(prefix.directory)
            guard flock(entry.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
            defer { _ = flock(entry.fd, LOCK_UN) }
            let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
            let disk = load(directory: prefix.directory)
            if let expected, disk?.metadata != expected { throw FineWineError(tr("error.destination_unavailable")) }
            let id = disk.flatMap { $0.isFEXMetadataPrefix ? $0.id : nil } ?? prefix.id
            let stateURL = try DarwinFEXPlacement.resolve(id: id, entry: prefix.directory, root: states.root).url
            let fd = open(stateURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            if fd >= 0 {
                defer { close(fd) }
                var info = stat()
                guard fstatat(fd, DarwinFEXRestoreTransaction.marker, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw FineWineError(tr("snapshot.fex_interrupted"))
                }
            } else if errno != ENOENT { throw DarwinFEXSnapshot.unsafe }
            try data.write(to: url, options: .atomic)
        }
    }

    /// Renames the prefix. The folder keeps its name, so paths baked into shortcuts stay valid.
    public func rename(_ prefix: Prefix, to newName: String) throws -> Prefix {
        let name = try Self.validatedName(newName)
        guard !takenNames(except: prefix.id).contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw FineWineError(tr("error.prefix_exists", name))
        }
        var renamed = prefix
        // A stale selection must not put an old UUID, runtime or target back during a name edit.
        if prefix.isFEXMetadataPrefix || hasFEXMetadata(at: prefix.directory) {
            guard let saved = load(directory: prefix.directory), saved.id == prefix.id, saved.isFEXMetadataPrefix else {
                throw FineWineError(tr("error.destination_unavailable"))
            }
            renamed.metadata = saved.metadata
        }
        renamed.metadata.name = name
        try save(renamed)
        return renamed
    }

    /// Copies a prefix, Windows files included, under a new name and id, on the same drive.
    /// Programs come along without their shortcuts, which still point at the original.
    public func duplicate(_ prefix: Prefix, as newName: String) throws -> Prefix {
        if prefix.isFEXMetadataPrefix {
            return try duplicateFEX(prefix, as: newName)
        }
        try requireDirectoryOperation(prefix)
        let name = try Self.validatedName(newName)
        guard !takenNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw FineWineError(tr("error.prefix_exists", name))
        }
        let copy = Self.copyIdentity(of: prefix, as: name)
        try fm.copyItem(at: prefix.directory, to: copy.directory)
        try save(copy)
        return copy
    }

    func duplicateFEX(_ prefix: Prefix, as newName: String, using copier: DarwinFEXDuplicate? = nil) throws -> Prefix {
        let name = try Self.validatedName(newName)
        let parent = prefix.directory.deletingLastPathComponent().standardizedFileURL.path
        guard FEXProgramDraft.supports(prefix.metadata), !prefix.directory.lastPathComponent.hasPrefix("."),
              availableFolders().contains(where: { $0.place == prefix.place && $0.folder.standardizedFileURL.path == parent })
        else { throw FineWineError(tr("runner.fex.health_conflict")) }
        guard !takenNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw FineWineError(tr("error.prefix_exists", name))
        }
        do {
            let operation = try copier ?? DarwinFEXDuplicate(states: DarwinFEXShaderCaches())
            return try operation.copy(prefix) { data in
                // Decode the actual bytes sealed by the owner check, not a possibly
                // stale selection or an old draft of the prefix settings.
                var saved = prefix
                saved.metadata = try Self.decoder.decode(PrefixMetadata.self, from: data)
                var copy = Self.copyIdentity(of: saved, as: name)
                copy.metadata.settings.keepFEXDownloadsInPrefix = true
                copy.metadata.appliedSettings?.keepFEXDownloadsInPrefix = true
                return (copy, try Self.encoder.encode(copy.metadata))
            }
        } catch DarwinFEXShaderCaches.Failure.busy {
            throw FineWineError(tr("runner.fex.busy"))
        } catch let error as FineWineError {
            throw error
        } catch let error as POSIXError {
            throw FineWineError(error.localizedDescription)
        } catch {
            throw FineWineError(tr("runner.fex.health_untrusted"))
        }
    }

    static func copyIdentity(of prefix: Prefix, as name: String) -> Prefix {
        var metadata = prefix.metadata
        metadata.id = UUID()
        metadata.name = name
        // A copy must not compete with the original for the game's shared Steam folders.
        metadata.steamAppID = nil
        metadata.createdAt = Self.now()
        metadata.programs = metadata.programs.map {
            var program = $0
            program.id = UUID()
            program.shortcutPath = nil
            return program
        }
        let directory = prefix.directory.deletingLastPathComponent().appendingPathComponent(
            Self.folderName(for: name, id: metadata.id), isDirectory: true)
        return Prefix(metadata: metadata, directory: directory, place: prefix.place)
    }

    /// Deletes the prefix folder for good. Refuses anything outside a Prefixes folder of
    /// FineWine's (this Mac's, or `FineWine/Prefixes` on a drive plugged in).
    public func delete(_ prefix: Prefix) throws {
        let path = prefix.directory.standardizedFileURL.path
        guard availableFolders().contains(where: { path.hasPrefix($0.folder.standardizedFileURL.path + "/") }) else {
            throw FineWineError(tr("error.prefix_outside", prefix.name))
        }
        try requireDirectoryOperation(prefix)
        try SteamAutoCloud.withRelocatedLinks(of: prefix, to: nil) {
            try fm.removeItem(at: prefix.directory)
        }
    }

    /// The current time to the whole second, which is what the metadata file stores; a prefix
    /// then compares equal to itself after being read back.
    static func now() -> Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    // MARK: Names

    static func validatedName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FineWineError(tr("error.prefix_no_name")) }
        guard name.count <= 80 else { throw FineWineError(tr("error.prefix_name_long", 80)) }
        return name
    }

    /// A readable, filesystem-safe folder name: the name reduced to letters, digits and dashes,
    /// plus the start of the id so two similar names never collide.
    static func folderName(for name: String, id: UUID) -> String {
        var slug = ""
        for scalar in name.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "prefix" }
        return String(slug.prefix(40)) + "-" + id.uuidString.prefix(8).lowercased()
    }
}
