// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Open existing local directories without resolving guest links. All operations below
/// are relative to that descriptor. No caller can supply an alternate absolute leaf.
final class DarwinFEXLocalDirectory {
    enum Failure: Error { case unsafe, invalidData }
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

    private init(parent: Int32, name: String) throws {
        let handle = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard handle >= 0 else { throw Failure.unsafe }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(handle)
            throw Failure.unsafe
        }
        fd = handle
    }

    deinit { close(fd) }

    private func check(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0),
              name.utf8.count <= 255 else { throw Failure.unsafe }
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
