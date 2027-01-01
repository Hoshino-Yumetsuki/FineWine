// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// A restore may span volumes. Keep the actual UUID directory (the runner's
/// flock) in place; exchange children only with siblings on their own volume.
/// A journal exists from *before* the first rename until the new roots agree.
/// On restart, identify completed exchanges by inode, not by a guessed step.
struct DarwinFEXRestoreTransaction {
    typealias Trees = DarwinFEXSnapshot.Trees
    typealias Directory = DarwinFEXLocalDirectory
    static let marker = ".finewine-restore"
    static let names = DarwinFEXSnapshot.guestTrees + DarwinFEXSnapshot.icons + [PrefixStore.metadataName]
    private static var interrupted: FineWineError { FineWineError(tr("snapshot.fex_interrupted")) }

    private struct Pair: Codable, Equatable {
        let old, new: ino_t?
        var reversed: Pair { Pair(old: new, new: old) }
    }
    private struct Journal: Codable, Equatable {
        let version: Int
        let id, token: UUID
        let liveGuest, liveEntry, stagedGuest, stagedEntry: ino_t
        let pairs: [Pair]
    }

    let live, staged: Trees
    private let journal: Journal

    private static func inode(_ directory: Directory) throws -> ino_t {
        var info = stat()
        guard fstat(directory.fd, &info) == 0 else { throw interrupted }
        return info.st_ino
    }

    private static func inode(_ name: String, in directory: Directory) throws -> ino_t? {
        var info = stat()
        if fstatat(directory.fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw interrupted }
            return nil
        }
        let file = name == PrefixStore.metadataName
        guard info.st_dev == (try directory.device()), info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == (file ? S_IFREG : S_IFDIR), !file || info.st_nlink == 1 else { throw interrupted }
        return info.st_ino
    }

    private static func pair(_ name: String, in live: Trees, and staged: Trees) throws -> Pair {
        let pair = try Pair(old: inode(name, in: live.root(for: name)), new: inode(name, in: staged.root(for: name)))
        if name == "home" || name == PrefixStore.metadataName {
            guard pair.old != nil, pair.new != nil else { throw interrupted }
        }
        return pair
    }

    /// No path or filename from the journal is ever used directly for a rename.
    private static func read(_ live: Trees) throws -> Journal {
        let data = try live.guest.read(marker, limit: 16 << 10)
        return try JSONDecoder().decode(Journal.self, from: data)
    }

    static func begin(id: UUID, token: UUID, live: Trees, staged: Trees) throws -> Self {
        let journal = try Journal(version: 1, id: id, token: token, liveGuest: inode(live.guest), liveEntry: inode(live.entry),
                                  stagedGuest: inode(staged.guest), stagedEntry: inode(staged.entry),
                                  pairs: names.map { try pair($0, in: live, and: staged) })
        let transaction = Self(live: live, staged: staged, journal: journal)
        try transaction.validateRoots()
        try staged.guest.create(marker, data: JSONEncoder().encode(journal))
        let file = openat(staged.guest.fd, marker, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard file >= 0 else { throw interrupted }
        defer { close(file) }
        guard fsync(file) == 0, renameatx_np(staged.guest.fd, marker, live.guest.fd, marker, UInt32(RENAME_EXCL)) == 0
        else { throw interrupted }
        return transaction
    }

    private func validateRoots() throws {
        let name = DarwinFEXDuplicate.Stage.stagingName(journal.token.uuidString.lowercased())
        guard journal.version == 1, journal.pairs.count == Self.names.count,
              try Self.inode(live.guest) == journal.liveGuest, try Self.inode(live.entry) == journal.liveEntry,
              try Self.inode(staged.guest) == journal.stagedGuest, try Self.inode(staged.entry) == journal.stagedEntry,
              try DarwinFEXDuplicate.same(staged.guest, live.guest.directory(name)),
              try DarwinFEXDuplicate.same(staged.entry, live.entry.directory(name)) else { throw Self.interrupted }
    }

    /// Each exchange is independently reversible, including a history or icon
    /// folder which only exists on one side. Never overwrite a third object.
    func exchange(_ index: Int, undo: Bool = false) throws {
        let name = Self.names[index]
        let original = journal.pairs[index]
        let before = undo ? original.reversed : original
        let current = try Self.pair(name, in: live, and: staged)
        if current == before.reversed { return }
        guard current == before else { throw Self.interrupted }
        let a = live.root(for: name), b = staged.root(for: name)
        let result: Int32
        if before.old == nil {
            result = renameatx_np(b.fd, name, a.fd, name, UInt32(RENAME_EXCL))
        } else if before.new == nil {
            result = renameatx_np(a.fd, name, b.fd, name, UInt32(RENAME_EXCL))
        } else {
            result = renameatx_np(a.fd, name, b.fd, name, UInt32(RENAME_SWAP))
        }
        guard result == 0, try Self.pair(name, in: live, and: staged) == before.reversed else { throw Self.interrupted }
    }

    private func finish(undo: Bool) throws {
        try validateRoots()
        for (index, name) in Self.names.enumerated() {
            let pair = journal.pairs[index]
            guard try Self.pair(name, in: live, and: staged) == (undo ? pair : pair.reversed) else { throw Self.interrupted }
        }
        guard try Self.read(live) == journal, unlinkat(live.guest.fd, Self.marker, 0) == 0 else { throw Self.interrupted }
    }

    func commit(verify: () throws -> Void, verifyResult: () throws -> Void) throws {
        do {
            for index in Self.names.indices {
                try verify()
                try exchange(index)
            }
            try verifyResult()
            try finish(undo: false)
        } catch {
            try rollback()
            throw error
        }
    }

    private func rollback() throws {
        try validateRoots()
        guard try Self.read(live) == journal else { throw Self.interrupted }
        // A missing volume or an unrelated replacement must not be mistaken for
        // a partially completed step. Check every identity before the first undo.
        for (index, name) in Self.names.enumerated() {
            let pair = try Self.pair(name, in: live, and: staged)
            guard pair == journal.pairs[index] || pair == journal.pairs[index].reversed else { throw Self.interrupted }
        }
        for index in Self.names.indices.reversed() { try exchange(index, undo: true) }
        try finish(undo: true)
    }

    static func recover(id: UUID, live: Trees) throws {
        let journal = try read(live)
        guard journal.id == id else { throw interrupted }
        let name = DarwinFEXDuplicate.Stage.stagingName(journal.token.uuidString.lowercased())
        let staged = try Trees(guest: live.guest.directory(name), entry: live.entry.directory(name))
        let transaction = Self(live: live, staged: staged, journal: journal)
        try transaction.rollback()
        for (parent, folder) in [(live.guest, staged.guest), (live.entry, staged.entry)] {
            DarwinFEXDuplicate.Stage.discard(name, in: parent, matching: folder)
        }
    }
}
