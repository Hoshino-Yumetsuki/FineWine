// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin

enum DarwinFEXSnapshotDownloads {
    private static var conflict: FineWineError { FineWineError(tr("snapshot.fex_downloads_conflict")) }

    static func validate(_ guest: DarwinFEXLocalDirectory, for prefix: Prefix) throws {
        guard DarwinFEXDownloads.isShared(in: prefix) else { return }

        // run-fex can shadow only a missing or empty guest directory. Never open the Mac folder.
        let fd = openat(guest.fd, "home/prefix/drive_c/users/user/Downloads",
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw conflict
        }
        guard let stream = fdopendir(fd) else { close(fd); throw conflict }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw conflict }
                return
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(count), as: UTF8.self) }
            guard name == "." || name == ".." else { throw conflict }
        }
    }
}
