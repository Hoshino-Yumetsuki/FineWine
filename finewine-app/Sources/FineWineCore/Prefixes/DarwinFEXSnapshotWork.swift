// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Identifies disposable staging space outside the exchange journal's lifetime.
/// A hidden name alone is never proof of ownership. Recovery runs only with
/// the same locks as the writer, and only for the recorded parent and inode.
struct DarwinFEXSnapshotWork: Codable, Equatable {
    typealias Stage = DarwinFEXDuplicate.Stage
    typealias Directory = DarwinFEXLocalDirectory
    typealias Trees = DarwinFEXSnapshot.Trees
    enum Kind: String, Codable { case archive, newPrefix, replacement }
    static let marker = ".finewine-snapshot-work"
    let kind: Kind
    let token: UUID
    let entryParent, entryInode: ino_t
    let guestParent, guestInode: ino_t?

    private static func inode(_ folder: Directory) throws -> ino_t {
        var info = stat()
        guard fstat(folder.fd, &info) == 0 else { throw Directory.Failure.unsafe }
        return info.st_ino
    }

    static func record(_ kind: Kind, token: UUID, entry: Stage, guest: Stage? = nil) throws {
        guard entry.name == Stage.stagingName(token.uuidString.lowercased()), guest == nil || guest?.name == entry.name,
              (kind == .archive) == (guest == nil) else { throw Directory.Failure.unsafe }
        let record = try Self(kind: kind, token: token, entryParent: inode(entry.parent), entryInode: inode(entry.folder),
                              guestParent: guest.map { try inode($0.parent) }, guestInode: guest.map { try inode($0.folder) })
        let data = try JSONEncoder().encode(record)
        if kind == .replacement {
            // Both the UUID and its listing are known to startup even when the
            // copy was interrupted before there was a new finewine.json.
            guard let guest else { throw Directory.Failure.unsafe }
            try guest.parent.create(marker, data: data)
        } else {
            guard flock(entry.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw DarwinFEXShaderCaches.Failure.busy }
            try entry.folder.create(marker, data: data)
            try guest?.folder.create(marker, data: data)
        }
    }

    static func clear(_ folder: Directory) {
        _ = unlinkat(folder.fd, marker, 0)
    }

    private static func read(_ folder: Directory) throws -> Self {
        try JSONDecoder().decode(Self.self, from: folder.read(marker, limit: 1024))
    }

    /// Only after rollback, or when no exchange ever started. Do not infer
    /// status from the contents of either stage, which may be partially copied.
    static func cleanReplacement(_ live: Trees) throws {
        guard try live.guest.exists(marker), try !live.guest.exists(DarwinFEXRestoreTransaction.marker) else { return }
        let record = try read(live.guest)
        guard record.kind == .replacement, try inode(live.guest) == record.guestParent,
              try inode(live.entry) == record.entryParent else { throw Directory.Failure.unsafe }
        let name = Stage.stagingName(record.token.uuidString.lowercased())
        for (parent, expected) in [(live.guest, record.guestInode), (live.entry, record.entryInode)] where try parent.exists(name) {
            let folder = try parent.directory(name)
            guard try inode(folder) == expected else { throw Directory.Failure.unsafe }
            try parent.removeTree(name, matching: folder)
        }
        clear(live.guest)
    }

    /// The new guest (possibly already renamed to its final UUID) and hidden
    /// listing must agree about this exact operation. Never remove a published
    /// listing, a missing external volume's guest, or a merely similar folder.
    static func cleanUnpublished(_ url: URL, states: DarwinFEXShaderCaches) throws {
        let parentURL = url.deletingLastPathComponent()
        let parent = try Directory(parentURL), entry = try parent.directory(url.lastPathComponent)
        guard flock(entry.fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { _ = flock(entry.fd, LOCK_UN) }
        let record = try read(entry), uuid = record.token.uuidString.lowercased()
        let name = Stage.stagingName(uuid)
        guard name == url.lastPathComponent, try inode(parent) == record.entryParent,
              try inode(entry) == record.entryInode, try DarwinFEXDuplicate.same(entry, parent.directory(name)) else { return }
        if record.kind == .newPrefix {
            let root = try Directory(states.root)
            guard try inode(root) == record.guestParent else { return }
            let guestName = try root.exists(name) ? name : uuid
            let folder = try root.directory(guestName)
            guard flock(folder.fd, LOCK_EX | LOCK_NB) == 0 else { return }
            defer { _ = flock(folder.fd, LOCK_UN) }
            guard try inode(folder) == record.guestInode, try read(folder) == record,
                  try !folder.exists(DarwinFEXRestoreTransaction.marker),
                  let owner = String(data: try folder.read("runner.owner", limit: 4096), encoding: .utf8) else { return }
            let leaf = (owner as NSString).lastPathComponent
            guard owner == (try Directory.path(parentURL)) + "/" + leaf,
                  !leaf.hasPrefix("."), try !parent.exists(leaf) else { return }
            try root.removeTree(guestName, matching: folder)
        } else if record.kind != .archive { return }
        try parent.removeTree(name, matching: entry)
    }
}
