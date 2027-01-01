// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation

/// An external disk can vanish between any two renames. The UUID anchor always
/// remains on this Mac. Its owner record is the commit point; all other steps
/// can be replayed by identity, without opening a pathname supplied by a journal.
struct DarwinFEXMoveTransaction {
    typealias Directory = DarwinFEXLocalDirectory
    typealias Placement = DarwinFEXPlacement
    typealias Identity = Placement.Identity
    struct Record: Codable, Equatable {
        let id, token: UUID
        let name: String
        let anchor, from, to, original, staged: Identity
        let previous, next: Data
        let localTrees: [String: Identity]
        // A legacy journal can still be rolled back, but never authorizes deletion after commit.
        let digests: [String: Data]?
        let metadataDigest: Data?
    }

    let anchor, from, to: Directory
    let record: Record
    private var aside: String { ".fex-move-old-" + record.token.uuidString.lowercased() }
    private var stage: String { DarwinFEXDuplicate.Stage.stagingName(record.token.uuidString.lowercased()) }
    private var swap: String { ".fex-move-owner-" + record.token.uuidString.lowercased() }
    private static var interrupted: FineWineError { FineWineError(tr("snapshot.fex_interrupted")) }

    static func begin(_ current: Prefix, anchor: Directory, source: Directory, live: DarwinFEXSnapshot.Trees,
                      target: DarwinFEXDuplicate.Stage, token: UUID, next: Data,
                      digests: [String: Data], settings: Data) throws -> Self {
        var originals: [String: Identity] = [:]
        if try DarwinFEXDuplicate.same(anchor, live.guest) {
            for name in DarwinFEXSnapshot.guestTrees where try anchor.exists(name) {
                originals[name] = try Identity(anchor.directory(name))
            }
        }
        let record = try Record(id: current.id, token: token, name: current.directory.lastPathComponent,
                                anchor: Identity(anchor), from: Identity(source), to: Identity(target.parent),
                                original: Identity(live.entry), staged: Identity(target.folder),
                                previous: anchor.read("runner.owner", limit: 4096), next: next, localTrees: originals,
                                digests: digests, metadataDigest: Data(SHA256.hash(data: settings)))
        let tx = Self(anchor: anchor, from: source, to: target.parent, record: record)
        guard record.previous != next, target.name == tx.stage, try !source.exists(tx.aside),
              try !target.parent.exists(record.name), try !anchor.exists(Placement.journal) else { throw interrupted }
        let temp = tx.swap + ".tmp"
        try anchor.create(temp, data: JSONEncoder().encode(record))
        defer { _ = unlinkat(anchor.fd, temp, 0) }
        try tx.sync(temp)
        guard renameatx_np(anchor.fd, temp, anchor.fd, Placement.journal, UInt32(RENAME_EXCL)) == 0,
              fcntl(anchor.fd, F_FULLFSYNC) == 0 else { throw interrupted }
        return tx
    }

    private func sync(_ name: String) throws {
        let fd = openat(anchor.fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.interrupted }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw Self.interrupted }
    }

    private static func read(_ anchor: Directory) throws -> Record {
        try JSONDecoder().decode(Record.self, from: anchor.read(Placement.journal, limit: 16 << 10))
    }

    private func check() throws {
        guard !record.name.isEmpty, !record.name.hasPrefix("."), !record.name.contains("/"), !record.name.utf8.contains(0),
              record.from != record.to, record.original != record.staged, record.previous != record.next,
              record.original.volume == record.from.volume, record.staged.volume == record.to.volume,
              Set(record.localTrees.keys).isSubset(of: DarwinFEXSnapshot.guestTrees),
              try Identity(anchor) == record.anchor, try Identity(from) == record.from, try Identity(to) == record.to,
              try Self.read(anchor) == record else { throw Self.interrupted }
    }

    private func rename(_ old: String, _ new: String, in parent: Directory, matching id: Identity) throws {
        guard try Identity(parent.directory(old)) == id,
              renameatx_np(parent.fd, old, parent.fd, new, UInt32(RENAME_EXCL)) == 0,
              try Identity(parent.directory(new)) == id, fcntl(parent.fd, F_FULLFSYNC) == 0 else { throw Self.interrupted }
    }

    func hideOriginal() throws {
        try check()
        try rename(record.name, aside, in: from, matching: record.original)
    }

    func publish() throws {
        try check()
        try rename(stage, record.name, in: to, matching: record.staged)
    }

    @discardableResult
    private func verifyPublished() throws -> DarwinFEXSnapshot.Trees {
        let entry = try to.directory(record.name)
        let guest = try Placement.guest(in: entry, id: record.id)
        let settings = try entry.read(PrefixStore.metadataName, limit: 16 << 20)
        guard try Identity(entry) == record.staged,
              try Placement.receipt(id: record.id, entry: entry, state: guest) == record.next,
              try entry.read(Placement.marker, limit: 256) == record.next,
              try guest.read("runner.owner", limit: 256) == record.next,
              try PrefixStore.decoder.decode(PrefixMetadata.self, from: settings).id == record.id else { throw Self.interrupted }
        let trees = DarwinFEXSnapshot.Trees(guest: guest, entry: entry)
        try trees.bootstrap()
        return trees
    }

    func commit() throws {
        try check()
        try verifyPublished()
        // Persist copied data and the published name before switching ownership on a different volume.
        guard fsync_volume_np(to.fd, SYNC_VOLUME_WAIT | SYNC_VOLUME_FULLSYNC) == 0,
              try Identity(from.directory(aside)) == record.original,
              try anchor.read("runner.owner", limit: 4096) == record.previous else { throw Self.interrupted }
        try anchor.create(swap, data: record.next)
        try sync(swap)
        guard renameatx_np(anchor.fd, swap, anchor.fd, "runner.owner", UInt32(RENAME_SWAP)) == 0 else { throw Self.interrupted }
    }

    /// Re-run either half after a crash. Only hidden scratch names are deleted;
    /// an existing visible entry with a different identity is never replaced.
    func finish(verified: [String: Data]? = nil) throws {
        try check()
        let owner = try anchor.read("runner.owner", limit: 4096)
        if owner == record.previous {
            if try to.exists(record.name), try Identity(to.directory(record.name)) == record.staged {
                // Never hide a racing writer's destination. A matching visible
                // guest must also prove it belongs to this transaction.
                try verifyPublished()
                try rename(record.name, stage, in: to, matching: record.staged)
            }
            if try from.exists(aside) {
                try rename(aside, record.name, in: from, matching: record.original)
            }
            guard try Identity(from.directory(record.name)) == record.original else { throw Self.interrupted }
            if try to.exists(stage) {
                let staged = try to.directory(stage)
                guard try Identity(staged) == record.staged else { throw Self.interrupted }
                try to.removeTree(stage, matching: staged, embeddedGuest: true)
            }
        } else {
            guard owner == record.next, let digests = record.digests, digests["home"] != nil,
                  let metadataDigest = record.metadataDigest else { throw Self.interrupted }
            let published = try verifyPublished()
            defer { withExtendedLifetime(published) {} }
            // Only a live move can reuse the checksums just verified under these locks.
            // After interruption a valid receipt and bootstrap do not prove that saves made it.
            if let verified {
                guard verified == digests else { throw Self.interrupted }
            } else {
                guard flock(published.entry.fd, LOCK_EX | LOCK_NB) == 0,
                      flock(published.guest.fd, LOCK_EX | LOCK_NB) == 0,
                      try published.fingerprints(progress: CopyProgress(), contents: true) == digests else {
                    throw Self.interrupted
                }
                try check()
                try verifyPublished()
            }
            let settings = try published.entry.read(PrefixStore.metadataName, limit: 16 << 20)
            guard Data(SHA256.hash(data: settings)) == metadataDigest,
                  try anchor.read("runner.owner", limit: 4096) == owner,
                  fcntl(anchor.fd, F_FULLFSYNC) == 0 else { throw Self.interrupted }
            if try from.exists(aside) {
                let old = try from.directory(aside)
                guard try Identity(old) == record.original else { throw Self.interrupted }
                try from.removeTree(aside, matching: old, embeddedGuest: record.localTrees.isEmpty)
            }
            for (name, identity) in record.localTrees where try anchor.exists(name) {
                let folder = try anchor.directory(name)
                guard try Identity(folder) == identity else { throw Self.interrupted }
                try anchor.removeTree(name, matching: folder)
            }
        }
        if try anchor.exists(swap) {
            guard try anchor.read(swap, limit: 4096) == (owner == record.next ? record.previous : record.next),
                  unlinkat(anchor.fd, swap, 0) == 0 else { throw Self.interrupted }
        }
        try check()
        guard unlinkat(anchor.fd, Placement.journal, 0) == 0, fcntl(anchor.fd, F_FULLFSYNC) == 0 else { throw Self.interrupted }
    }

    /// Neither listing may be visible when the app restarts. Discover journals
    /// from the local UUID namespace, not from the connected-prefix list.
    static func recover(in root: URL, folders: [URL]) {
        guard let base = try? Directory(root), let device = try? base.device(requirePrivate: true),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            guard let id = UUID(uuidString: name), name == id.uuidString.lowercased(),
                  let local = try? base.directory(name), (try? local.exists(Placement.journal)) == true,
                  (try? local.device(requirePrivate: true)) == device,
                  flock(local.fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            defer { _ = flock(local.fd, LOCK_UN) }
            guard let record = try? read(local), record.id == id else { continue }
            let parents = folders.compactMap { try? Directory($0) }
            guard let source = parents.first(where: { (try? Identity($0)) == record.from }),
                  let destination = parents.first(where: { (try? Identity($0)) == record.to }) else { continue }
            let tx = Self(anchor: local, from: source, to: destination, record: record)
            try? tx.finish()
        }
    }
}
