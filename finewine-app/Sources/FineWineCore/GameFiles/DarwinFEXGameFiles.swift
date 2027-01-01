// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// All I/O belongs off the main thread. URLs are for display or immediate Finder
/// handoff only. The editor must use open/save/restore, never read or write a URL.
public struct DarwinFEXGameFiles: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case busy, unavailable, changed, tooLarge, cancelled, budgetExceeded
    }

    /// A history entry is committed only when the swap puts the named inode
    /// there. A duplicate must verify this on the source *before* rebinding it.
    struct BackupName {
        let stamp: Int64
        let inode: ino_t
        let id: UUID

        init(inode: ino_t) {
            self.inode = inode
            stamp = Int64(Date().timeIntervalSince1970 * 1_000_000)
            id = UUID()
        }

        init?(_ name: String) {
            let fields = name.split(separator: "-", maxSplits: 2)
            guard fields.count == 3, let stamp = Int64(fields[0]), stamp > 0, let inode = ino_t(fields[1]),
                  fields[2].hasSuffix(".bak"), let id = UUID(uuidString: String(fields[2].dropLast(4))) else { return nil }
            self.stamp = stamp
            self.inode = inode
            self.id = id
            guard name == filename(for: inode) else { return nil }
        }

        func filename(for inode: ino_t) -> String { "\(stamp)-\(inode)-\(id.uuidString).bak" }
    }

    public struct Snapshot: Sendable {
        public let file: GameFile
        public let data: Data
        public let modified: Date
        public let backups: [GameFileBackups.Backup]
        fileprivate let versions: [String: Identity]
    }

    public static func scan(_ root: GameFileRoot, in prefix: Prefix,
                            isCancelled: @Sendable () -> Bool = { false }) throws -> [GameFileGroup] {
        try Self().scan(root, in: prefix, isCancelled: isCancelled)
    }

    /// Existing roots only. There is no directory creation or Mac Documents fallback.
    public static func roots(for root: GameFileRoot, in prefix: Prefix) -> [URL] {
        Self().roots(for: root, in: prefix)
    }

    public static func finderURL(for url: URL, in prefix: Prefix) -> URL? {
        Self().finderURL(for: url, in: prefix)
    }

    public static func open(_ file: GameFile, in prefix: Prefix) throws -> Snapshot {
        try Self().open(file, in: prefix)
    }

    @discardableResult
    public static func save(_ data: Data, replacing snapshot: Snapshot, in prefix: Prefix) throws -> Snapshot {
        try Self().save(data, replacing: snapshot, in: prefix)
    }

    @discardableResult
    public static func restore(_ backup: GameFileBackups.Backup, replacing snapshot: Snapshot, in prefix: Prefix) throws -> Snapshot {
        try Self().restore(backup, replacing: snapshot, in: prefix)
    }

    private typealias Directory = DarwinFEXLocalDirectory
    private typealias Backup = GameFileBackups.Backup
    private let caches: DarwinFEXShaderCaches?

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment) {
        caches = try? DarwinFEXShaderCaches(environment: environment, home: home, isolated: isolated)
    }

    // Include the parent and the change time: a replacement can have identical
    // bytes and mtime, and moving the directory must invalidate a pending edit.
    struct Identity: Hashable, Sendable {
        let device: dev_t
        let parent, inode: ino_t
        let seconds: Int
        let nanos: Int

        init(_ info: stat, parent: ino_t) {
            device = info.st_dev
            self.parent = parent
            inode = info.st_ino
            seconds = Int(info.st_ctimespec.tv_sec)
            nanos = Int(info.st_ctimespec.tv_nsec)
        }
    }

    private func access<T>(_ prefix: Prefix, _ body: (Session, () throws -> Void) throws -> T) throws -> T {
        guard FEXProgramDraft.supports(prefix.metadata), let caches else { throw Failure.unavailable }
        do {
            let result = try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
                fd, url, metadata, verify -> T in
                let (state, drive) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
                let session = Session(drive: drive, state: state, stateURL: url, prefix: prefix, metadata: metadata)
                try session.checkDrive()
                // Forward the pre-commit check only for the duration of this lock.
                let value = try withoutActuallyEscaping(verify) { try body(session, $0) }
                try session.checkDrive()
                try verify()
                return value
            }
            guard let result else { throw Failure.unavailable }
            return result
        } catch let failure as Failure { throw failure }
        catch DarwinFEXShaderCaches.Failure.busy { throw Failure.busy }
        catch { throw Failure.unavailable }
    }

    func roots(for root: GameFileRoot, in prefix: Prefix) -> [URL] {
        (try? access(prefix) { session, _ in try session.locations(root).map { session.url($0.parts, folder: true) } }) ?? []
    }

    func finderURL(for url: URL, in prefix: Prefix) -> URL? {
        try? access(prefix) { session, _ in
            let item = try session.resolve(url)
            return session.url(item.parts, folder: item.isDirectory)
        }
    }

    func scan(_ root: GameFileRoot, in prefix: Prefix, limit: Int = 4000,
              isCancelled: @Sendable () -> Bool = { false }) throws -> [GameFileGroup] {
        guard !isCancelled() else { throw Failure.cancelled }
        let groups = try access(prefix) { session, _ in
            var scan = Scan(session: session, remaining: min(limit, root == .gameFolder ? 400 : 4000))
            try scan.collect(root, isCancelled: isCancelled)
            return Array(scan.groups.values)
        }
        guard !isCancelled() else { throw Failure.cancelled }
        return groups.map { group in
            var group = group
            group.files.sort { ($0.isSettingsFile ? 0 : 1, $0.name.lowercased()) < ($1.isSettingsFile ? 0 : 1, $1.name.lowercased()) }
            return group
        }.sorted { a, b in
            if a.name.isEmpty != b.name.isEmpty { return !a.name.isEmpty }
            return (a.lastModified ?? .distantPast, b.name) > (b.lastModified ?? .distantPast, a.name)
        }
    }

    func hasSettingsFiles(for prefix: Prefix) -> Bool {
        (try? access(prefix) { session, _ in
            var scan = Scan(session: session, remaining: 1, settingsOnly: true)
            for root in GameFileRoot.allCases {
                try scan.collect(root, isCancelled: { false })
                if !scan.groups.isEmpty { return true }
            }
            return false
        }) ?? false
    }

    func open(_ file: GameFile, in prefix: Prefix) throws -> Snapshot {
        try access(prefix) { session, _ in
            let item = try session.resolve(file.url)
            guard item.identity == file.fexIdentity else { throw Failure.changed }
            return try session.snapshot(item, name: file.name)
        }
    }

    func save(_ data: Data, replacing snapshot: Snapshot, in prefix: Prefix) throws -> Snapshot {
        try access(prefix) { session, verify in
            try session.replace(snapshot, with: data, verify: verify)
        }
    }

    func restore(_ backup: GameFileBackups.Backup, replacing snapshot: Snapshot, in prefix: Prefix) throws -> Snapshot {
        try access(prefix) { session, verify in
            guard snapshot.backups.contains(backup), let version = snapshot.versions[backup.id] else { throw Failure.changed }
            let item = try session.resolve(snapshot.file.url)
            guard item.identity == snapshot.file.fexIdentity,
                  let folder = try session.backupFolder(item.parts, create: false) else { throw Failure.changed }
            // The URL from the menu is never opened. Resolve only a name from this
            // file's own history and check its captured version before reading.
            let saved = try session.entry(backup.url.lastPathComponent, in: folder)
            guard saved.identity == version else { throw Failure.changed }
            return try session.replace(snapshot, with: session.read(saved), verify: verify)
        }
    }

    private static let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters).union(.newlines)
    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") && !name.hasSuffix(".") && !name.hasSuffix(" ") &&
            name.rangeOfCharacter(from: forbidden) == nil
    }

    private struct Location {
        let root: GameFileRoot
        let parts: [String]

        // Both discovery and re-opening a URL must apply exactly the same filters.
        func accepts(_ relative: [String], _ info: stat) -> Bool {
            let folder = info.st_mode & S_IFMT == S_IFDIR
            guard let name = relative.last else { return folder }
            let directories = relative.prefix(relative.count - (folder ? 0 : 1))
            if root == .gameFolder {
                guard !directories.contains(where: { GameFiles.installIgnoredFolders.contains($0.lowercased()) }) else { return false }
                return folder || (info.st_size <= GameFiles.installSizeLimit && !GameFiles.isEngineDataFile(name) &&
                    GameFiles.installSettingsExtensions.contains((name as NSString).pathExtension.lowercased()))
            }
            return directories.first.map { !root.ignoredFolders.contains($0.lowercased()) } ?? true
        }
    }

    private struct Entry {
        let parent: Directory
        let parts: [String]
        let info: stat
        let identity: Identity
        var editLimit = TextFileContents.sizeLimit
        var isDirectory: Bool { info.st_mode & S_IFMT == S_IFDIR }
        var modified: Date {
            Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }
    }

    private struct Session {
        let drive: DarwinFEXDrive.LockedDrive
        let state: Directory
        let stateURL: URL
        let prefix: Prefix
        let metadata: Data
        var driveURL: URL { stateURL.appendingPathComponent("home/prefix/drive_c", isDirectory: true) }

        func url(_ parts: [String], folder: Bool) -> URL {
            driveURL.appendingPathComponent(parts.joined(separator: "/"), isDirectory: folder)
        }

        func inode(_ fd: Int32) throws -> ino_t {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == drive.device, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o022 == 0, info.st_nlink > 0 else { throw Failure.unavailable }
            return info.st_ino
        }

        func inode(_ folder: Directory) throws -> ino_t {
            try withExtendedLifetime(folder) { try inode(folder.fd) }
        }

        func checkDrive() throws {
            guard try inode(Directory(stateURL)) == inode(state) else { throw Failure.changed }
            let home = try state.directory("home")
            _ = try inode(home)
            let wine = try home.directory("prefix")
            _ = try inode(wine)
            guard try inode(wine.directory("drive_c")) == inode(drive.directory([])) else { throw Failure.changed }
            // wine-session.sh only touches .finewine-ready after bootstrap. An
            // interrupted INF pass can leave a populated drive and an early stamp.
            for name in [".finewine-ready", ".update-timestamp", "system.reg"] {
                var info = stat()
                guard fstatat(wine.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == drive.device,
                      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                      info.st_mode & 0o022 == 0, name == ".finewine-ready" || info.st_size > 0 else { throw Failure.unavailable }
            }
            let system = try directory(["windows", "system32"])
            guard try !entry("kernel32.dll", in: system).isDirectory else { throw Failure.unavailable }
        }

        func entry(_ name: String, in parent: Directory, path: [String] = []) throws -> Entry {
            var info = stat()
            guard valid(name), fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == drive.device, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                  info.st_mode & 0o400 != 0, info.st_size >= 0 else { throw Failure.unavailable }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFREG where info.st_nlink == 1 && info.st_mode & 0o6000 == 0: break
            default: throw Failure.unavailable
            }
            return Entry(parent: parent, parts: path + [name], info: info, identity: Identity(info, parent: try inode(parent)))
        }

        func directory(_ parts: [String]) throws -> Directory {
            var folder = try drive.directory([])
            for name in parts {
                let child = try entry(name, in: folder)
                guard child.isDirectory else { throw Failure.unavailable }
                folder = try folder.directory(name)
                guard try inode(folder) == child.info.st_ino else { throw Failure.changed }
            }
            return folder
        }

        private struct Saved: Decodable { let programs: [Program] }

        func locations(_ root: GameFileRoot, matching candidate: [String]? = nil,
                       check: () throws -> Void = {}) throws -> [Location] {
            if root != .gameFolder {
                let parts = ["users", "user"] + root.relativePath.components(separatedBy: "/")
                guard (try? directory(parts)) != nil else { return [] }
                return [Location(root: root, parts: parts)]
            }
            let saved = try JSONDecoder().decode(Saved.self, from: metadata)
            guard saved.programs.count <= 256, prefix.metadata.programs.count <= 256 else { throw Failure.budgetExceeded }
            var result: [Location] = [], seen = Set<ino_t>()
            for program in saved.programs where !program.isCommand && program.runnerKey == nil {
                try check()
                let path = program.windowsPath
                guard path.utf8.count <= 4096, path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#), !path.contains("%"),
                      prefix.metadata.programs.contains(where: { $0.id == program.id && $0.windowsPath == path && !$0.isCommand && $0.runnerKey == nil })
                else { continue }
                let exe = String(path.dropFirst(3)).components(separatedBy: "\\")
                guard (2...64).contains(exe.count), exe.allSatisfy(valid), let leaf = exe.last,
                      leaf.lowercased().hasSuffix(".exe") else { continue }
                var parts = Array(exe.dropLast())
                let lower = parts.map { $0.lowercased() }
                guard !["windows", "finewineinput", "programdata", "system32", "syswow64"].contains(lower[0]),
                      lower[0] != "users" || (lower.count >= 6 && lower.prefix(5).elementsEqual(["users", "user", "appdata", "local", "programs"])),
                      !lower.contains(where: GameFiles.installIgnoredFolders.contains) else { continue }
                // No guesses based on titles, working directories or host paths. A
                // Steam common/<game> boundary is explicit; otherwise use the EXE parent.
                if let i = lower.lastIndex(of: "steamapps") {
                    guard i + 2 < parts.count, lower[i + 1] == "common" else { continue }
                    parts = Array(parts.prefix(i + 3))
                }
                if let candidate, !candidate.starts(with: parts) { continue }
                guard let name = parts.last?.lowercased(),
                      !["program files", "program files (x86)", "games", "common", "steamapps", "users", "drive_c"].contains(name),
                      let parent = try? directory(Array(exe.dropLast())), let file = try? entry(leaf, in: parent), !file.isDirectory,
                      (try? drive.executable(exe)) != nil, let folder = try? directory(parts),
                      (try? folder.exists("steamapps")) == false, let id = try? inode(folder), seen.insert(id).inserted else { continue }
                result.append(Location(root: root, parts: parts))
            }
            return result
        }

        func resolve(_ candidate: URL) throws -> Entry {
            guard candidate.isFileURL, candidate.baseURL == nil, candidate.query == nil, candidate.fragment == nil,
                  candidate.pathComponents.starts(with: driveURL.pathComponents) else { throw Failure.unavailable }
            let parts = Array(candidate.pathComponents.dropFirst(driveURL.pathComponents.count))
            guard !parts.isEmpty, parts.count <= 64, parts.allSatisfy(valid), let leaf = parts.last,
                  url(parts, folder: candidate.hasDirectoryPath).absoluteString == candidate.absoluteString else { throw Failure.unavailable }
            // Reject everything outside explicit locations before probing the candidate.
            for root in GameFileRoot.allCases {
                if root != .gameFolder && !parts.starts(with: ["users", "user"] + root.relativePath.components(separatedBy: "/")) { continue }
                for location in try locations(root, matching: parts) where parts.starts(with: location.parts) {
                    let tail = Array(parts.dropFirst(location.parts.count))
                    let parent = try directory(Array(parts.dropLast()))
                    var item = try entry(leaf, in: parent, path: Array(parts.dropLast()))
                    guard item.isDirectory == candidate.hasDirectoryPath, location.accepts(tail, item.info) else { continue }
                    if root == .gameFolder { item.editLimit = GameFiles.installSizeLimit }
                    return item
                }
            }
            throw Failure.unavailable
        }

        func read(_ item: Entry) throws -> Data {
            guard !item.isDirectory, let name = item.parts.last else { throw Failure.unavailable }
            guard item.info.st_size <= TextFileContents.sizeLimit else { throw Failure.tooLarge }
            let fd = withExtendedLifetime(item.parent) {
                openat(item.parent.fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            }
            guard fd >= 0 else { throw Failure.unavailable }
            defer { close(fd) }
            func unchanged() -> Bool {
                var now = stat()
                return fstat(fd, &now) == 0 && now.st_mode == item.info.st_mode && now.st_uid == getuid() &&
                    now.st_nlink == 1 && now.st_size == item.info.st_size && Identity(now, parent: item.identity.parent) == item.identity
            }
            guard unchanged() else { throw Failure.changed }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data = try handle.read(upToCount: Int(item.info.st_size) + 1) ?? Data()
            guard unchanged(), data.count == item.info.st_size else { throw Failure.changed }
            return data
        }

        // Keep history outside the guest and metadata trees. No user-supplied
        // absolute path, even a path in a Backup, reaches any filesystem call.
        func backupFolder(_ parts: [String], create: Bool) throws -> Directory? {
            var folder = state
            for name in [GameFileBackups.folderName] + parts {
                if !create, try !folder.exists(name) { return nil }
                if create && mkdirat(folder.fd, name, 0o700) != 0 && errno != EEXIST { throw Failure.unavailable }
                var info = stat()
                guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == drive.device,
                      info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
                folder = try folder.directory(name)
                guard try inode(folder) == info.st_ino else { throw Failure.changed }
            }
            return folder
        }

        private func history(_ parts: [String], reservingSlot: Bool = false) throws -> [(Backup, Identity)] {
            guard let folder = try backupFolder(parts, create: false) else { return [] }
            let base = stateURL.appendingPathComponent(GameFileBackups.folderName, isDirectory: true)
                .appendingPathComponent(parts.joined(separator: "/"), isDirectory: true)
            var result: [(Backup, Identity)] = [], visited = 0
            try enumerate(folder) { name in
                visited += 1
                guard visited <= (reservingSlot ? 63 : 64) else { throw Failure.budgetExceeded }
                // The name describes the *previous* inode. Only RENAME_SWAP can
                // place it here. A crash before the swap leaves a draft with a
                // different inode, never a partial or empty restore point.
                guard let key = BackupName(name) else { return true }
                let saved = try entry(name, in: folder)
                guard saved.info.st_ino == key.inode else { return true }
                guard !saved.isDirectory, saved.info.st_size <= TextFileContents.sizeLimit else { throw Failure.unavailable }
                let backup = Backup(url: base.appendingPathComponent(name, isDirectory: false),
                                    date: Date(timeIntervalSince1970: Double(key.stamp) / 1_000_000), sequence: 1)
                result.append((backup, saved.identity))
                return true
            }
            return result.sorted { $0.0.date > $1.0.date }
        }

        func snapshot(_ item: Entry, name: String) throws -> Snapshot {
            let data = try read(item)
            let backups = try history(item.parts)
            let file = GameFile(url: url(item.parts, folder: false), name: name, size: item.info.st_size,
                                modified: item.modified, fexIdentity: item.identity)
            return Snapshot(file: file, data: data, modified: item.modified, backups: backups.map { $0.0 },
                            versions: Dictionary(uniqueKeysWithValues: backups.map { ($0.0.id, $0.1) }))
        }

        func replace(_ previous: Snapshot, with data: Data, verify: () throws -> Void) throws -> Snapshot {
            let target = try resolve(previous.file.url)
            guard let name = target.parts.last, target.identity == previous.file.fexIdentity,
                  try read(target) == previous.data else { throw Failure.changed }
            guard data.count <= target.editLimit else { throw Failure.tooLarge }
            guard target.info.st_mode & 0o200 != 0, target.info.st_mode & 0o111 == 0, TextFileContents.decode(previous.data) != nil,
                  TextFileContents.decode(data) != nil else { throw Failure.unavailable }
            try verify()
            try checkDrive()
            let existing = try history(target.parts, reservingSlot: true)
            guard let folder = try backupFolder(target.parts, create: true) else { throw Failure.unavailable }
            // A single swap both publishes the new text and retains the original
            // inode. Never truncate an existing file or recreate a vanished target.
            let stage = BackupName(inode: target.info.st_ino).filename(for: target.info.st_ino)
            let fd = openat(folder.fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.unavailable }
            var staged = stat(), published = false
            defer {
                if !published, let current = try? entry(stage, in: folder), current.info.st_ino == staged.st_ino {
                    unlinkat(folder.fd, stage, 0)
                }
                close(fd)
            }
            guard fstat(fd, &staged) == 0, staged.st_dev == drive.device, staged.st_nlink == 1 else { throw Failure.unavailable }
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            guard fchmod(fd, target.info.st_mode & 0o777) == 0, fsync(fd) == 0 else { throw Failure.unavailable }
            let current = try resolve(previous.file.url)
            let prepared = try entry(stage, in: folder)
            guard current.identity == target.identity, try read(current) == previous.data,
                  let checked = try backupFolder(target.parts, create: false), try inode(checked) == inode(folder),
                  prepared.info.st_ino == staged.st_ino, try read(prepared) == data else { throw Failure.changed }
            try verify()
            try checkDrive()
            guard try inode(directory(Array(target.parts.dropLast()))) == current.identity.parent,
                  try entry(name, in: current.parent).identity == current.identity,
                  try entry(stage, in: folder).identity == prepared.identity else { throw Failure.changed }
            guard withExtendedLifetime(current.parent, {
                renameatx_np(folder.fd, stage, current.parent.fd, name, UInt32(RENAME_SWAP))
            }) == 0 else { throw Failure.unavailable }
            published = true
            let updated = try resolve(previous.file.url)
            guard updated.info.st_ino == staged.st_ino, try entry(stage, in: folder).info.st_ino == target.info.st_ino else {
                throw Failure.changed
            }
            for (old, version) in existing.dropFirst(GameFileBackups.kept - 1) {
                let leaf = old.url.lastPathComponent
                if let info = try? entry(leaf, in: folder), info.identity == version { unlinkat(folder.fd, leaf, 0) }
            }
            return try snapshot(updated, name: previous.file.name)
        }
    }

    private static func enumerate(_ folder: Directory, _ visit: (String) throws -> Bool) throws {
        let copy = withExtendedLifetime(folder) { fcntl(folder.fd, F_DUPFD_CLOEXEC, 0) }
        guard copy >= 0 else { throw Failure.unavailable }
        guard let stream = fdopendir(copy) else { close(copy); throw Failure.unavailable }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unavailable }
                return
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if name == "." || name == ".." { continue }
            if try !visit(name ?? "") { return }
        }
    }

    private struct Scan {
        let session: Session
        var remaining: Int
        var settingsOnly = false
        var groups = [String: GameFileGroup]()
        var visited = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))

        mutating func collect(_ root: GameFileRoot, isCancelled: () -> Bool) throws {
            guard remaining > 0 else { return }
            let locations = try session.locations(root) {
                guard !isCancelled() else { throw Failure.cancelled }
                guard ContinuousClock.now < deadline else { throw Failure.budgetExceeded }
            }
            for location in locations {
                if remaining == 0 { break }
                let folder = try session.directory(location.parts)
                try walk(folder, at: location, relative: [], isCancelled: isCancelled)
                guard try session.inode(folder) == session.inode(session.directory(location.parts)) else { throw Failure.changed }
            }
        }

        mutating func walk(_ folder: Directory, at location: Location, relative: [String], isCancelled: () -> Bool) throws {
            try enumerate(folder) { name in
                guard !isCancelled() else { throw Failure.cancelled }
                visited += 1
                guard visited <= 60_000, ContinuousClock.now < deadline else { throw Failure.budgetExceeded }
                let parent = location.parts + relative, tail = relative + [name]
                guard let item = try? session.entry(name, in: folder, path: parent), location.accepts(tail, item.info) else { return true }
                guard item.parts.count <= 64 else { throw Failure.budgetExceeded }
                if item.isDirectory {
                    let child = try folder.directory(name)
                    guard try session.inode(child) == item.info.st_ino else { throw Failure.changed }
                    try walk(child, at: location, relative: tail, isCancelled: isCancelled)
                    return remaining > 0
                }
                let installed = location.root == .gameFolder
                let group = installed ? relative : GameFiles.groupComponents(tail)
                let folderURL = session.url(location.parts + group, folder: true)
                let groupName = (installed ? Array(location.parts.suffix(1)) + group : group).joined(separator: "/")
                let file = GameFile(url: session.url(item.parts, folder: false), name: tail.dropFirst(group.count).joined(separator: "/"),
                                    size: item.info.st_size, modified: item.modified, fexIdentity: item.identity)
                if settingsOnly && !file.isSettingsFile { return true }
                let key = folderURL.path
                groups[key, default: GameFileGroup(name: groupName, folder: folderURL, files: [])].files.append(file)
                remaining -= 1
                return remaining > 0
            }
        }
    }
}
