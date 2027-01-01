// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

extension PrefixStore {
    /// Holding an archive lock does not require the original UUID to still exist.
    /// The directory handle is also the lock against simultaneous deletion.
    private func checkedFEXArchive(_ snapshot: PrefixSnapshot, progress: CopyProgress) throws
        -> (DarwinFEXSnapshot, [String: Data]) {
        let archive = try DarwinFEXSnapshot.open(snapshot, store: self)
        try progress.checkFEXCancellation()
        // Pin the file identities before (not after) verification. An archive can
        // also be edited outside FineWine while we stream large guest files.
        progress.beginVerification(archive.manifest.sizes.values.reduce(0, +))
        defer { progress.endVerification() }
        let original = try archive.trees.fingerprints(progress: progress, contents: false, archive: true)
        guard try archive.trees.measure(progress: progress, archive: true) == archive.manifest.sizes,
              try archive.trees.fingerprints(progress: progress, contents: true, archive: true) == archive.manifest.digests else {
            throw DarwinFEXSnapshot.incomplete
        }
        return (archive, original)
    }

    private func checkFEXRestoreSpace(_ snapshot: PrefixSnapshot, archive: DarwinFEXSnapshot, state: URL,
                                      metadata: URL, place: PrefixPlace) throws {
        if !sameVolume(snapshot.directory, state) {
            try checkSpace(for: snapshot.bytes, in: state, place: .thisMac)
        }
        if !sameVolume(snapshot.directory, metadata), !sameVolume(state, metadata) {
            let icons = DarwinFEXSnapshot.icons.compactMap { archive.manifest.sizes[$0] }.reduce(0, +)
            try checkSpace(for: icons, in: metadata, place: place)
        }
    }

    func restoreNewFEXSnapshot(_ snapshot: PrefixSnapshot, name: String, place: PrefixPlace, folder: URL,
                               progress: CopyProgress) throws -> Prefix {
        typealias Archive = DarwinFEXSnapshot
        return try fexSnapshotOperation {
            let (archive, original) = try checkedFEXArchive(snapshot, progress: progress)
            let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
            guard !DarwinFEXDrive.isInState(folder), ShaderPreparation.isLocalShaderPath(folder),
                  ShaderPreparation.isLocalShaderPath(states.root) else { throw Archive.unsafe }
            var copy = Self.copyIdentity(of: archive.prefix, as: name)
            copy.metadata.settings.keepFEXDownloadsInPrefix = true
            copy.metadata.appliedSettings?.keepFEXDownloadsInPrefix = true
            copy.place = place
            let final = Self.folderName(for: name, id: copy.id)
            copy.directory = folder.appendingPathComponent(final, isDirectory: true)
            let uuid = copy.id.uuidString.lowercased()
            let root = try Archive.Directory.ensure(states.root), listing = try Archive.Directory.ensure(folder)
            _ = try root.device(requirePrivate: true)
            _ = try listing.device()
            guard try !root.exists(uuid), try !listing.exists(final) else { throw Archive.unsafe }
            try checkFEXRestoreSpace(snapshot, archive: archive, state: states.root, metadata: folder, place: place)
            var guest = try Archive.Stage(in: root, id: uuid)
            defer { guest.discard() }
            var entry = try Archive.Stage(in: listing, id: uuid)
            defer { entry.discard() }
            guard flock(guest.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
            try guest.folder.create("runner.owner", data: Data(try Archive.Directory.path(copy.directory).utf8))
            try DarwinFEXSnapshotWork.record(.newPrefix, token: copy.id, entry: entry, guest: guest)
            let output = Archive.Trees(guest: guest.folder, entry: entry.folder)
            try archive.trees.copy(into: output, settings: Self.encoder.encode(copy.metadata),
                                   sizes: archive.manifest.sizes, progress: progress, archive: true)
            try archive.verify(snapshot, store: self)
            guard try archive.trees.fingerprints(progress: progress, contents: false, archive: true) == original,
                  try DarwinFEXDuplicate.same(root, Archive.Directory(states.root)),
                  try DarwinFEXDuplicate.same(listing, Archive.Directory(folder)) else { throw Archive.unsafe }
            try progress.checkFEXCancellation()
            try guest.publish(as: uuid)
            try entry.publish(as: final)
            guest.committed = true
            entry.committed = true
            DarwinFEXSnapshotWork.clear(entry.folder)
            DarwinFEXSnapshotWork.clear(guest.folder)
            return copy
        }
    }

    func restoreFEXSnapshot(_ snapshot: PrefixSnapshot, over prefix: Prefix, keepingCurrent: Bool,
                            progress: CopyProgress, stage: (@Sendable (String) -> Void)? = nil,
                            shortcut: ((UUID) -> String?)? = nil) throws -> (prefix: Prefix, kept: PrefixSnapshot?) {
        typealias Archive = DarwinFEXSnapshot
        guard snapshot.prefixID == prefix.id else { throw FineWineError(tr("snapshot.err_other_prefix")) }
        return try fexSnapshotOperation {
            return try withSnapshotState(prefix) { current, live, url, verify in
                let (archive, original) = try checkedFEXArchive(snapshot, progress: progress)
                try DarwinFEXSnapshotDownloads.validate(archive.trees.guest, for: current)
                let liveBefore = try live.fingerprints(progress: progress, contents: false)
                var restored = current
                restored.metadata = archive.prefix.metadata
                // These properties belong to the local container, not to its backup.
                restored.metadata.name = current.name
                restored.metadata.tagIDs = current.metadata.tagIDs
                restored.metadata.steamAppID = current.metadata.steamAppID
                restored.metadata.settings.preserveFEXFolders(from: current.metadata.settings)
                restored.metadata.appliedSettings?.preserveFEXFolders(from: current.metadata.settings)
                for index in restored.metadata.programs.indices {
                    let id = restored.metadata.programs[index].id
                    if let shortcut { restored.metadata.programs[index].shortcutPath = shortcut(id) }
                    else { restored.metadata.programs[index].shortcutPath = current.program(id: id)?.shortcutPath }
                }
                let settings = try Self.encoder.encode(restored.metadata)
                guard settings.count <= 16 << 20 else { throw Archive.unsafe }
                var kept: PrefixSnapshot?
                if keepingCurrent {
                    stage?(tr("snapshot.stage_keeping"))
                    kept = try saveFEXSnapshot(of: current, trees: live, stateURL: url, note: tr("snapshot.note_before_restore"),
                                               on: snapshot.place, progress: progress, verify: verify)
                }
                stage?(tr("snapshot.stage_restoring"))
                try progress.checkFEXCancellation()
                try checkFEXRestoreSpace(snapshot, archive: archive, state: url, metadata: current.directory, place: current.place)
                let token = UUID(), key = token.uuidString.lowercased()
                let guest = try Archive.Stage(in: live.guest, id: key)
                var tracked = false
                defer {
                    if tracked { try? DarwinFEXSnapshotWork.cleanReplacement(live) }
                    else { guest.discard() }
                }
                let entry = try Archive.Stage(in: live.entry, id: key)
                defer { if !tracked { entry.discard() } }
                try DarwinFEXSnapshotWork.record(.replacement, token: token, entry: entry, guest: guest)
                tracked = true
                let output = Archive.Trees(guest: guest.folder, entry: entry.folder)
                try archive.trees.copy(into: output, settings: settings, sizes: archive.manifest.sizes, progress: progress, archive: true)
                try archive.verify(snapshot, store: self)
                guard try archive.trees.fingerprints(progress: progress, contents: false, archive: true) == original,
                      try live.fingerprints(progress: progress, contents: false) == liveBefore else {
                    throw FineWineError(tr("editor.changed_title"))
                }
                try DarwinFEXSnapshotDownloads.validate(output.guest, for: current)
                try progress.checkFEXCancellation()
                // Ordinary tag and rename writes use this second lock, not the runner lock.
                guard flock(live.entry.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
                defer { _ = flock(live.entry.fd, LOCK_UN) }
                try verify()
                let transaction = try DarwinFEXRestoreTransaction.begin(id: current.id, token: token, live: live, staged: output)
                try transaction.commit(verify: {
                    try progress.checkFEXCancellation()
                    try verify()
                }, verifyResult: {
                    try live.bootstrap()
                    guard try DarwinFEXDuplicate.same(live.guest, Archive.Directory(url)),
                          try DarwinFEXDuplicate.same(live.entry, Archive.Directory(current.directory)),
                          try live.entry.read(Self.metadataName, limit: 16 << 20) == settings,
                          try live.guest.read("runner.owner", limit: 4096) == DarwinFEXPlacement.resolve(
                            id: current.id, entry: current.directory, root: (fexSnapshotStates ?? DarwinFEXShaderCaches()).root).owner
                    else { throw Archive.unsafe }
                })
                return (restored, kept)
            }
        }
    }

    func recoverFEXRestore(of prefix: Prefix) throws {
        let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
        _ = try states.withState(id: prefix.id, directory: prefix.directory, exclusive: true, recoveringRestore: true) {
            fd, url, _, verify in
            let state = try DarwinFEXLocalDirectory(url)
            let pending = try state.exists(DarwinFEXRestoreTransaction.marker)
            guard try pending || state.exists(DarwinFEXSnapshotWork.marker) else { return }
            let entry = try DarwinFEXLocalDirectory(prefix.directory)
            var locked = stat(), actual = stat()
            guard fstat(fd, &locked) == 0, fstat(state.fd, &actual) == 0,
                  locked.st_dev == actual.st_dev, locked.st_ino == actual.st_ino else { throw DarwinFEXSnapshot.unsafe }
            guard flock(entry.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
            defer { _ = flock(entry.fd, LOCK_UN) }
            try verify()
            let live = DarwinFEXSnapshot.Trees(guest: state, entry: entry)
            if pending { try DarwinFEXRestoreTransaction.recover(id: prefix.id, live: live) }
            try DarwinFEXSnapshotWork.cleanReplacement(live)
        }
    }
}
