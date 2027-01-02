// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

private typealias Directory = DarwinFEXLocalDirectory
private var invalidBottle: FineWineError { FineWineError(tr("bottle.fex_invalid")) }

private struct BottleIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let seconds, nanos: Int

    init(_ fd: Int32) throws {
        var item = stat()
        guard fstat(fd, &item) == 0, item.st_uid == getuid(), item.st_mode & 0o022 == 0 else { throw invalidBottle }
        device = item.st_dev
        inode = item.st_ino
        seconds = item.st_ctimespec.tv_sec
        nanos = item.st_ctimespec.tv_nsec
    }
}

/// One pinned, local donor. All selected objects and settings are checked again
/// against a newly opened bottle before publishing either half of the prefix.
private struct BottleSource {
    let root, drive: Directory
    let device: dev_t

    init(_ bottle: CrossOverBottle) throws {
        guard bottle.is64Bit, ShaderPreparation.isLocalShaderPath(bottle.directory) else { throw invalidBottle }
        root = try Directory(bottle.directory)
        device = try root.device()
        drive = try root.directory("drive_c")
        guard try drive.device() == device, !DarwinFEXDrive.isInState(bottle.directory),
              try !root.exists(PrefixStore.metadataName), try !root.exists(DarwinFEXSnapshot.sentinel) else { throw invalidBottle }
        let headers = try CrossOverBottle.registryHeader(in: root).split(whereSeparator: \.isNewline)
        guard headers.first == "WINE REGISTRY Version 2", headers.filter({ $0.hasPrefix("#arch=") }) == ["#arch=win64"]
        else { throw invalidBottle }
    }

    static func parts(of url: URL, in bottle: CrossOverBottle) -> [String]? {
        guard url.query == nil, url.fragment == nil, ShaderPreparation.isLocalShaderPath(url),
              let base = try? Directory.path(bottle.driveC), let path = try? Directory.path(url),
              path.hasPrefix(base + "/") else { return nil }
        let parts = String(path.dropFirst(base.count + 1)).components(separatedBy: "/")
        guard (2...64).contains(parts.count), parts.allSatisfy({ !$0.hasPrefix(".") && validName($0) }),
              !parts.contains(where: { $0.lowercased() == "finewine-fex-darwin" }) else { return nil }
        return parts
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name.last != " " && name.last != "." &&
            name.rangeOfCharacter(from: forbidden) == nil
    }
    private static let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters).union(.newlines)

    func directory(_ parts: ArraySlice<String>) throws -> Directory {
        var folder = drive
        for name in parts {
            folder = try folder.directory(name)
            guard try folder.device() == device else { throw invalidBottle }
        }
        return folder
    }

    func executable(_ url: URL, parts: [String]) throws -> BottleIdentity {
        let parent = try directory(parts.dropLast())
        guard let name = parts.last else { throw invalidBottle }
        let fd = withExtendedLifetime(parent) {
            openat(parent.fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw invalidBottle }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_nlink == 1,
              OpenedFileInput(url, descriptor: fd)?.kind == .amd64 else { throw invalidBottle }
        return try BottleIdentity(fd)
    }

    func settings() throws -> BottleImportSettings {
        var registry = PrefixRegistrySnapshot()
        if let text = try BottleImportSettings.text("user.reg", in: root, limit: 16 << 20) {
            registry.readUser(WineRegistryReader(text: text), retina: { value in
                switch value.lowercased() {
                case "y", "yes": return true
                case "n", "no": return false
                default: return nil
                }
            })
        }
        return try BottleImportSettings(registry: registry, configuration: BottleImportSettings.configuration(in: root))
    }
}

/// An explicit x64 entry point plus the program folder shown for review. No
/// shortcuts, arguments, working directories or launch commands come from the donor.
public struct FEXBottleProgram: Sendable, Equatable {
    /// Bound both the review list and the number of source descriptors held during a copy.
    public static let selectionLimit = 64
    public let bottle: CrossOverBottle
    public let executable: URL
    public let folder: URL
    fileprivate let parts: [String]
    fileprivate let folderParts: [String]
    fileprivate let identity: BottleIdentity

    public init?(bottle: CrossOverBottle, executable: URL) {
        guard !executable.hasDirectoryPath, executable.pathExtension.lowercased() == "exe",
              let parts = BottleSource.parts(of: executable, in: bottle), let first = parts.first?.lowercased(),
              !["windows", "winnt", "users", "programdata", "documents and settings", "finewineinput", "$recycle.bin",
                "system volume information", "perflogs", "recovery", "temp", "dosdevices", "system32", "syswow64",
                "program files (arm)", "program files (arm64)"].contains(first) else { return nil }
        let boundary = ["program files", "program files (x86)", "games"].contains(first) ? 1 : 0
        guard parts.count > boundary + 1,
              !["common files", "windows nt", "internet explorer", "windows media player", "windows defender",
                "windowsapps", "microsoft shared"].contains(parts[boundary].lowercased()) else { return nil }
        // Share Game Files' title boundaries, never the whole library or vendor directory.
        let parents = parts.dropLast().map { $0.lowercased() }
        var index = parts.count - 2
        if let steam = parents.lastIndex(of: "steamapps") {
            guard steam + 2 < parents.count, parents[steam + 1] == "common" else { return nil }
            index = steam + 2
        } else {
            while index > boundary, GameFiles.binaryFolders.contains(parents[index]) { index -= 1 }
        }
        guard !["home", "drive_c", "common", "steamapps", "program files", "program files (x86)", "games"].contains(parents[index]),
              !GameFiles.installIgnoredFolders.contains(parents[index]),
              !parents.contains(where: { ["dosdevices", "windows", "system32", "syswow64", "finewineinput"].contains($0) }),
              FEXProgramDraft.guestPath("C:\\" + parts.joined(separator: "\\"), directory: false) != nil,
              let identity = try? BottleSource(bottle).executable(executable, parts: parts) else { return nil }
        self.bottle = bottle
        self.executable = executable
        self.parts = parts
        self.identity = identity
        folderParts = Array(parts[...index])
        folder = folderParts.reduce(bottle.driveC) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}

/// A separate, opt-in save/settings folder, never a profile, shell folder or
/// shared Downloads location. Remap only the known CrossOver user to the guest.
public struct FEXBottleDataFolder: Sendable, Equatable {
    public let bottle: CrossOverBottle
    public let folder: URL
    fileprivate let parts, destination: [String]
    fileprivate let identity: BottleIdentity

    public init?(bottle: CrossOverBottle, folder: URL) {
        guard let parts = BottleSource.parts(of: folder, in: bottle) else { return nil }
        let lower = parts.map { $0.lowercased() }
        guard lower.starts(with: ["users", "crossover"]),
              let root = GameFileRoot.allCases.first(where: {
                  $0 != .gameFolder && lower.dropFirst(2).starts(with: $0.relativePath.lowercased().components(separatedBy: "/"))
              }) else { return nil }
        let base = root.relativePath.components(separatedBy: "/") + (root == .documents ? ["My Games"] : [])
        guard parts.count > 2 + base.count, lower.dropFirst(2).starts(with: base.map { $0.lowercased() }) else { return nil }
        let tail = parts.dropFirst(2 + base.count)
        let excluded = root.ignoredFolders.union(["microsoft", "windows", "wine", "temp", "programs", "start menu",
                                                  "startup", "packages", "downloads", "home", "dosdevices"])
        guard !tail.contains(where: { excluded.contains($0.lowercased()) }),
              let directory = try? BottleSource(bottle).directory(parts[...]),
              let identity = try? BottleIdentity(directory.fd) else { return nil }
        self.bottle = bottle
        self.folder = folder
        self.parts = parts
        self.identity = identity
        destination = ["users", "user"] + base + tail
    }
}

/// Keep each reviewed tree at its own relative path. Two selected launchers can
/// share one tree, but a common ancestor of unrelated selections is never copied.
private struct BottleTree {
    let parts, destination: [String]
    var dataOnly: Bool { parts != destination }

    static func selected(_ programs: [FEXBottleProgram], dataFolders: [FEXBottleDataFolder]) throws -> [Self] {
        guard let bottle = programs.first?.bottle, programs.count + dataFolders.count <= FEXBottleProgram.selectionLimit,
              Set(programs.map { $0.executable.path.lowercased() }).count == programs.count,
              programs.allSatisfy({ $0.bottle == bottle }), dataFolders.allSatisfy({ $0.bottle == bottle })
        else { throw invalidBottle }
        let choices = programs.map { Self(parts: $0.folderParts, destination: $0.folderParts) }
            + dataFolders.map { Self(parts: $0.parts, destination: $0.destination) }
        var roots = [Self]()
        for choice in choices.sorted(by: { $0.destination.count < $1.destination.count }) {
            if let root = roots.first(where: { choice.destination.starts(with: $0.destination, by: {
                $0.caseInsensitiveCompare($1) == .orderedSame
            }) }) {
                guard choice.parts.starts(with: root.parts) else { throw invalidBottle }
            } else {
                roots.append(choice)
            }
        }
        return roots
    }

    // Wine snapshots may contain system mappings, scripts or group-writable files.
    // A donor program is not a snapshot. Check every component before staging it.
    private static let commands: Set<String> = [
        "reg", "lnk", "url", "webloc", "desktop", "pif", "scf", "inf", "bat", "cmd", "com", "scr", "hta",
        "ps1", "psm1", "psd1", "vbs", "vbe", "wsf", "wsh", "js", "jse", "sh", "bash", "zsh", "command",
        "py", "pl", "rb", "lua", "fish", "jar", "msi", "msp", "applescript", "scpt", "workflow", "app", "alias"
    ]
    private static let dataExtensions = GameFiles.settingsExtensions.union([
        "sav", "save", "saves", "dat", "bin", "bak", "profile", "log", "db", "sqlite", "sqlite3", "png", "jpg", "jpeg", "bmp"
    ])
    private static let reserved: Set<String> = ["dosdevices", "drive_c", "cxbottle.conf", "steamapps", "desktop.ini",
        "runner.owner", ".finewine-ready", PrefixStore.metadataName, DarwinFEXSnapshot.sentinel]

    /// Audit the private copy on its own descriptors as well as the donor. A
    /// clone can carry Unix execute bits; Windows PE files don't need them.
    private func secureFile(_ name: String, in folder: Directory, info: stat) throws {
        let fd = openat(folder.fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw invalidBottle }
        defer { close(fd) }
        var opened = stat(), header: UInt16 = 0
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_nlink == 1, opened.st_size == info.st_size,
              pread(fd, &header, 2, 0) == min(2, info.st_size),
              header != 0x2123, // #! even with a missing or misleading extension
              !dataOnly || header != 0x5a4d, // no PE files disguised as saves
              fchmod(fd, 0o600) == 0 else { throw invalidBottle }
    }

    func audit(in parent: Directory, device: dev_t, progress: CopyProgress, staged: Bool) throws -> Int64 {
        var bytes: Int64 = 0
        func visit(_ folder: Directory, depth: Int) throws {
            guard depth <= 64, try folder.device() == device else { throw invalidBottle }
            let copy = fcntl(folder.fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw invalidBottle }
            guard let stream = fdopendir(copy) else { close(copy); throw invalidBottle }
            defer { closedir(stream) }
            var seen = Set<String>()
            while true {
                try progress.checkFEXCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw invalidBottle }
                    return
                }
                let length = Int(entry.pointee.d_namlen)
                guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) })
                else { throw invalidBottle }
                if name == "." || name == ".." { continue }
                let lower = name.lowercased(), ext = (lower as NSString).pathExtension
                var info = stat()
                guard BottleSource.validName(name), seen.insert(lower).inserted,
                      !Self.commands.contains(ext), !Self.reserved.contains(lower),
                      fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == device, info.st_uid == getuid(), info.st_mode & 0o7022 == 0 else { throw invalidBottle }
                if info.st_mode & S_IFMT == S_IFDIR {
                    try visit(folder.directory(name), depth: depth + 1)
                } else {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                          !dataOnly || Self.dataExtensions.contains(ext),
                          info.st_size >= 0, info.st_size <= Int64.max - bytes else { throw invalidBottle }
                    if staged { try secureFile(name, in: folder, info: info) }
                    bytes += info.st_size
                }
            }
        }
        guard let leaf = parts.last else { throw invalidBottle }
        try visit(parent.directory(leaf), depth: parts.count)
        return bytes
    }
}

private extension BottleSource {
    func verify(_ programs: [FEXBottleProgram], dataFolders: [FEXBottleDataFolder]) throws {
        for program in programs {
            guard try executable(program.executable, parts: program.parts) == program.identity else { throw invalidBottle }
        }
        for data in dataFolders {
            let folder = try directory(data.parts[...])
            guard try BottleIdentity(folder.fd) == data.identity else { throw invalidBottle }
        }
    }
}

extension PrefixService {
    public func importFEXBottleProgram(_ program: FEXBottleProgram, name: String, runtime: WineRuntime,
                                       progress: CopyProgress = CopyProgress(),
                                       stage: (@Sendable (String) -> Void)? = nil) throws -> Prefix {
        try importFEXBottlePrograms([program], name: name, runtime: runtime, progress: progress, stage: stage)
    }

    public func importFEXBottlePrograms(_ programs: [FEXBottleProgram], dataFolders: [FEXBottleDataFolder] = [],
                                        name: String, runtime: WineRuntime, progress: CopyProgress = CopyProgress(),
                                        stage: (@Sendable (String) -> Void)? = nil) throws -> Prefix {
        guard let bottle = programs.first?.bottle else { throw invalidBottle }
        func checkTarget() throws -> BottleImportSettings.Support {
            let unavailable = FineWineError(tr("error.destination_unavailable"))
            guard runtime.id == RuntimeStore.fexRunnerID, runtime.isRunner, runtimes.runtime(id: runtime.id) == runtime,
                  let client = runtime.runnerClient else { throw unavailable }
            // Even a registered runtime must not point into the selected bottle.
            let runner = try Directory.path(client.executable.resolvingSymlinksInPath()).lowercased()
            let donor = try Directory.path(bottle.directory).lowercased() + "/"
            guard !runner.hasPrefix(donor), runtime.isUsable,
                  let support = try BottleImportSettings.Support(fex: client.hello()) else { throw unavailable }
            let targets = try runnerTargets(for: runtime)
            guard targets.hasSingleFEXTarget else { throw FineWineError(tr("runner.fex.targets_err")) }
            guard findProcesses(bottle.directory).isEmpty else { throw FineWineError(tr("bottle.err_running", bottle.name)) }
            return support
        }
        try progress.checkFEXCancellation()
        let support = try checkTarget()
        return try prefixes.importFEXBottlePrograms(programs, dataFolders: dataFolders, name: name, support: support,
                                                 progress: progress, stage: stage) {
            // Never publish settings negotiated with a different (possibly cached) runner.
            guard try checkTarget() == support else { throw FineWineError(tr("error.destination_unavailable")) }
        }
    }
}

extension PrefixStore {
    /// Publish one private UUID and then one desktop listing, as in Restore as New.
    /// The runner owns first boot. Never seed a system hive, dosdevices or ready marker.
    func importFEXBottlePrograms(_ programs: [FEXBottleProgram], dataFolders: [FEXBottleDataFolder] = [],
                                 name: String, support: BottleImportSettings.Support, progress: CopyProgress,
                                 stage: (@Sendable (String) -> Void)? = nil, verify: () throws -> Void) throws -> Prefix {
        let name = try Self.validatedName(name)
        let folders = try BottleTree.selected(programs, dataFolders: dataFolders)
        let bottle = programs[0].bottle
        func checkName() throws {
            guard !takenNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw FineWineError(tr("error.prefix_exists", name))
            }
        }
        try checkName()
        return try longOperation {
            do {
                try progress.checkFEXCancellation()
                let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
                let volume = fexCreationVolume ?? DarwinFEXCreationVolume()
                let sourcePath = try Directory.path(bottle.directory).lowercased() + "/"
                for location in [paths.prefixes, states.root] {
                    let destination = try Directory.path(location).lowercased() + "/"
                    guard !destination.hasPrefix(sourcePath), !sourcePath.hasPrefix(destination) else { throw invalidBottle }
                }
                stage?(tr("bottle.stage_measuring"))
                let donor = try BottleSource(bottle)
                try donor.verify(programs, dataFolders: dataFolders)
                let preferences = try donor.settings()
                let tree = DarwinFEXTreeCopy(progress: progress)
                var bytes: Int64 = 0
                let sources = try folders.map { folder in
                    let parent = try donor.directory(folder.parts.dropLast())
                    guard let leaf = folder.parts.last else { throw invalidBottle }
                    let before = try tree.fingerprint(leaf, from: parent, contents: false)
                    let size = try folder.audit(in: parent, device: donor.device, progress: progress, staged: false)
                    guard size <= Int64.max - bytes else { throw invalidBottle }
                    bytes += size
                    return (folder: folder, parent: parent, leaf: leaf, before: before, size: size)
                }
                let free = try volume.freeBytes(metadataFolder: paths.prefixes)
                guard free >= Self.minimumFreeBytes, free - Self.minimumFreeBytes >= bytes else {
                    let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                    throw FineWineError(tr("bottle.err_space", bottle.name, format(bytes),
                                           format(max(0, free - Self.minimumFreeBytes))))
                }
                var metadata = PrefixMetadata(name: name, runtimeID: RuntimeStore.fexRunnerID, createdAt: Self.now())
                metadata.runnerTarget = RuntimeStore.fexTarget
                metadata.settings.keepFEXDownloadsInPrefix = true
                if let version = preferences.version { metadata.settings.windowsVersion = version }
                preferences.applyPreferences(to: &metadata.settings, support: support)
                let uuid = metadata.id.uuidString.lowercased(), final = Self.folderName(for: name, id: metadata.id)
                let directory = paths.prefixes.appendingPathComponent(final, isDirectory: true)
                let root = try Directory.ensure(states.root), listing = try Directory.ensure(paths.prefixes)
                _ = try root.device(requirePrivate: true)
                _ = try listing.device()
                guard try !root.exists(uuid), try !listing.exists(final) else { throw invalidBottle }
                var guest = try DarwinFEXDuplicate.Stage(in: root, id: uuid)
                defer { guest.discard() }
                var entry = try DarwinFEXDuplicate.Stage(in: listing, id: uuid)
                defer { entry.discard() }
                guard flock(guest.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw FineWineError(tr("runner.fex.busy")) }
                try guest.folder.create("runner.owner", data: Data(try Directory.path(directory).utf8))
                try DarwinFEXSnapshotWork.record(.newPrefix, token: metadata.id, entry: entry, guest: guest)
                var driveC = guest.folder
                for part in ["home", "prefix", "drive_c"] { driveC = try driveC.directory(part, create: true) }
                stage?(tr("bottle.stage_copying"))
                progress.beginStage(bytes)
                for source in sources {
                    var target = driveC
                    for part in source.folder.destination.dropLast() { target = try target.directory(part, create: true) }
                    let leaf = source.leaf
                    try tree.copyTree(leaf, from: source.parent, to: target)
                    guard try source.folder.audit(in: target, device: driveC.device(), progress: progress, staged: true) == source.size
                    else { throw invalidBottle }
                }
                let staged = states.root.appendingPathComponent(guest.name, isDirectory: true)
                let drive = try DarwinFEXDrive.openLocked(stateFD: guest.folder.fd, url: staged).drive
                for program in programs {
                    var draft = FEXProgramDraft()
                    draft.executable = try drive.executable(program.parts)
                    metadata.programs.append(try draft.program(in: metadata).get())
                }
                try entry.folder.create(Self.metadataName, data: Self.encoder.encode(metadata))
                try verify()
                try checkName()
                let current = try BottleSource(bottle)
                try current.verify(programs, dataFolders: dataFolders)
                guard try DarwinFEXDuplicate.same(donor.root, current.root), try DarwinFEXDuplicate.same(donor.drive, current.drive),
                      try current.settings() == preferences, progress.copiedBytes == bytes,
                      try DarwinFEXDuplicate.same(root, Directory(states.root)),
                      try DarwinFEXDuplicate.same(listing, Directory(paths.prefixes)) else { throw invalidBottle }
                for source in sources {
                    let parent = try current.directory(source.folder.parts.dropLast())
                    guard try DarwinFEXDuplicate.same(source.parent, parent),
                          try tree.fingerprint(source.leaf, from: parent, contents: false) == source.before else { throw invalidBottle }
                }
                try progress.checkFEXCancellation()
                try guest.publish(as: uuid)
                try entry.publish(as: final)
                guest.committed = true
                entry.committed = true
                DarwinFEXSnapshotWork.clear(entry.folder)
                DarwinFEXSnapshotWork.clear(guest.folder)
                return Prefix(metadata: metadata, directory: directory)
            } catch let error as FineWineError { throw error }
            catch let error as POSIXError { throw FineWineError(error.localizedDescription) }
            catch { throw invalidBottle }
        }
    }
}
