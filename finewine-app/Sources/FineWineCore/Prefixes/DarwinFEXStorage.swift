// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Physical C: usage only. Run off the main thread. A missing or busy drive
/// is not an empty drive. Never use a report URL as authorization to open a path.
public struct DarwinFEXStorage: Sendable {
    public enum Failure: Error, Equatable, Sendable { case busy, unavailable, cancelled, budgetExceeded }

    /// The same allocated blocks as the root report, without building display rows or ranking files.
    public static func allocatedBytes(for prefix: Prefix, isCancelled: @Sendable () -> Bool = { false }) throws -> Int64 {
        try Self().allocatedBytes(for: prefix, isCancelled: isCancelled)
    }

    public static func report(for prefix: Prefix, relativePath: [String] = [],
                              isCancelled: @Sendable () -> Bool = { false }) throws -> StorageReport {
        try Self().report(for: prefix, relativePath: relativePath, isCancelled: isCancelled)
    }

    /// Space available to this user on the C: volume, without walking the tree.
    /// Run serially with report: both take the nonblocking runner lock. Nil is not zero.
    public static func freeBytes(for prefix: Prefix) -> Int64? {
        Self().freeBytes(for: prefix)
    }

    /// Recheck on click, including for a largest file nested below the displayed folder.
    /// Recheck the UI selection on the main actor before handing this result to Finder.
    public static func finderURL(for prefix: Prefix, relativePath: [String]) -> URL? {
        Self().finderURL(for: prefix, relativePath: relativePath)
    }

    /// Relative to report.folder, not C:. Append to the current breadcrumb components.
    public static func relativePath(for entry: StorageEntry, in report: StorageReport) -> [String]? {
        guard entry.kind != .prefixData, entry.url.isFileURL, report.folder.isFileURL,
              report.entries.contains(entry) || report.largestFiles.contains(entry) else { return nil }
        let base = report.folder.pathComponents, path = entry.url.pathComponents
        guard path.count > base.count, path.starts(with: base) else { return nil }
        let result = Array(path.dropFirst(base.count))
        guard result.last == entry.name, result.allSatisfy(validName) else { return nil }
        return result
    }

    private typealias Directory = DarwinFEXLocalDirectory
    private let drive: DarwinFEXDrive
    private let caches: DarwinFEXShaderCaches?
    private let health: DarwinFEXHealth
    private let limits: Limits

    // The launch lock is nonblocking for both parties. Bound elapsed time as well as
    // tree depth, total work and retained rows. Never return a truncated total.
    struct Limits: Sendable {
        var entries = 100_000
        var rows = 8_192
        var depth = 64
        var seconds: TimeInterval = 1.5
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment, limits: Limits = Limits()) {
        drive = DarwinFEXDrive(environment: environment, home: home, isolated: isolated)
        caches = try? DarwinFEXShaderCaches(environment: environment, home: home, isolated: isolated)
        health = DarwinFEXHealth(environment: environment, home: home, isolated: isolated)
        self.limits = limits
    }

    func freeBytes(for prefix: Prefix) -> Int64? {
        drive.withDrive(for: prefix) { locked in
            let root = try locked.directory([])
            var volume = statfs()
            guard withExtendedLifetime(root, { fstatfs(root.fd, &volume) }) == 0,
                  let bytes = Self.availableBytes(on: volume) else { throw Failure.unavailable }
            return bytes
        }
    }

    // statfs counts available blocks in filesystem units, not st_blocks' DEV_BSIZE.
    static func availableBytes(on volume: statfs) -> Int64? {
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let blocks = Int64(exactly: volume.f_bavail), blocks >= 0,
              let size = Int64(exactly: volume.f_bsize), size > 0,
              blocks <= Int64.max / size else { return nil }
        return blocks * size
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
            name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    // The runner can shadow this guest folder with a host binding. Never inspect
    // the host mapping or infer consent; only count the private guest variant.
    static func excluded(_ parts: [String], privateDownloads: Bool) -> Bool {
        !privateDownloads && parts.count >= 3 && parts[0].lowercased() == "users" &&
            parts[1].lowercased() == "user" && parts[2].lowercased() == "downloads"
    }

    private func validate(_ parts: [String], in prefix: Prefix) throws {
        guard FEXProgramDraft.supports(prefix.metadata), parts.count <= limits.depth,
              parts.allSatisfy(Self.validName), !Self.excluded(parts, privateDownloads: prefix.metadata.settings.keepsFEXDownloadsPrivate)
        else { throw Failure.unavailable }
    }

    /// Pin the display path to the same runner root as the locked drive. Preflight
    /// each component before opening it, including paths supplied by breadcrumbs.
    private func directory(_ parts: [String], in locked: DarwinFEXDrive.LockedDrive) throws -> (Directory, URL) {
        var folder = try locked.directory([])
        var url = locked.url
        try Self.verify(folder, at: url)
        for name in parts {
            guard let info = try Self.item(name, in: folder, device: locked.device) else { throw Failure.unavailable }
            folder = try Self.childDirectory(name, in: folder, info: info)
            url.appendPathComponent(name, isDirectory: true)
        }
        return (folder, url)
    }

    private static func childDirectory(_ name: String, in parent: Directory, info: stat) throws -> Directory {
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unavailable }
        let child = try parent.directory(name)
        var opened = stat()
        guard fstat(child.fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            throw Failure.unavailable
        }
        return child
    }

    private static func verify(_ folder: Directory, at url: URL) throws {
        let current = try Directory(url)
        var a = stat(), b = stat()
        guard fstat(folder.fd, &a) == 0, fstat(current.fd, &b) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino else { throw Failure.unavailable }
    }

    private static func item(_ name: String, in parent: Directory, device: dev_t) throws -> stat? {
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.unavailable }
        return canMeasure(info, on: device) ? info : nil
    }

    // A Wine log can be 0660. Count its blocks by stat alone; this does not grant
    // Finder access. Never enter a group- or world-writable directory.
    static func canMeasure(_ info: stat, on device: dev_t) -> Bool {
        guard info.st_dev == device, info.st_uid == getuid() else { return false }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return info.st_mode & 0o022 == 0
        case S_IFREG: return info.st_nlink == 1
        default: return false
        }
    }

    private struct Scope: Decodable { let settings: PrefixSettings }

    // A failed first run can leave a populated drive_c. Check bootstrap and the saved
    // Downloads policy under the very same nonblocking owner lock as the walk.
    private func withPreparedDrive<T>(for prefix: Prefix, _ body: (DarwinFEXDrive.LockedDrive) throws -> T) throws -> T {
        guard let caches else { throw Failure.unavailable }
        do {
            let result = try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
                fd, url, data, verify -> T in
                let (state, locked) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
                let saved = try PrefixStore.decoder.decode(Scope.self, from: data)
                guard saved.settings.keepsFEXDownloadsPrivate == prefix.metadata.settings.keepsFEXDownloadsPrivate else {
                    throw Failure.unavailable
                }
                // The marker and registry are siblings of C:. Neither the walk's directory
                // checks nor the runner's owner/metadata check can detect their removal.
                func checkReadiness() throws {
                    guard try health.bootstrap(in: state, device: locked.device).kind == .fexLocalInitialized else {
                        throw Failure.unavailable
                    }
                }
                try checkReadiness()
                let value = try body(locked)
                try verify()
                try checkReadiness()
                return value
            }
            guard let result else { throw Failure.unavailable }
            return result
        } catch let failure as Failure { throw failure }
        catch DarwinFEXShaderCaches.Failure.busy { throw Failure.busy }
        catch { throw Failure.unavailable }
    }

    func finderURL(for prefix: Prefix, relativePath parts: [String]) -> URL? {
        guard (try? validate(parts, in: prefix)) != nil else { return nil }
        return try? withPreparedDrive(for: prefix) { locked in
            let (parent, folder) = try directory(Array(parts.dropLast()), in: locked)
            guard let leaf = parts.last else { return folder }
            guard let info = try Self.item(leaf, in: parent, device: locked.device),
                  info.st_mode & 0o022 == 0, info.st_mode & 0o400 != 0 else { throw Failure.unavailable }
            try Self.verify(parent, at: folder)
            return folder.appendingPathComponent(leaf, isDirectory: info.st_mode & S_IFMT == S_IFDIR)
        }
    }

    private func measure(_ prefix: Prefix, parts: [String], collectRows: Bool,
                         isCancelled: @Sendable () -> Bool) throws -> (folder: URL, bytes: Int64, scan: Scan) {
        guard !isCancelled() else { throw Failure.cancelled }
        try validate(parts, in: prefix)
        let result = try withPreparedDrive(for: prefix) { locked in
            var scan = Scan(device: locked.device, privateDownloads: prefix.metadata.settings.keepsFEXDownloadsPrivate,
                            remaining: limits.entries, depth: limits.depth, rows: limits.rows,
                            deadline: ContinuousClock.now.advanced(by: .seconds(limits.seconds)))
            let (folder, url) = try directory(parts, in: locked)
            let total = try scan.visit(folder, url: collectRows ? url : nil, parts: parts, top: true, isCancelled: isCancelled)
            try Self.verify(folder, at: url)
            try scan.check(isCancelled)
            return (url, total.bytes, scan)
        }
        guard !isCancelled() else { throw Failure.cancelled }
        return result
    }

    func allocatedBytes(for prefix: Prefix, isCancelled: @Sendable () -> Bool = { false }) throws -> Int64 {
        try measure(prefix, parts: [], collectRows: false, isCancelled: isCancelled).bytes
    }

    func report(for prefix: Prefix, relativePath parts: [String] = [],
                isCancelled: @Sendable () -> Bool = { false }) throws -> StorageReport {
        let (folder, _, scan) = try measure(prefix, parts: parts, collectRows: true, isCancelled: isCancelled)
        // Sorting display rows need not block a launch.
        let entries = scan.entries.sorted(by: Scan.larger)
        guard !isCancelled() else { throw Failure.cancelled }
        return StorageReport(folder: folder, entries: entries, largestFiles: scan.largest)
    }

    private struct Totals {
        var bytes: Int64 = 0
        var files = 0, folders = 0
        var modified: Date
    }

    private struct Scan {
        let device: dev_t, privateDownloads: Bool
        var remaining: Int
        let depth: Int, rows: Int
        let deadline: ContinuousClock.Instant
        var entries = [StorageEntry](), largest = [StorageEntry]()

        static func larger(_ a: StorageEntry, _ b: StorageEntry) -> Bool {
            a.bytes == b.bytes ? a.url.path < b.url.path : a.bytes > b.bytes
        }

        func check(_ cancelled: () -> Bool) throws {
            guard !cancelled() else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.budgetExceeded }
        }

        private func modified(_ info: stat) -> Date {
            let time = info.st_mtimespec
            return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }

        mutating func visit(_ folder: Directory, url: URL?, parts: [String], top: Bool,
                            isCancelled: () -> Bool) throws -> Totals {
            try check(isCancelled)
            var start = stat()
            guard fstat(folder.fd, &start) == 0, start.st_dev == device else { throw Failure.unavailable }
            let copy = fcntl(folder.fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw Failure.unavailable }
            guard let stream = fdopendir(copy) else { close(copy); throw Failure.unavailable }
            defer { closedir(stream) }
            var total = Totals(modified: modified(start))
            while true {
                try check(isCancelled)
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Failure.unavailable }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                if name == "." || name == ".." { continue }
                guard remaining > 0 else { throw Failure.budgetExceeded }
                remaining -= 1
                guard let name, validName(name) else { continue }
                // The starting path was validated. Prune Downloads at its parent, not
                // by allocating and folding a whole path for every file in a game.
                guard privateDownloads || parts.count != 2 || !excluded(parts + [name], privateDownloads: privateDownloads),
                      let info = try item(name, in: folder, device: device) else { continue }
                guard parts.count < depth, !top || url == nil || entries.count < rows else { throw Failure.budgetExceeded }
                let isFolder = info.st_mode & S_IFMT == S_IFDIR
                let childURL = url?.appendingPathComponent(name, isDirectory: isFolder)
                let child: Totals
                if isFolder {
                    let next = try childDirectory(name, in: folder, info: info)
                    child = try visit(next, url: childURL, parts: parts + [name], top: false, isCancelled: isCancelled)
                } else {
                    guard info.st_blocks >= 0, info.st_blocks <= Int64.max / Int64(DEV_BSIZE) else { throw Failure.unavailable }
                    child = Totals(bytes: info.st_blocks * Int64(DEV_BSIZE), files: 1, modified: modified(info))
                }
                guard total.bytes <= Int64.max - child.bytes else { throw Failure.unavailable }
                total.bytes += child.bytes
                guard let childURL else { continue }
                total.files += child.files
                total.folders += child.folders + (isFolder ? 1 : 0)
                total.modified = max(total.modified, child.modified)
                if !top && isFolder { continue }
                let row = StorageEntry(name: name, url: childURL, kind: isFolder ? .folder : .file,
                                       bytes: child.bytes, files: child.files, folders: child.folders, modified: child.modified)
                if top { entries.append(row) }
                if !isFolder {
                    let index = largest.firstIndex { Self.larger(row, $0) } ?? largest.count
                    if index < PrefixStorage.largestFileCount {
                        largest.insert(row, at: index)
                        if largest.count > PrefixStorage.largestFileCount { largest.removeLast() }
                    }
                }
            }
            var end = stat()
            guard fstat(folder.fd, &end) == 0, end.st_nlink > 0,
                  start.st_mtimespec.tv_sec == end.st_mtimespec.tv_sec,
                  start.st_mtimespec.tv_nsec == end.st_mtimespec.tv_nsec else { throw Failure.unavailable }
            return total
        }
    }
}
