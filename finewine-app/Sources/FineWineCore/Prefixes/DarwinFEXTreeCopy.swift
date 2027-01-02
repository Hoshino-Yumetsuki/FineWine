// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation

/// Measure, fingerprint and copy the same set of portable files. The caller owns the staging
/// directory and sets the progress total once for all the trees being copied.
struct DarwinFEXTreeCopy {
    private typealias Failure = DarwinFEXShaderCaches.Failure
    private let progress: CopyProgress
    private let archive: Bool
    private let omitMesaCache: Bool
    private let clone: (Int32, Int32, String) -> Int32

    static func cloneFile(_ input: Int32, _ parent: Int32, _ name: String) -> Int32 {
        fclonefileat(input, parent, name, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
    }

    /// Only a completed archive can use the committed history independently of its original inodes.
    init(progress: CopyProgress = CopyProgress(), archive: Bool = false, liveGuest: Bool = true,
         clone: @escaping (Int32, Int32, String) -> Int32 = DarwinFEXTreeCopy.cloneFile) {
        self.progress = progress
        self.archive = archive
        self.omitMesaCache = liveGuest && !archive
        self.clone = clone
    }

    func copyTree(_ name: String, from source: DarwinFEXLocalDirectory, to target: DarwinFEXLocalDirectory) throws {
        _ = try walk(name, from: source, to: target)
    }

    func measureTree(_ name: String, from source: DarwinFEXLocalDirectory) throws -> (bytes: Int64, allocated: Int64) {
        let result = try walk(name, from: source, to: nil)
        return (result.bytes, result.allocated)
    }

    /// Contents are portable. The cheaper identity check is only for detecting local changes
    /// between two passes over the same live tree. Neither pass advances copy progress.
    func fingerprint(_ name: String, from source: DarwinFEXLocalDirectory, contents: Bool = true) throws -> Data {
        let result = try walk(name, from: source, to: nil, fingerprint: contents ? .contents : .identity)
        guard let digest = result.digest else { throw Failure.unsafeState }
        return digest
    }

    private enum Fingerprint {
        case contents, identity

        // Each node commits to its kind and a NUL-terminated leaf name. The remaining bytes
        // are file contents, an allowed link target, or sorted fixed-width child digests.
        func start(_ name: String, info: stat, backup: DarwinFEXGameFiles.BackupName? = nil) -> SHA256 {
            let kind = info.st_mode & S_IFMT
            let header: String
            switch self {
            case .contents:
                // Finder can change both the Unicode representation and the inode of a backup.
                let leaf = backup.map { $0.filename(for: 0) } ?? name.precomposedStringWithCanonicalMapping
                header = "\(kind):\(leaf)\0"
            case .identity:
                let time = info.st_ctimespec
                header = "stat:\(kind):\(info.st_dev):\(info.st_ino):\(info.st_size):\(time.tv_sec):\(time.tv_nsec):\(name)\0"
            }
            var hash = SHA256()
            hash.update(data: Data(header.utf8))
            return hash
        }
    }

    private func checkCancellation() throws {
        if progress.isCancelled { throw FineWineError(FolderCopy.cancelledMessage) }
    }

    private func device(of folder: DarwinFEXLocalDirectory) throws -> dev_t {
        var info = stat()
        guard fstat(folder.fd, &info) == 0 else { throw Failure.unsafeState }
        return info.st_dev
    }

    private func walk(_ name: String, from source: DarwinFEXLocalDirectory, to target: DarwinFEXLocalDirectory?,
                      fingerprint: Fingerprint? = nil) throws -> (bytes: Int64, allocated: Int64, digest: Data?) {
        try checkCancellation()
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), !name.utf8.contains(0x2f),
              name.utf8.count <= 255 else { throw Failure.unsafeState }
        let sourceDevice = try device(of: source)
        let targetDevice = try target.map(device(of:))
        var bytes: Int64 = 0, allocated: Int64 = 0
        var buffer = Data(count: fingerprint == .contents ? 1 << 20 : 0)

        // Some Wine-created files under a private home are group-writable. Check
        // owner and device rather than assuming 0600. Never resolve a guest path.
        func visit(_ path: [String], from src: Int32, to dst: DarwinFEXLocalDirectory?) throws -> Data? {
            try checkCancellation()
            var info = stat()
            guard path.count <= 128, let name = path.last,
                  fstatat(src, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid(), info.st_dev == sourceDevice,
                  path.count > 1 || info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeState }
            if info.st_mode & S_IFMT == S_IFLNK {
                let value = try copyLink(path, name: name, from: src, to: dst)
                try verify(name, at: src, against: info)
                guard var hash = fingerprint?.start(name, info: info) else { return nil }
                if fingerprint == .contents { hash.update(data: Data(value.utf8)) }
                return Data(hash.finalize())
            }
            let isDir = info.st_mode & S_IFMT == S_IFDIR
            guard isDir || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1),
                  info.st_mode & 0o7002 == 0 else { throw Failure.unsafeState }
            // The software GL runner fixes MESA_SHADER_CACHE_DIR here. Only omit the
            // actual directory, never a link, a sibling cache or a path inside C:.
            if omitMesaCache, isDir, path == ["home", ".cache", "mesa"] { return nil }
            let history = path.first == GameFileBackups.folderName
            let key = history && !isDir ? DarwinFEXGameFiles.BackupName(name) : nil
            if let key {
                // A live inode mismatch is an uncommitted editor swap. A completed archive
                // has already excluded drafts and may have been copied by Finder since.
                guard archive || info.st_ino == key.inode else { return nil }
                guard info.st_mode & 0o022 == 0, info.st_size <= TextFileContents.sizeLimit else { throw Failure.unsafeState }
            }
            // The live change detector needs only the no-follow stat for a regular file.
            if !isDir, fingerprint == .identity {
                return Data(Fingerprint.identity.start(name, info: info).finalize())
            }
            let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
            let input = openat(src, name, flags | (isDir ? O_DIRECTORY : 0))
            guard input >= 0 else { throw Failure.unsafeState }
            defer { close(input) }
            var opened = stat()
            guard fstat(input, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == sourceDevice,
                  opened.st_uid == info.st_uid, opened.st_size == info.st_size,
                  opened.st_mode == info.st_mode, opened.st_nlink == info.st_nlink else { throw Failure.unsafeState }
            var hash = fingerprint?.start(name, info: opened, backup: key)
            if isDir {
                let output = try dst.map { parent in
                    guard mkdirat(parent.fd, name, 0o700) == 0 else { throw Failure.unsafeState }
                    let child = try parent.directory(name)
                    guard try device(of: child) == targetDevice else { throw Failure.unsafeState }
                    return child
                }
                var children: [Data] = []
                try forEachChild(of: input) { child in
                    if let digest = try visit(path + [child], from: input, to: output) { children.append(digest) }
                }
                // Sorting raw names would make a backup's inode affect sibling order.
                children.sort { $0.lexicographicallyPrecedes($1) }
                for digest in children { hash?.update(data: digest) }
            } else if let dst, let targetDevice {
                try copyFile(input, name: name, to: dst.fd)
                if let key { try rebind(key, name: name, at: dst.fd, device: targetDevice, source: opened) }
            } else if var fileHash = hash {
                try hashFile(input, size: opened.st_size, buffer: &buffer, into: &fileHash)
                hash = fileHash
            } else {
                guard opened.st_size >= 0, opened.st_size <= Int64.max - bytes, opened.st_blocks >= 0,
                      opened.st_blocks <= (Int64.max - allocated) / Int64(DEV_BSIZE) else { throw Failure.unsafeState }
                bytes += opened.st_size
                allocated += opened.st_blocks * Int64(DEV_BSIZE)
            }
            try verify(name, at: src, against: opened)
            if !isDir, dst != nil { progress.finishFile(opened.st_size) }
            return hash.map { Data($0.finalize()) }
        }

        let digest = try visit([name], from: source.fd, to: target)
        try checkCancellation()
        return (bytes, allocated, digest)
    }

    private func hashFile(_ input: Int32, size: off_t, buffer: inout Data, into hash: inout SHA256) throws {
        guard size >= 0 else { throw Failure.unsafeState }
        try buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { throw Failure.unsafeState }
            var remaining = size
            while remaining > 0 {
                try checkCancellation()
                let count = Darwin.read(input, base, min(bytes.count, Int(remaining)))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.unsafeState }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: count))
                progress.recordVerifiedBytes(Int64(count))
                remaining -= off_t(count)
            }
        }
    }

    private func forEachChild(of input: Int32, _ visit: (String) throws -> Void) throws {
        let streamFD = fcntl(input, F_DUPFD_CLOEXEC, 0)
        guard streamFD >= 0 else { throw Failure.unsafeState }
        guard let stream = fdopendir(streamFD) else { close(streamFD); throw Failure.unsafeState }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unsafeState }
                break
            }
            let count = Int(entry.pointee.d_namlen)
            let child = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let child else { throw Failure.unsafeState }
            if child != "." && child != ".." { try visit(child) }
        }
    }

    private func verify(_ name: String, at parent: Int32, against opened: stat) throws {
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == opened.st_ino,
              current.st_dev == opened.st_dev, current.st_size == opened.st_size,
              current.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else { throw Failure.unsafeState }
    }

    private func rebind(_ key: DarwinFEXGameFiles.BackupName, name: String, at dst: Int32, device: dev_t, source: stat) throws {
        var copied = stat()
        guard fstatat(dst, name, &copied, AT_SYMLINK_NOFOLLOW) == 0, copied.st_mode & S_IFMT == S_IFREG,
              copied.st_dev == device, copied.st_uid == getuid(), copied.st_nlink == 1,
              copied.st_size == source.st_size, copied.st_dev != source.st_dev || copied.st_ino != source.st_ino
        else { throw Failure.unsafeState }
        // Compare the actual destination name, not the (possibly stale) source inode.
        let rebound = key.filename(for: copied.st_ino)
        if name != rebound, renameatx_np(dst, name, dst, rebound, UInt32(RENAME_EXCL)) != 0 {
            throw Failure.unsafeState
        }
    }

    private func copyFile(_ input: Int32, name: String, to dst: Int32) throws {
        let result = clone(input, dst, name)
        let code = errno
        try checkCancellation()
        if result == 0 { return }
        guard code == ENOTSUP || code == EXDEV || code == ENOSYS else { throw POSIXError(.init(rawValue: code) ?? .EIO) }
        let output = openat(dst, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard output >= 0 else { throw Failure.unsafeState }
        defer { close(output) }
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context, stage != COPYFILE_ERR else { return COPYFILE_QUIT }
            let progress = Unmanaged<CopyProgress>.fromOpaque(context).takeUnretainedValue()
            if progress.isCancelled { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                guard copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 else { return COPYFILE_QUIT }
                progress.setCurrent(copied)
            }
            return COPYFILE_CONTINUE
        }
        let context = Unmanaged.passUnretained(progress).toOpaque()
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let flags = copyfile_flags_t(COPYFILE_STAT | COPYFILE_DATA | COPYFILE_XATTR)
        let status = fcopyfile(input, output, state, flags)
        let error = errno
        try checkCancellation()
        if status != 0 { throw POSIXError(.init(rawValue: error) ?? .EIO) }
    }

    /// Recreate only the two Wine mappings and public system font links. The Mac
    /// never follows Z: (the guest root) or reads the target of any guest link.
    private func copyLink(_ path: [String], name: String, from src: Int32, to dst: DarwinFEXLocalDirectory?) throws -> String {
        var raw = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(src, name, &raw, raw.count)
        guard count > 0, count < raw.count, let value = String(validatingUTF8: raw) else { throw Failure.unsafeState }
        switch path {
        case ["home", "prefix", "dosdevices", "c:"] where value == "../drive_c": break
        case ["home", "prefix", "dosdevices", "z:"] where value == "/": break
        default:
            guard path.dropLast() == ["home", "prefix", "drive_c", "windows", "Fonts"],
                  ["/System/Library/Fonts/" + name, "/System/Library/Fonts/Supplemental/" + name].contains(value),
                  ["ttf", "ttc", "otf"].contains((name as NSString).pathExtension.lowercased())
            else { throw Failure.unsafeState }
        }
        if let dst, symlinkat(value, dst.fd, name) != 0 { throw Failure.unsafeState }
        return value
    }
}
