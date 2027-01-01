// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Snapshot discovery and ordinary Wine copies may live on a shared drive. Pin the
/// directory and never follow links, but leave owner/mode policy to the FEX opener.
final class SnapshotDirectory {
    private enum Failure: Error { case unsafe }
    private let fd: Int32
    private let identity: stat

    convenience init(_ url: URL) throws {
        try self.init(parent: AT_FDCWD, name: DarwinFEXLocalDirectory.path(url))
    }

    private init(parent: Int32, name: String) throws {
        let handle = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard handle >= 0 else { throw Failure.unsafe }
        var info = stat()
        guard fstat(handle, &info) == 0 else { close(handle); throw Failure.unsafe }
        fd = handle
        identity = info
    }

    deinit { close(fd) }

    private func check(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), !name.utf8.contains(0x2F) else {
            throw Failure.unsafe
        }
    }

    func directory(_ name: String) throws -> SnapshotDirectory {
        try check(name)
        let child = try SnapshotDirectory(parent: fd, name: name)
        guard child.identity.st_dev == identity.st_dev else { throw Failure.unsafe }
        return child
    }

    private func lookup(_ name: String) throws -> stat? {
        try check(name)
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw Failure.unsafe }
        return nil
    }

    func exists(_ name: String) throws -> Bool { try lookup(name) != nil }

    func read(_ name: String, limit: Int) throws -> Data {
        try check(name)
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.unsafe }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_dev == identity.st_dev, info.st_size > 0, info.st_size <= limit,
              let data = try FileHandle(fileDescriptor: file).read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw Failure.unsafe }
        return data
    }

    func names() throws -> [String] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw Failure.unsafe }
        guard let stream = fdopendir(copy) else { close(copy); throw Failure.unsafe }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unsafe }
                return names
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name else { throw Failure.unsafe }
            if name != "." && name != ".." { names.append(name) }
        }
    }

    func lockForDeletion() throws {
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FineWineError(tr("runner.fex.busy")) }
    }

    func verify(_ name: String, matching folder: SnapshotDirectory) throws {
        guard let info = try lookup(name), info.st_dev == folder.identity.st_dev,
              info.st_ino == folder.identity.st_ino, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafe }
    }

    func removeEmptyDirectory(_ name: String, matching folder: SnapshotDirectory) throws {
        try verify(name, matching: folder)
        guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw Failure.unsafe }
    }

    func removeWineTree(_ name: String, matching folder: SnapshotDirectory) throws {
        try withExtendedLifetime((self, folder)) {
            try DarwinFEXLocalDirectory.removeTree(parentFD: fd, name: name, matchingFD: folder.fd)
        }
    }
}
