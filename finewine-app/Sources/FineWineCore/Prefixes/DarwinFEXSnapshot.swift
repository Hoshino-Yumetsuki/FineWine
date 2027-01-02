// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation

/// The listing, the immutable archive and the live UUID tree are three distinct
/// things. Never infer the kind of an archive from its listing or the current prefix.
struct DarwinFEXSnapshot {
    typealias Directory = DarwinFEXLocalDirectory
    typealias Stage = DarwinFEXDuplicate.Stage
    static let payload = "FEX"
    static let sentinel = ".finewine-snapshot"
    static let guestTrees = ["home", GameFileBackups.folderName]
    static let icons = [PrefixService.runnerIconsFolder, DarwinFEXProgramIcon.pictures]
    static var incomplete: FineWineError { FineWineError(tr("snapshot.fex_incomplete")) }
    static var unsafe: FineWineError { FineWineError(tr("runner.fex.health_untrusted")) }

    struct Manifest: Codable, Equatable {
        let version: Int
        let snapshotID, prefixID: UUID
        let metadataDigest: Data
        let sizes: [String: Int64]
        let digests: [String: Data]
    }

    struct Trees {
        let guest, entry: Directory
        // Only filter the locked live source. A v1 manifest or interrupted move
        // can already commit to Mesa files, so verify copied trees in full.
        var liveGuest = false

        func root(for name: String) -> Directory {
            guestTrees.contains(name) ? guest : entry
        }

        func bootstrap() throws {
            let finding = try DarwinFEXHealth().bootstrap(in: guest, device: guest.device())
            guard finding.kind == .fexLocalInitialized else { throw FineWineError(finding.detail) }
        }

        /// Only the private guest and committed editor history travel with C:.
        /// Sockets, runtime sources, GPU caches and Mac folder grants are not state.
        func measure(progress: CopyProgress, archive: Bool = false) throws -> [String: Int64] {
            let tree = DarwinFEXTreeCopy(progress: progress, archive: archive, liveGuest: liveGuest)
            var sizes: [String: Int64] = [:]
            for name in guestTrees + icons where try root(for: name).exists(name) {
                sizes[name] = try tree.measureTree(name, from: root(for: name)).bytes
            }
            guard sizes["home"] != nil else { throw incomplete }
            return sizes
        }

        // Portable checksums travel in the manifest. The cheaper local identities
        // catch concurrent edits without reading multi-gigabyte game files again.
        func fingerprints(progress: CopyProgress, contents: Bool, archive: Bool = false) throws -> [String: Data] {
            let tree = DarwinFEXTreeCopy(progress: progress, archive: archive, liveGuest: liveGuest)
            var result: [String: Data] = [:]
            for name in guestTrees + icons where try root(for: name).exists(name) {
                result[name] = try tree.fingerprint(name, from: root(for: name), contents: contents)
            }
            return result
        }

        func copy(into output: Trees, settings: Data, sizes: [String: Int64], progress: CopyProgress,
                  archive: Bool = false) throws {
            let tree = DarwinFEXTreeCopy(progress: progress, archive: archive, liveGuest: liveGuest)
            let total = try Self.total(sizes, settings: settings)
            progress.beginStage(total)
            for name in guestTrees + icons {
                let source = root(for: name)
                guard try source.exists(name) == (sizes[name] != nil) else { throw incomplete }
                guard let size = sizes[name] else { continue }
                let before = progress.copiedBytes
                try tree.copyTree(name, from: source, to: output.root(for: name))
                guard progress.copiedBytes - before == size else { throw incomplete }
            }
            try output.entry.create(PrefixStore.metadataName, data: settings)
            progress.finishFile(Int64(settings.count))
            try output.bootstrap()
            try progress.checkFEXCancellation()
        }

        static func total(_ sizes: [String: Int64], settings: Data) throws -> Int64 {
            try sizes.values.reduce(Int64(settings.count)) { sum, size in
                guard size >= 0, size <= Int64.max - PrefixStore.copyMargin - sum else { throw incomplete }
                return sum + size
            }
        }
    }

    let prefix: Prefix
    let trees: Trees
    let archive: Directory // hold the shared lock until publication
    let manifest: Manifest

    static func open(_ snapshot: PrefixSnapshot, store: PrefixStore) throws -> Self {
        do {
            let archive = try store.checkedSnapshotFolder(snapshot, exclusive: false)
            let guest = try archive.directory(payload), entry = try archive.directory(PrefixStore.snapshotContentsName)
            let stamp = try guest.read("manifest.json", limit: 16 << 10)
            let manifest = try JSONDecoder().decode(Manifest.self, from: stamp)
            let data = try entry.read(PrefixStore.metadataName, limit: 16 << 20)
            let metadata = try PrefixStore.decoder.decode(PrefixMetadata.self, from: data)
            guard manifest.version == 1, manifest.snapshotID == snapshot.id, manifest.prefixID == snapshot.prefixID,
                  metadata.id == snapshot.prefixID, FEXProgramDraft.supports(metadata),
                  manifest.metadataDigest == Data(SHA256.hash(data: data)),
                  try entry.read(sentinel, limit: 64) == Data(snapshot.id.uuidString.utf8),
                  try !guest.exists("runner.owner"), try !entry.exists("runner.owner"),
                  try guest.device() == archive.device(), try entry.device() == archive.device(),
                  Set(manifest.sizes.keys).isSubset(of: guestTrees + icons), manifest.sizes["home"] != nil,
                  Set(manifest.digests.keys) == Set(manifest.sizes.keys), manifest.digests.values.allSatisfy({ $0.count == 32 }),
                  try Trees.total(manifest.sizes, settings: data) == snapshot.bytes else { throw incomplete }
            for name in ["drive_c", "dosdevices", "system.reg"] where try entry.exists(name) { throw incomplete }
            let trees = Trees(guest: guest, entry: entry)
            for name in guestTrees + icons where try trees.root(for: name).exists(name) != (manifest.sizes[name] != nil) {
                throw incomplete
            }
            try trees.bootstrap()
            return Self(prefix: Prefix(metadata: metadata, directory: snapshot.contents, place: snapshot.place),
                        trees: trees, archive: archive, manifest: manifest)
        } catch let error as FineWineError { throw error }
        catch { throw incomplete }
    }

    func verify(_ snapshot: PrefixSnapshot, store: PrefixStore) throws {
        let other = try Self.open(snapshot, store: store)
        guard other.manifest == manifest, try DarwinFEXDuplicate.same(archive, other.archive),
              try DarwinFEXDuplicate.same(trees.guest, other.trees.guest),
              try DarwinFEXDuplicate.same(trees.entry, other.trees.entry) else { throw Self.incomplete }
    }
}

extension DarwinFEXLocalDirectory {
    /// Open a known container location. Only create missing children under verified
    /// ancestors; a symlink or an unsafe existing folder is never an invitation to mkdir.
    static func ensure(_ url: URL) throws -> DarwinFEXLocalDirectory {
        if let existing = try? Self(url) { return existing }
        let parent = url.deletingLastPathComponent()
        var info = stat()
        guard parent.path != url.path, lstat(try path(url), &info) != 0, errno == ENOENT else { throw Failure.unsafe }
        return try ensure(parent).directory(url.lastPathComponent, create: true)
    }

    func device(requirePrivate: Bool = false) throws -> dev_t {
        var info = stat(), volume = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, !requirePrivate || info.st_mode & 0o077 == 0 else {
            throw Failure.unsafe
        }
        return info.st_dev
    }
}

extension PrefixStore {
    /// An archive is exactly two plain child directories below a configured root.
    /// Do not accept a hand-edited header as authority to restore from or delete a path.
    func checkedSnapshotFolder(_ snapshot: PrefixSnapshot, exclusive: Bool) throws -> DarwinFEXLocalDirectory {
        let group = snapshot.directory.deletingLastPathComponent()
        guard let root = snapshotsFolder(for: snapshot.place),
              snapshot.place == .thisMac || availableFolders().contains(where: { $0.place == snapshot.place }),
              try DarwinFEXLocalDirectory.path(group.deletingLastPathComponent()) == DarwinFEXLocalDirectory.path(root),
              !group.lastPathComponent.hasPrefix("."), !snapshot.directory.lastPathComponent.hasPrefix(".") else {
            throw FineWineError(tr("snapshot.err_outside"))
        }
        let folder = try DarwinFEXLocalDirectory(snapshot.directory)
        guard flock(folder.fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            throw FineWineError(tr("runner.fex.busy"))
        }
        let data = try folder.read(Self.snapshotInfoName, limit: 1 << 20)
        let header = try Self.snapshotDecoder.decode(PrefixSnapshot.self, from: data)
        guard header.id == snapshot.id, header.prefixID == snapshot.prefixID, header.bytes == snapshot.bytes else {
            throw FineWineError(tr("snapshot.err_damaged"))
        }
        return folder
    }

    func fexSnapshotOperation<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch DarwinFEXShaderCaches.Failure.busy { throw FineWineError(tr("runner.fex.busy")) }
        catch let error as FineWineError { throw error }
        catch let error as POSIXError { throw FineWineError(error.localizedDescription) }
        catch { throw DarwinFEXSnapshot.unsafe }
    }

    func withSnapshotState<T>(_ prefix: Prefix, _ body: (Prefix, DarwinFEXSnapshot.Trees, URL, () throws -> Void) throws -> T) throws -> T {
        let parent = prefix.directory.deletingLastPathComponent().standardizedFileURL.path
        guard FEXProgramDraft.supports(prefix.metadata), !prefix.directory.lastPathComponent.hasPrefix("."),
              availableFolders().contains(where: { $0.place == prefix.place && $0.folder.standardizedFileURL.path == parent })
        else { throw FineWineError(tr("runner.fex.health_conflict")) }
        let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
        let result = try states.withState(id: prefix.id, directory: prefix.directory, exclusive: true) { fd, url, data, verify -> T in
            let (state, _) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
            let entry = try DarwinFEXLocalDirectory(prefix.directory)
            var current = prefix
            current.metadata = try Self.decoder.decode(PrefixMetadata.self, from: data)
            let trees = DarwinFEXSnapshot.Trees(guest: state, entry: entry, liveGuest: true)
            return try withoutActuallyEscaping(verify) { check in
                try body(current, trees, url) {
                    try check()
                    guard try DarwinFEXDuplicate.same(entry, DarwinFEXLocalDirectory(current.directory)) else {
                        throw DarwinFEXSnapshot.unsafe
                    }
                }
            }
        }
        guard let result else { throw FineWineError(tr("runner.fex.health_new")) }
        return result
    }

    func takeFEXSnapshot(of prefix: Prefix, note: String, on place: PrefixPlace, progress: CopyProgress) throws -> PrefixSnapshot {
        try fexSnapshotOperation {
            try withSnapshotState(prefix) { current, trees, url, verify in
                try saveFEXSnapshot(of: current, trees: trees, stateURL: url, note: note, on: place, progress: progress, verify: verify)
            }
        }
    }

    func saveFEXSnapshot(of prefix: Prefix, trees: DarwinFEXSnapshot.Trees, stateURL: URL, note: String,
                         on place: PrefixPlace, progress: CopyProgress, verify: () throws -> Void) throws -> PrefixSnapshot {
        typealias Archive = DarwinFEXSnapshot
        guard let root = snapshotsFolder(for: place), place == .thisMac || availableFolders().contains(where: { $0.place == place }),
              !DarwinFEXDrive.isInState(root) else { throw FineWineError(tr("location.err_not_connected", placeName(place))) }
        try progress.checkFEXCancellation()
        try trees.bootstrap()
        var portable = prefix.metadata
        portable.settings.keepFEXDownloadsInPrefix = true
        portable.appliedSettings?.keepFEXDownloadsInPrefix = true
        for index in portable.programs.indices { portable.programs[index].shortcutPath = nil }
        let data = try Self.encoder.encode(portable)
        let original = try trees.fingerprints(progress: progress, contents: false)
        let sizes = try trees.measure(progress: progress)
        let total = try Archive.Trees.total(sizes, settings: data)
        let groupURL = root.appendingPathComponent(prefix.directory.lastPathComponent, isDirectory: true)
        let group = try Archive.Directory.ensure(root).directory(prefix.directory.lastPathComponent, create: true)
        let created = Self.now()
        let name = try Self.snapshotName(at: created, exists: group.exists)
        var snapshot = PrefixSnapshot(prefixID: prefix.id, prefixName: prefix.name,
                                      note: note.trimmingCharacters(in: .whitespacesAndNewlines), createdAt: created, bytes: total)
        let info = try Self.snapshotEncoder.encode(snapshot)
        guard info.count <= 1 << 20, data.count <= 16 << 20 else { throw Archive.incomplete }
        // A large local game can be cloned even if its few icons have to travel
        // from an external volume. Charge the destination for the crossing trees.
        if !sameVolume(stateURL, groupURL) {
            try checkSpace(for: total, in: groupURL, place: place)
        } else if !sameVolume(prefix.directory, groupURL) {
            let entryBytes = Archive.icons.compactMap { sizes[$0] }.reduce(Int64(data.count), +)
            try checkSpace(for: entryBytes, in: groupURL, place: place)
        }
        var stage = try Archive.Stage(in: group, id: snapshot.id.uuidString.lowercased())
        defer { stage.discard() }
        try DarwinFEXSnapshotWork.record(.archive, token: snapshot.id, entry: stage)
        let destination = Archive.Trees(guest: try stage.folder.directory(Archive.payload, create: true),
                                        entry: try stage.folder.directory(Self.snapshotContentsName, create: true))
        try destination.entry.create(Archive.sentinel, data: Data(snapshot.id.uuidString.utf8))
        try trees.copy(into: destination, settings: data, sizes: sizes, progress: progress)
        let digests: [String: Data]
        do {
            progress.beginVerification(sizes.values.reduce(0, +))
            defer { progress.endVerification() }
            digests = try destination.fingerprints(progress: progress, contents: true)
        }
        guard Set(digests.keys) == Set(sizes.keys), try trees.fingerprints(progress: progress, contents: false) == original else {
            throw FineWineError(tr("editor.changed_title"))
        }
        let manifest = Archive.Manifest(version: 1, snapshotID: snapshot.id, prefixID: prefix.id,
                                        metadataDigest: Data(SHA256.hash(data: data)), sizes: sizes, digests: digests)
        try destination.guest.create("manifest.json", data: JSONEncoder().encode(manifest))
        try stage.folder.create(Self.snapshotInfoName, data: info)
        try verify()
        try progress.checkFEXCancellation()
        guard try DarwinFEXDuplicate.same(group, Archive.Directory(groupURL)) else { throw Archive.unsafe }
        try stage.publish(as: name)
        stage.committed = true
        DarwinFEXSnapshotWork.clear(stage.folder)
        snapshot.directory = groupURL.appendingPathComponent(name, isDirectory: true)
        snapshot.place = place
        snapshot.isFEXSnapshot = true
        return snapshot
    }
}
