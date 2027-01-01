// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// One logical prefix has two roots. Publish the App's listing last: no launch can
/// initialize a blank C: while we are still copying the guest. Do not stop a runner,
/// claim missing state or treat an ordinary metadata-only copy as a usable prefix.
struct DarwinFEXDuplicate {
    private typealias Directory = DarwinFEXLocalDirectory
    private typealias Failure = DarwinFEXShaderCaches.Failure
    private let states: DarwinFEXShaderCaches
    private let clone: (Int32, Int32, String) -> Int32

    init(states: DarwinFEXShaderCaches, clone: @escaping (Int32, Int32, String) -> Int32 = {
        fclonefileat($0, $1, $2, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
    }) {
        self.states = states
        self.clone = clone
    }

    func copy(_ prefix: Prefix, makeCopy: (Data) throws -> (Prefix, Data)) throws -> Prefix {
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Failure.unsafeState }
        let result = try states.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
            fd, url, data, verify -> Prefix in
            let (state, drive) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
            let health = DarwinFEXHealth()
            let finding = try health.bootstrap(in: state, device: drive.device)
            guard finding.kind == .fexLocalInitialized else { throw FineWineError(finding.detail) }
            let (copy, encoded) = try makeCopy(data)
            let metadataRoot = prefix.directory.deletingLastPathComponent()
            let stateRoot = url.deletingLastPathComponent()
            let listing = try Directory(metadataRoot), root = try Directory(stateRoot)
            let metadata = try listing.directory(prefix.directory.lastPathComponent)
            let newID = copy.id.uuidString.lowercased(), name = copy.directory.lastPathComponent
            guard copy.id != prefix.id, copy.directory.deletingLastPathComponent().path == metadataRoot.path,
                  try !listing.exists(name), try !root.exists(newID) else { throw Failure.unsafeState }

            var guest = try Stage(in: root, id: newID)
            defer { guest.discard() }
            var entry = try Stage(in: listing, id: newID)
            defer { entry.discard() }
            guard flock(guest.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
            try guest.folder.create("runner.owner", data: Data(try Directory.path(copy.directory).utf8))
            // Session sockets, display helpers, launch requests, exit status and shader caches
            // are not portable. The guest's actual registry, private files and backups are.
            try copyTree("home", from: state, to: guest.folder)
            if try state.exists(GameFileBackups.folderName) {
                try copyTree(GameFileBackups.folderName, from: state, to: guest.folder)
            }
            for child in [PrefixService.runnerIconsFolder, DarwinFEXProgramIcon.pictures] where try metadata.exists(child) {
                try copyTree(child, from: metadata, to: entry.folder)
            }
            try entry.folder.create(PrefixStore.metadataName, data: encoded)
            guard try health.bootstrap(in: guest.folder, device: drive.device).kind == .fexLocalInitialized,
                  try Self.same(root, Directory(stateRoot)), try Self.same(listing, Directory(metadataRoot))
            else { throw Failure.unsafeState }
            try verify()
            try guest.publish(as: newID)
            // The guest remains locked even after its final name becomes visible. If the
            // metadata name raced another writer, discard only our own fresh UUID.
            try verify()
            try entry.publish(as: name)
            guest.committed = true
            entry.committed = true
            return copy
        }
        guard let result else { throw FineWineError(tr("runner.fex.health_new")) }
        return result
    }

    private static func same(_ lhs: Directory, _ rhs: Directory) throws -> Bool {
        var a = stat(), b = stat()
        return fstat(lhs.fd, &a) == 0 && fstat(rhs.fd, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private struct Stage {
        let parent, folder: Directory
        var name: String
        var committed = false

        init(in parent: Directory, id: String) throws {
            self.parent = parent
            name = ".fex-duplicate-" + id
            guard mkdirat(parent.fd, name, 0o700) == 0 else { throw Failure.unsafeState }
            folder = try parent.directory(name)
        }

        mutating func publish(as final: String) throws {
            guard try same(folder, parent.directory(name)),
                  renameatx_np(parent.fd, name, parent.fd, final, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.unsafeState
            }
            name = final
        }

        func discard() {
            guard !committed, let current = try? parent.directory(name), (try? same(folder, current)) == true else { return }
            removefileat(parent.fd, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
        }
    }

    private func copyTree(_ name: String, from source: Directory, to target: Directory) throws {
        var info = stat()
        guard fstat(source.fd, &info) == 0 else { throw Failure.unsafeState }
        try copyItem([name], from: source.fd, to: target.fd, device: info.st_dev, directory: true)
    }

    // Always operate on open descriptors. Some Wine-created files under a private
    // home are group-writable, so check owner and device rather than assuming 0600.
    private func copyItem(_ path: [String], from src: Int32, to dst: Int32, device: dev_t, directory: Bool = false) throws {
        var info = stat()
        guard path.count <= 128, let name = path.last,
              fstatat(src, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid(), info.st_dev == device,
              !directory || info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeState }
        if info.st_mode & S_IFMT == S_IFLNK {
            try copyLink(path, name: name, from: src, to: dst)
            return
        }
        let isDir = info.st_mode & S_IFMT == S_IFDIR
        guard isDir || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1),
              info.st_mode & 0o7002 == 0 else { throw Failure.unsafeState }
        let history = path.first == GameFileBackups.folderName
        let key = history && !isDir ? DarwinFEXGameFiles.BackupName(name) : nil
        if let key {
            // Never turn an interrupted editor swap into a valid restore point.
            guard info.st_ino == key.inode else { return }
            guard info.st_mode & 0o022 == 0, info.st_size <= TextFileContents.sizeLimit else { throw Failure.unsafeState }
        }
        let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
        let input = openat(src, name, flags | (isDir ? O_DIRECTORY : 0))
        guard input >= 0 else { throw Failure.unsafeState }
        defer { close(input) }
        var opened = stat()
        guard fstat(input, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == device,
              opened.st_mode == info.st_mode, opened.st_nlink == info.st_nlink else { throw Failure.unsafeState }
        if isDir {
            guard mkdirat(dst, name, 0o700) == 0 else { throw Failure.unsafeState }
            let output = openat(dst, name, flags | O_DIRECTORY)
            guard output >= 0 else { throw Failure.unsafeState }
            defer { close(output) }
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
                if child == "." || child == ".." { continue }
                try copyItem(path + [child], from: input, to: output, device: device)
            }
        } else if clone(input, dst, name) != 0 {
            guard errno == ENOTSUP || errno == EXDEV || errno == ENOSYS else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let output = openat(dst, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            guard output >= 0 else { throw Failure.unsafeState }
            defer { close(output) }
            guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_DATA | COPYFILE_XATTR)) == 0
            else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        if let key {
            var copied = stat()
            guard fstatat(dst, name, &copied, AT_SYMLINK_NOFOLLOW) == 0, copied.st_mode & S_IFMT == S_IFREG,
                  copied.st_dev == device, copied.st_uid == getuid(), copied.st_nlink == 1,
                  copied.st_size == opened.st_size, copied.st_ino != opened.st_ino,
                  renameatx_np(dst, name, dst, key.filename(for: copied.st_ino), UInt32(RENAME_EXCL)) == 0
            else { throw Failure.unsafeState }
        }
        var current = stat()
        guard fstatat(src, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == opened.st_ino,
              current.st_dev == device, current.st_size == opened.st_size,
              current.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else { throw Failure.unsafeState }
    }

    /// Recreate only the two Wine mappings and public system font links. The Mac
    /// never follows Z: (the guest root) or reads the target of any guest link.
    private func copyLink(_ path: [String], name: String, from src: Int32, to dst: Int32) throws {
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
        guard symlinkat(value, dst, name) == 0 else { throw Failure.unsafeState }
    }
}
