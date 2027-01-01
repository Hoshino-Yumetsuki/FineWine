// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Open existing local directories without resolving guest links. All operations below
/// are relative to that descriptor. No caller can supply an alternate absolute leaf.
final class DarwinFEXLocalDirectory {
    enum Failure: Error { case unsafe, invalidData }
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    let fd: Int32

    static func path(_ url: URL) throws -> String {
        let path = url.path
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw Failure.unsafe }
        // Match the two aliases accepted by runner.py's plain_path, not arbitrary symlinks.
        return (path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" : "") + path
    }

    convenience init(_ url: URL) throws {
        try self.init(parent: AT_FDCWD, name: Self.path(url))
    }

    private static func isTrusted(_ handle: Int32) -> Bool {
        var info = stat()
        return fstat(handle, &info) == 0 && info.st_uid == getuid() && info.st_mode & 0o022 == 0
    }

    private init(parent: Int32, name: String) throws {
        let handle = openat(parent, name, Self.directoryFlags)
        guard handle >= 0 else { throw Failure.unsafe }
        guard Self.isTrusted(handle) else {
            close(handle)
            throw Failure.unsafe
        }
        fd = handle
    }

    deinit { close(fd) }

    private static func isLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2F) && !name.utf8.contains(0)
    }

    private func check(_ name: String) throws {
        guard Self.isLeaf(name), name.utf8.count <= 255 else { throw Failure.unsafe }
    }

    func directory(_ name: String, create: Bool = false) throws -> DarwinFEXLocalDirectory {
        try check(name)
        if create && mkdirat(fd, name, 0o700) != 0 && errno != EEXIST { throw Failure.unsafe }
        return try DarwinFEXLocalDirectory(parent: fd, name: name)
    }

    func exists(_ name: String) throws -> Bool {
        try check(name)
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw Failure.unsafe }
        return false
    }

    func removeTree(_ name: String, matching folder: DarwinFEXLocalDirectory, embeddedGuest: Bool = false) throws {
        try check(name)
        guard Self.isTrusted(folder.fd) else { throw Failure.unsafe }
        try withExtendedLifetime((self, folder)) {
            try Self.removeTree(parentFD: fd, name: name, matchingFD: folder.fd, embeddedGuest: embeddedGuest)
        }
    }

    /// Borrow both descriptors, including any lock on matchingFD. Ordinary Wine snapshots
    /// can be group-writable, so only the FEX wrapper enforces owner and mode.
    static func removeTree(parentFD: Int32, name: String, matchingFD: Int32, embeddedGuest: Bool = false) throws {
        var parent = stat(), root = stat()
        guard fstat(parentFD, &parent) == 0, fstat(matchingFD, &root) == 0,
              root.st_mode & S_IFMT == S_IFDIR, root.st_dev == parent.st_dev else { throw Failure.unsafe }
        let device = root.st_dev
        // DarwinFEXTreeCopy accepts 128 components below FEX/ in snapshots,
        // or below <statePath>/<uuid>/ in a moved listing. Keep the ordinary limit unchanged.
        let wrapperDepth = embeddedGuest ? DarwinFEXShaderCaches.statePath.split(separator: "/").count + 1 : 1

        func remove(_ name: String, at parent: Int32, inode: ino_t, depth: Int) throws {
            var info = stat()
            guard isLeaf(name), fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == device, info.st_ino == inode else { throw Failure.unsafe }
            if info.st_mode & S_IFMT != S_IFDIR {
                guard depth > 0, unlinkat(parent, name, 0) == 0 else { throw Failure.unsafe }
                return
            }

            guard depth <= wrapperDepth + 128 else { throw Failure.unsafe }
            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { throw Failure.unsafe }
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  let stream = fdopendir(fd) else { close(fd); throw Failure.unsafe }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Failure.unsafe }
                    break
                }
                let count = Int(entry.pointee.d_namlen)
                let child = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
                guard let child else { throw Failure.unsafe }
                if child == "." || child == ".." { continue }
                try remove(child, at: fd, inode: entry.pointee.d_ino, depth: depth + 1)
            }

            // A writer may have renamed the open directory during enumeration.
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_dev == device, info.st_ino == inode, unlinkat(parent, name, AT_REMOVEDIR) == 0 else {
                throw Failure.unsafe
            }
        }

        try remove(name, at: parentFD, inode: root.st_ino, depth: 0)
    }

    func read(_ name: String, limit: Int) throws -> Data {
        try check(name)
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.unsafe }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= limit,
              let data = try FileHandle(fileDescriptor: file).read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw Failure.unsafe }
        return data
    }

    /// Never replace a name, follow a link or fall back to a path-based write.
    func create(_ name: String, data: Data) throws {
        try check(name)
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.unsafe }
        defer { close(file) }
        try FileHandle(fileDescriptor: file).write(contentsOf: data)
    }
}
