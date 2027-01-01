// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// The runner's physical C: is separate from the prefix's metadata directory.
/// Never use a failed lookup as permission to stage a state file via run-file.
public struct DarwinFEXDrive: Sendable {
    typealias Directory = DarwinFEXLocalDirectory
    private let caches: DarwinFEXShaderCaches?

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment) {
        caches = try? DarwinFEXShaderCaches(environment: environment, home: home, isolated: isolated)
    }

    /// An existing, idle drive for Finder. No metadata-folder drive_c fallback.
    public static func url(for prefix: Prefix) -> URL? {
        DarwinFEXDrive().url(for: prefix)
    }

    /// Recheck at launch, even if the Finder route already chose this prefix.
    public static func windowsPath(for file: URL, in prefix: Prefix) -> String? {
        DarwinFEXDrive().windowsPath(for: file, in: prefix)
    }

    /// The inverse Finder lookup is for installed executables, never app keys or host commands.
    public static func executableURL(for program: Program, in prefix: Prefix) -> URL? {
        DarwinFEXDrive().executableURL(for: program, in: prefix)
    }

    // Reserve the entire namespace, even for another HOME, missing owners, invalid
    // UUIDs and links pointing out. Resolving an outside alias may only DENY access.
    private static func stateTail(_ path: String) -> Substring? {
        let parts = path.lowercased().split(separator: "/").filter { $0 != "." }
        let normalized = "/" + parts.joined(separator: "/") + "/"
        guard let root = normalized.range(of: "/library/application support/finewine-fex-darwin/") else { return nil }
        return normalized[root.upperBound...]
    }

    /// True reserves the file for owner lookup; it is not an authorization.
    public static func isInState(_ file: URL) -> Bool {
        guard file.isFileURL else { return false }
        let path = file.path
        if stateTail(path) != nil { return true }
        if path.contains("/../"), stateTail(file.standardizedFileURL.path) != nil { return true }
        guard (file.host ?? "").isEmpty || file.host == "localhost", !path.utf8.contains(0),
              let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        return stateTail(String(cString: resolved)) != nil
    }

    /// A UUID selects a candidate, not an owner. A duplicate ID is ambiguous to
    /// the UI, which looks the chosen prefix up by ID after the asynchronous query.
    func owner(of file: URL, among prefixes: [Prefix], excluding excluded: Set<UUID> = []) -> Prefix? {
        guard let name = Self.stateTail(file.path)?.split(separator: "/").first,
              let id = UUID(uuidString: String(name)), !excluded.contains(id) else { return nil }
        let matches = prefixes.filter { $0.id == id }
        guard matches.count == 1, let prefix = matches.first, windowsPath(for: file, in: prefix) != nil else { return nil }
        return prefix
    }

    func url(for prefix: Prefix) -> URL? {
        withDrive(for: prefix) { $0.url }
    }

    func windowsPath(for file: URL, in prefix: Prefix) -> String? {
        guard !file.hasDirectoryPath, file.pathExtension.lowercased() == "exe",
              file.query == nil, file.fragment == nil, let path = try? Directory.path(file) else { return nil }
        return withDrive(for: prefix) { drive in
            let base = try Directory.path(drive.url) + "/"
            guard path.hasPrefix(base) else { throw Directory.Failure.unsafe }
            let parts = String(path.dropFirst(base.count)).components(separatedBy: "/")
            guard !DarwinFEXStorage.excluded(parts, privateDownloads: prefix.metadata.settings.keepFEXDownloadsInPrefix)
            else { throw Directory.Failure.unsafe }
            return try drive.executable(parts)
        }
    }

    func executableURL(for program: Program, in prefix: Prefix) -> URL? {
        let path = program.windowsPath
        guard !program.isCommand, program.runnerKey == nil, path.utf8.count <= 4096,
              path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#) else { return nil }
        let parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        guard !DarwinFEXStorage.excluded(parts, privateDownloads: prefix.metadata.settings.keepFEXDownloadsInPrefix)
        else { return nil }
        return withDrive(for: prefix) { drive in
            try drive.checkedExecutable(parts).url
        }
    }

    /// Shared by Finder and shortcut discovery. All lookups start at the
    /// verified C: descriptor and complete under the same runner lock.
    struct LockedDrive {
        fileprivate let url: URL
        fileprivate let root: Directory
        let device: dev_t

        func directory(_ parts: [String]) throws -> Directory {
            var parent = root
            for part in parts { parent = try DarwinFEXDrive.child(part, in: parent, device: device) }
            return parent
        }

        func executable(_ parts: [String]) throws -> String {
            try checkedExecutable(parts).path
        }

        fileprivate func checkedExecutable(_ parts: [String]) throws -> (path: String, url: URL) {
            let windowsPath = "C:\\" + parts.joined(separator: "\\")
            let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters).union(.newlines)
            guard windowsPath.utf8.count <= 4096, parts.count <= 64,
                  let name = parts.last, name.count > 4, name.lowercased().hasSuffix(".exe"),
                  parts.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 && !$0.hasSuffix(".") && !$0.hasSuffix(" ") &&
                      $0.rangeOfCharacter(from: forbidden) == nil }) else { throw Directory.Failure.unsafe }

            let parent = try directory(Array(parts.dropLast()))
            let fd = withExtendedLifetime(parent) {
                openat(parent.fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
            }
            guard fd >= 0 else { throw Directory.Failure.unsafe }
            defer { close(fd) }
            let file = url.appendingPathComponent(parts.joined(separator: "/"), isDirectory: false)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_nlink == 1,
                  info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                  OpenedFileInput(file, descriptor: fd)?.kind == .amd64 else { throw Directory.Failure.unsafe }
            return (windowsPath, file)
        }
    }

    private static func child(_ name: String, in parent: Directory, device: dev_t) throws -> Directory {
        let folder = try parent.directory(name)
        var info = stat()
        guard fstat(folder.fd, &info) == 0, info.st_dev == device else { throw Directory.Failure.unsafe }
        return folder
    }

    /// Resolve C: relative to the very same directory that owns the runner lock.
    /// Callers must hold an exclusive withState claim for the entire operation.
    static func openLocked(stateFD fd: Int32, url: URL) throws -> (state: Directory, drive: LockedDrive) {
        var locked = stat(), opened = stat(), volume = statfs()
        let state = try Directory(url)
        var folder = state
        guard fstat(fd, &locked) == 0, fstat(folder.fd, &opened) == 0,
              locked.st_dev == opened.st_dev, locked.st_ino == opened.st_ino,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Directory.Failure.unsafe }
        let drive = url.appendingPathComponent("home/prefix/drive_c", isDirectory: true)
        for name in ["home", "prefix", "drive_c"] {
            folder = try Self.child(name, in: folder, device: locked.st_dev)
        }
        return (state, LockedDrive(url: drive, root: folder, device: locked.st_dev))
    }

    /// Borrow the launch lock only for the lookup. Recheck the state and metadata
    /// before returning; no lookup may initialize a drive or claim an orphan.
    func withDrive<T>(for prefix: Prefix, _ body: (LockedDrive) throws -> T) -> T? {
        guard FEXProgramDraft.supports(prefix.metadata), let caches else { return nil }
        return try? caches.withState(id: prefix.id, directory: prefix.directory, exclusive: true) { fd, url, _, verify in
            let result = try body(Self.openLocked(stateFD: fd, url: url).drive)
            try verify()
            return result
        }
    }
}
