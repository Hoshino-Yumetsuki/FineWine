// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Measure and copy the same set of portable files. The caller owns the staging
/// directory and sets the progress total once for all the trees being copied.
struct DarwinFEXTreeCopy {
    private typealias Failure = DarwinFEXShaderCaches.Failure
    private let progress: CopyProgress
    private let clone: (Int32, Int32, String) -> Int32

    static func cloneFile(_ input: Int32, _ parent: Int32, _ name: String) -> Int32 {
        fclonefileat(input, parent, name, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
    }

    init(progress: CopyProgress = CopyProgress(), clone: @escaping (Int32, Int32, String) -> Int32 = DarwinFEXTreeCopy.cloneFile) {
        self.progress = progress
        self.clone = clone
    }

    func copyTree(_ name: String, from source: DarwinFEXLocalDirectory, to target: DarwinFEXLocalDirectory) throws {
        _ = try walk(name, from: source, to: target)
    }

    func measureTree(_ name: String, from source: DarwinFEXLocalDirectory) throws -> (bytes: Int64, allocated: Int64) {
        try walk(name, from: source, to: nil)
    }

    private func checkCancellation() throws {
        if progress.isCancelled { throw FineWineError(FolderCopy.cancelledMessage) }
    }

    private func device(of folder: DarwinFEXLocalDirectory) throws -> dev_t {
        var info = stat()
        guard fstat(folder.fd, &info) == 0 else { throw Failure.unsafeState }
        return info.st_dev
    }

    private func walk(_ name: String, from source: DarwinFEXLocalDirectory, to target: DarwinFEXLocalDirectory?) throws
        -> (bytes: Int64, allocated: Int64) {
        try checkCancellation()
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), !name.utf8.contains(0x2f),
              name.utf8.count <= 255 else { throw Failure.unsafeState }
        let sourceDevice = try device(of: source)
        let targetDevice = try target.map(device(of:))
        var bytes: Int64 = 0, allocated: Int64 = 0

        // Some Wine-created files under a private home are group-writable. Check
        // owner and device rather than assuming 0600. Never resolve a guest path.
        func visit(_ path: [String], from src: Int32, to dst: DarwinFEXLocalDirectory?) throws {
            try checkCancellation()
            var info = stat()
            guard path.count <= 128, let name = path.last,
                  fstatat(src, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid(), info.st_dev == sourceDevice,
                  path.count > 1 || info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeState }
            if info.st_mode & S_IFMT == S_IFLNK {
                try copyLink(path, name: name, from: src, to: dst)
                try verify(name, at: src, against: info)
                return
            }
            let isDir = info.st_mode & S_IFMT == S_IFDIR
            guard isDir || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1),
                  info.st_mode & 0o7002 == 0 else { throw Failure.unsafeState }
            let history = path.first == GameFileBackups.folderName
            let key = history && !isDir ? DarwinFEXGameFiles.BackupName(name) : nil
            if let key {
                // Never count or promote an interrupted editor swap as a restore point.
                guard info.st_ino == key.inode else { return }
                guard info.st_mode & 0o022 == 0, info.st_size <= TextFileContents.sizeLimit else { throw Failure.unsafeState }
            }
            let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
            let input = openat(src, name, flags | (isDir ? O_DIRECTORY : 0))
            guard input >= 0 else { throw Failure.unsafeState }
            defer { close(input) }
            var opened = stat()
            guard fstat(input, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == sourceDevice,
                  opened.st_uid == info.st_uid, opened.st_size == info.st_size,
                  opened.st_mode == info.st_mode, opened.st_nlink == info.st_nlink else { throw Failure.unsafeState }
            if isDir {
                let output = try dst.map { parent in
                    guard mkdirat(parent.fd, name, 0o700) == 0 else { throw Failure.unsafeState }
                    let child = try parent.directory(name)
                    guard try device(of: child) == targetDevice else { throw Failure.unsafeState }
                    return child
                }
                try forEachChild(of: input) { child in
                    try visit(path + [child], from: input, to: output)
                }
            } else if let dst, let targetDevice {
                try copyFile(input, name: name, to: dst.fd)
                if let key { try rebind(key, name: name, at: dst.fd, device: targetDevice, source: opened) }
            } else {
                guard opened.st_size >= 0, opened.st_size <= Int64.max - bytes, opened.st_blocks >= 0,
                      opened.st_blocks <= (Int64.max - allocated) / Int64(DEV_BSIZE) else { throw Failure.unsafeState }
                bytes += opened.st_size
                allocated += opened.st_blocks * Int64(DEV_BSIZE)
            }
            try verify(name, at: src, against: opened)
            if !isDir, dst != nil { progress.finishFile(opened.st_size) }
        }

        try visit([name], from: source.fd, to: target)
        try checkCancellation()
        return (bytes, allocated)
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
        // Inode numbers can coincide on different volumes. In that case the
        // existing name is already correct and RENAME_EXCL would collide.
        if copied.st_ino != key.inode,
           renameatx_np(dst, name, dst, key.filename(for: copied.st_ino), UInt32(RENAME_EXCL)) != 0 {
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
    private func copyLink(_ path: [String], name: String, from src: Int32, to dst: DarwinFEXLocalDirectory?) throws {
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
    }
}
