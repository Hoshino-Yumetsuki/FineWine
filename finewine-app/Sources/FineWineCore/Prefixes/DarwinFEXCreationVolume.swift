// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Before the first launch there is no UUID directory or runner.owner. Probe only the
/// nearest existing directory of the local state root, never a guest or an adjacent UUID.
struct DarwinFEXCreationVolume {
    private let root: (home: URL, url: URL)?
    private let capacity: (Int32) -> Int64?
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment,
         capacity: @escaping (Int32) -> Int64? = DarwinFEXCreationVolume.availableBytes) {
        root = try? DarwinFEXShaderCaches.stateRoot(environment: environment, home: home, isolated: isolated)
        self.capacity = capacity
    }

    private static func availableBytes(_ fd: Int32) -> Int64? {
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) == 0 else { return nil }
        return DarwinFEXStorage.availableBytes(on: volume)
    }

    func freeBytes(metadataFolder: URL) throws -> Int64 {
        let unsafe = FineWineError(tr("runner.fex.health_untrusted"))
        guard let root, ShaderPreparation.isLocalShaderPath(root.url),
              ShaderPreparation.isLocalShaderPath(metadataFolder),
              let metadata = try? DarwinFEXLocalDirectory.path(metadataFolder) else { throw unsafe }
        // A custom metadata location must not itself create state, even through an alias.
        let parts = metadata.lowercased().split(separator: "/").filter { $0 != "." }
        let folder = "/" + parts.joined(separator: "/") + "/"
        guard !folder.contains("/" + DarwinFEXShaderCaches.statePath.lowercased() + "/") else { throw unsafe }
        let destination = open(metadata, Self.flags)
        if destination >= 0 { close(destination) } else if errno != ENOENT { throw unsafe }

        // SystemVolumes.volume(containing:) follows links while looking for an existing
        // ancestor. Instead keep the directory open all the way through fstatfs. Only
        // ENOENT means a future child will use its parent's volume, including a new DualDev HOME.
        var fd = open("/", Self.flags)
        guard fd >= 0 else { throw unsafe }
        defer { close(fd) }
        let components = root.url.path.split(separator: "/")
        let homeDepth = root.home.path.split(separator: "/").count
        for (index, name) in components.enumerated() {
            let next = openat(fd, String(name), Self.flags)
            if next < 0 && errno == ENOENT { break }
            guard next >= 0 else { throw unsafe }
            close(fd)
            fd = next
            if index + 1 >= homeDepth {
                var info = stat()
                let forbidden: mode_t = index + 1 == components.count ? 0o077 : 0o022
                guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & forbidden == 0 else { throw unsafe }
            }
        }
        var parent = stat()
        guard fstat(fd, &parent) == 0, parent.st_uid == getuid(), parent.st_mode & 0o022 == 0,
              parent.st_mode & 0o300 == 0o300 else { throw unsafe }
        guard let free = capacity(fd), free >= 0 else { throw FineWineError(tr("error.destination_unavailable")) }
        return free
    }
}
