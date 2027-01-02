// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Physical lookup under a live supervisor claim, not a second lock on the
/// metadata folder. Each request has one enumeration budget, including alias checks.
struct DarwinFEXLaunchLookup {
    private static let unsafe = DarwinFEXLocalDirectory.Failure.unsafe
    let drive: DarwinFEXDrive.LockedDrive
    private var entriesLeft: Int

    init(drive: DarwinFEXDrive.LockedDrive, limit: Int) {
        self.drive = drive
        self.entriesLeft = limit
    }

    init(stateFD: Int32, limit: Int, requireBootstrap: Bool) throws {
        let url = try Self.lockedURL(stateFD)
        let (state, drive) = try DarwinFEXDrive.openLocked(stateFD: stateFD, url: url)
        // claim() already authenticated the owner against the listing. Never
        // interpret runner.owner as a host path, including on a moved guest.
        var owner = stat()
        guard try state.device(requirePrivate: true) == drive.device,
              try !state.exists(DarwinFEXRestoreTransaction.marker), try !state.exists(DarwinFEXPlacement.journal),
              fstatat(state.fd, "runner.owner", &owner, AT_SYMLINK_NOFOLLOW) == 0,
              owner.st_mode & S_IFMT == S_IFREG, owner.st_mode & 0o077 == 0, owner.st_dev == drive.device,
              owner.st_uid == getuid(), owner.st_nlink == 1, (1...4096).contains(owner.st_size),
              try !requireBootstrap || (DarwinFEXHealth(environment: [:], home: url, isolated: false)
                .bootstrap(in: state, device: drive.device).kind == .fexLocalInitialized) else { throw Self.unsafe }
        self.init(drive: drive, limit: limit)
    }

    private static func lockedURL(_ fd: Int32) throws -> URL {
        // A fresh description must be blocked even for a shared lock. Retaking
        // EX on the inherited description must succeed. Never unlock the parent.
        guard fd >= 3 else { throw unsafe }
        let probe = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard probe >= 0 else { throw unsafe }
        defer { close(probe) }
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var volume = statfs()
        guard flock(probe, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK,
              flock(fd, LOCK_EX | LOCK_NB) == 0, fstatfs(fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL | MNT_IGNORE_OWNERSHIP | MNT_EXPORTED) == UInt32(MNT_LOCAL),
              fcntl(fd, F_GETPATH, &bytes) == 0, let path = String(validatingCString: bytes) else { throw unsafe }
        // openLocked compares this re-opened directory's device and inode to fd.
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard UUID(uuidString: url.lastPathComponent) != nil, ShaderPreparation.isLocalShaderPath(url),
              try url.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal == true else { throw unsafe }
        return url
    }

    /// Enumerate the entire parent even after an exact hit: a second spelling
    /// (including a trailing-dot/space alias) makes the Windows lookup ambiguous.
    mutating func unique(_ wanted: String, in parent: DarwinFEXLocalDirectory) throws -> (String, ino_t) {
        let fd = openat(parent.fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Self.unsafe }
        guard let stream = fdopendir(fd) else { close(fd); throw Self.unsafe }
        defer { closedir(stream) }
        var match: (String, ino_t)?
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, let match else { throw Self.unsafe }
                return match
            }
            guard entriesLeft > 0 else { throw Self.unsafe }
            entriesLeft -= 1
            let length = Int(entry.pointee.d_namlen)
            let raw = withUnsafeBytes(of: &entry.pointee.d_name) { String(validating: $0.prefix(length), as: UTF8.self) }
            guard let raw else { throw Self.unsafe }
            var name = raw
            while name.last == "." || name.last == " " { name.removeLast() }
            guard name.caseInsensitiveCompare(wanted) == .orderedSame else { continue }
            // Full Unicode case folding can conflate distinct Windows names (ß and ss).
            guard match == nil, name == raw, length <= 255, name.lowercased() == wanted.lowercased() else { throw Self.unsafe }
            match = (raw, entry.pointee.d_ino)
        }
    }
}
