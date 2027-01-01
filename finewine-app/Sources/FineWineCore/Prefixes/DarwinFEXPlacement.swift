// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// A moved guest and its listing live on the same volume. The original UUID
/// directory remains the registry of ownership: no link, user path or metadata
/// value can redirect it. Older runners reject the non-path runner.owner.
struct DarwinFEXPlacement {
    typealias Directory = DarwinFEXLocalDirectory
    static let marker = ".finewine-placement"
    static let journal = ".finewine-move"
    let url: URL
    let owner: Data
    let embedded: Bool

    struct Identity: Codable, Equatable {
        let volume: UUID
        let inode: ino_t

        // Unlike st_dev, the filesystem UUID survives an unmount. Read it on
        // the same descriptor whose inode we use. See moved_receipt in runner.py.
        init(_ dir: Directory) throws {
            var attrs = attrlist(), info = stat()
            attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrs.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_UUID)
            var bytes = [UInt8](repeating: 0, count: 20)
            guard fstat(dir.fd, &info) == 0, fgetattrlist(dir.fd, &attrs, &bytes, 20, 0) == 0,
                  bytes.prefix(4).elementsEqual([20, 0, 0, 0]), bytes.dropFirst(4).contains(where: { $0 != 0 }) else {
                throw Directory.Failure.unsafe
            }
            volume = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)) }
            inode = info.st_ino
        }
    }

    static func guest(in entry: Directory, id: UUID, create: Bool = false) throws -> Directory {
        let device = try entry.device()
        var dir = entry
        for part in DarwinFEXShaderCaches.statePath.components(separatedBy: "/") + [id.uuidString.lowercased()] {
            dir = try dir.directory(part, create: create)
            guard try dir.device(requirePrivate: true) == device else { throw Directory.Failure.unsafe }
        }
        return dir
    }

    static func receipt(id: UUID, entry: Directory, state: Directory) throws -> Data {
        let listing = try Identity(entry), guest = try Identity(state)
        guard listing.volume == guest.volume else { throw Directory.Failure.unsafe }
        let value = "FineWine.FEXPlacement.v1 \(id.uuidString.lowercased()) \(guest.volume.uuidString.lowercased())"
        return Data("\(value) \(listing.inode) \(guest.inode)".utf8)
    }

    static func resolve(id: UUID, entry directory: URL, root: URL) throws -> Self {
        let uuid = id.uuidString.lowercased()
        let local = root.appendingPathComponent(uuid, isDirectory: true)
        let path = try Directory.path(directory)
        let entry = try Directory(directory)
        let marked = try entry.exists(marker)
        // Missing placement evidence must not turn a moved guest into a
        // first launch. Library is reserved in FEX listings, not Windows C:.
        guard try marked || !entry.exists("Library") else { throw Directory.Failure.unsafe }
        var info = stat()
        if lstat(local.path, &info) != 0 {
            guard errno == ENOENT, !marked else { throw Directory.Failure.unsafe }
        } else {
            let anchor = try Directory(local)
            guard try !anchor.exists(journal) else { throw FineWineError(tr("snapshot.fex_interrupted")) }
            if marked {
                let parent = try Directory(root)
                guard try anchor.device(requirePrivate: true) == parent.device(requirePrivate: true) else {
                    throw Directory.Failure.unsafe
                }
                let guest = try guest(in: entry, id: id)
                let data = try receipt(id: id, entry: entry, state: guest)
                guard try entry.read(marker, limit: 256) == data, try anchor.read("runner.owner", limit: 256) == data,
                      try guest.read("runner.owner", limit: 256) == data else { throw Directory.Failure.unsafe }
                let url = directory.appendingPathComponent(DarwinFEXShaderCaches.statePath, isDirectory: true)
                    .appendingPathComponent(uuid, isDirectory: true)
                return Self(url: url, owner: data, embedded: true)
            }
        }
        return Self(url: local, owner: Data(path.utf8), embedded: false)
    }
}
