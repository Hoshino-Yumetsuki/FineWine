// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

extension PrefixStore {
    private typealias Placement = DarwinFEXPlacement
    private typealias Directory = DarwinFEXLocalDirectory

    // Unlike a snapshot, a move removes its source. Reject unexpected files in
    // the listing instead of silently discarding them as non-portable artifacts.
    private func checkMoveContents(_ entry: Directory, id: UUID, embedded: Bool) throws {
        func only(_ items: [String], in folder: Directory, renderMarkers: Bool = false) throws {
            let fd = openat(folder.fd, ".", O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw DarwinFEXSnapshot.unsafe }
            guard let listing = fdopendir(fd) else { close(fd); throw DarwinFEXSnapshot.unsafe }
            defer { closedir(listing) }
            while true {
                errno = 0
                guard let row = readdir(listing) else {
                    guard errno == 0 else { throw DarwinFEXSnapshot.unsafe }
                    return
                }
                let count = Int(row.pointee.d_namlen)
                let child = withUnsafeBytes(of: row.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
                guard let child else { throw DarwinFEXSnapshot.unsafe }
                if [".", ".."].contains(child) || items.contains(child) ||
                    (child == ".DS_Store" && row.pointee.d_type == DT_REG) { continue }
                // Only the private, disposable markers recognized by display-identity.py's _marked().
                var info = stat()
                guard renderMarkers, child.range(of: #"\A\.game-[0-9a-f]{32}\.rendered\z"#, options: .regularExpression) != nil,
                      fstatat(folder.fd, child, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_ino == row.pointee.d_ino,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
                      info.st_mode & 0o077 == 0, info.st_size == 0 else { throw DarwinFEXSnapshot.unsafe }
            }
        }
        let components = DarwinFEXShaderCaches.statePath.components(separatedBy: "/")
        try only([Self.metadataName] + DarwinFEXSnapshot.icons + (embedded ? [Placement.marker, components[0]] : []), in: entry)
        guard embedded else { return }
        var dir = entry
        for (index, part) in components.enumerated() {
            dir = try dir.directory(part)
            let next = index + 1
            try only([next < components.count ? components[next] : id.uuidString.lowercased()], in: dir)
        }
        let guest = try dir.directory(id.uuidString.lowercased())
        try only(DarwinFEXSnapshot.guestTrees + ["runner.owner", "exit-code", "runner.sock", "dxmt-cache",
                                                "dxmt-pipelines", "dxmt-recipes"], in: guest, renderMarkers: true)
    }

    func moveFEX(_ prefix: Prefix, to place: PrefixPlace, progress: CopyProgress) throws -> Prefix {
        typealias Archive = DarwinFEXSnapshot
        guard place != prefix.place else { throw FineWineError(tr("move.err_already_there", prefix.name, placeName(place))) }
        guard FEXProgramDraft.supports(prefix.metadata),
              let folder = availableFolders().first(where: { $0.place == place })?.folder,
              ShaderPreparation.isLocalShaderPath(folder), !DarwinFEXDrive.isInState(folder),
              !folder.path.contains(";"), !prefix.directory.lastPathComponent.contains(";") else {
            throw FineWineError(tr("location.err_not_connected", placeName(place)))
        }
        let sourceURL = prefix.directory.deletingLastPathComponent()
        let from = try Directory(sourceURL), to = try Directory(folder)
        guard let volume = drives.volumes.volume(containing: folder), volume.prefixProblem == nil else { throw Archive.unsafe }
        if case .drive(let uuid) = place, volume.uuid != uuid { throw Archive.unsafe }
        let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
        let anchorURL = states.root.appendingPathComponent(prefix.id.uuidString.lowercased(), isDirectory: true)
        let finalName = prefix.directory.lastPathComponent
        let final = folder.appendingPathComponent(finalName, isDirectory: true)
        let reserved = [try Directory.path(prefix.directory), try Directory.path(anchorURL), try Directory.path(final)]
        for a in reserved {
            guard !reserved.contains(where: { $0 != a && ($0.lowercased() + "/").hasPrefix(a.lowercased() + "/") })
            else { throw Archive.unsafe }
        }
        guard try !DarwinFEXDuplicate.same(from, to), try !to.exists(finalName) else {
            throw FineWineError(tr("move.err_exists", placeName(place), finalName))
        }
        return try withSnapshotState(prefix) { current, live, url, verify in
            guard current.metadata == prefix.metadata, try !live.guest.exists(DarwinFEXSnapshotWork.marker) else {
                throw FineWineError(tr("error.destination_unavailable"))
            }
            let anchor = try Directory(anchorURL)
            let embedded = try !DarwinFEXDuplicate.same(anchor, live.guest)
            // withSnapshotState holds the live guest flock, which on the first
            // move is already the local anchor. Later moves must take both.
            guard (!embedded || flock(anchor.fd, LOCK_EX | LOCK_NB) == 0),
                  flock(live.entry.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
            defer { _ = flock(live.entry.fd, LOCK_UN); if embedded { _ = flock(anchor.fd, LOCK_UN) } }
            try live.bootstrap()
            try checkMoveContents(live.entry, id: current.id, embedded: embedded)
            let before = try live.entry.read(Self.metadataName, limit: 16 << 20)
            let original = try live.fingerprints(progress: progress, contents: false)
            let sizes = try live.measure(progress: progress)
            var moved = current
            moved.directory = final
            moved.place = place
            moved.metadata.settings.keepFEXDownloadsInPrefix = true
            moved.metadata.appliedSettings?.keepFEXDownloadsInPrefix = true
            let settings = try Self.encoder.encode(moved.metadata)
            let total = try Archive.Trees.total(sizes, settings: settings)
            if !sameVolume(url, folder) || !sameVolume(current.directory, folder) {
                try checkSpace(for: total, in: folder, place: place)
            }
            try progress.checkFEXCancellation()
            let bytes = total - Int64(settings.count)
            let digests: [String: Data]
            do {
                progress.beginVerification(bytes)
                defer { progress.endVerification() }
                digests = try live.fingerprints(progress: progress, contents: true)
            }
            let token = UUID()
            var stage = try Archive.Stage(in: to, id: token.uuidString.lowercased())
            defer { stage.discard() }
            let guest = try Placement.guest(in: stage.folder, id: current.id, create: true)
            guard flock(stage.folder.fd, LOCK_EX | LOCK_NB) == 0, flock(guest.fd, LOCK_EX | LOCK_NB) == 0 else {
                throw DarwinFEXShaderCaches.Failure.busy
            }
            defer { _ = flock(guest.fd, LOCK_UN); _ = flock(stage.folder.fd, LOCK_UN) }
            let receipt = try Placement.receipt(id: current.id, entry: stage.folder, state: guest)
            try stage.folder.create(Placement.marker, data: receipt)
            try guest.create("runner.owner", data: receipt)
            try verify()
            let tx = try DarwinFEXMoveTransaction.begin(current, anchor: anchor, source: from, live: live,
                                                        target: stage, token: token, next: receipt,
                                                        digests: digests, settings: settings)
            stage.committed = true // the persistent journal now owns both names
            do {
                let output = Archive.Trees(guest: guest, entry: stage.folder)
                try live.copy(into: output, settings: settings, sizes: sizes, progress: progress)
                progress.beginVerification(bytes)
                defer { progress.endVerification() }
                guard try output.fingerprints(progress: progress, contents: true) == digests,
                      try output.measure(progress: progress) == sizes,
                      try live.fingerprints(progress: progress, contents: false) == original,
                      try live.entry.read(Self.metadataName, limit: 16 << 20) == before,
                      try output.entry.read(Self.metadataName, limit: 16 << 20) == settings,
                      try DarwinFEXDuplicate.same(from, Directory(sourceURL)), try DarwinFEXDuplicate.same(to, Directory(folder)),
                      try DarwinFEXDuplicate.same(anchor, Directory(anchorURL)), try DarwinFEXDuplicate.same(live.guest, Directory(url)),
                      drives.prefixesFolder(for: place)?.path == folder.path else { throw Archive.unsafe }
                try checkMoveContents(live.entry, id: current.id, embedded: embedded)
                try progress.checkFEXCancellation()
                try tx.hideOriginal()
                try tx.publish()
                try tx.commit()
            } catch {
                try tx.finish()
                throw error
            }
            try tx.finish(verified: digests)
            return moved
        }
    }
}
