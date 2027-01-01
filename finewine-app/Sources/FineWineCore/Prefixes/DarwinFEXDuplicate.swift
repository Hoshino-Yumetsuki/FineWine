// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// One logical prefix has two roots. Publish the App's listing last: no launch can
/// initialize a blank C: while we are still copying the guest. Do not stop a runner,
/// claim missing state or treat an ordinary metadata-only copy as a usable prefix.
struct DarwinFEXDuplicate {
    typealias Directory = DarwinFEXLocalDirectory
    typealias Failure = DarwinFEXShaderCaches.Failure
    private let states: DarwinFEXShaderCaches
    private let clone: (Int32, Int32, String) -> Int32

    init(states: DarwinFEXShaderCaches, clone: @escaping (Int32, Int32, String) -> Int32 = DarwinFEXTreeCopy.cloneFile) {
        self.states = states
        self.clone = clone
    }

    func copy(_ prefix: Prefix, makeCopy: (Data) throws -> (Prefix, Data)) throws -> Prefix {
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Failure.unsafeState }
        let result = try states.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
            fd, url, data, verify -> Prefix in
            let (state, drive) = try DarwinFEXDrive.openLocked(stateFD: fd, url: url)
            let health = DarwinFEXHealth()
            let finding = try health.bootstrap(in: state, device: drive.device)
            guard finding.kind == .fexLocalInitialized else { throw FineWineError(finding.detail) }
            let (copy, encoded) = try makeCopy(data)
            let metadataRoot = prefix.directory.deletingLastPathComponent()
            let stateRoot = url.deletingLastPathComponent()
            let listing = try Directory(metadataRoot), root = try Directory(stateRoot)
            let metadata = try listing.directory(prefix.directory.lastPathComponent)
            let newID = copy.id.uuidString.lowercased(), name = copy.directory.lastPathComponent
            guard copy.id != prefix.id, copy.directory.deletingLastPathComponent().path == metadataRoot.path,
                  try !listing.exists(name), try !root.exists(newID) else { throw Failure.unsafeState }

            var guest = try Stage(in: root, id: newID)
            defer { guest.discard() }
            var entry = try Stage(in: listing, id: newID)
            defer { entry.discard() }
            guard flock(guest.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
            try guest.folder.create("runner.owner", data: Data(try Directory.path(copy.directory).utf8))
            // Session sockets, display helpers, launch requests, exit status and shader caches
            // are not portable. The guest's actual registry, private files and backups are.
            let tree = DarwinFEXTreeCopy(clone: clone)
            try tree.copyTree("home", from: state, to: guest.folder)
            if try state.exists(GameFileBackups.folderName) {
                try tree.copyTree(GameFileBackups.folderName, from: state, to: guest.folder)
            }
            for child in [PrefixService.runnerIconsFolder, DarwinFEXProgramIcon.pictures] where try metadata.exists(child) {
                try tree.copyTree(child, from: metadata, to: entry.folder)
            }
            try entry.folder.create(PrefixStore.metadataName, data: encoded)
            guard try health.bootstrap(in: guest.folder, device: drive.device).kind == .fexLocalInitialized,
                  try Self.same(root, Directory(stateRoot)), try Self.same(listing, Directory(metadataRoot))
            else { throw Failure.unsafeState }
            try verify()
            try guest.publish(as: newID)
            // The guest remains locked even after its final name becomes visible. If the
            // metadata name raced another writer, discard only our own fresh UUID.
            try verify()
            try entry.publish(as: name)
            guest.committed = true
            entry.committed = true
            return copy
        }
        guard let result else { throw FineWineError(tr("runner.fex.health_new")) }
        return result
    }

    static func same(_ lhs: Directory, _ rhs: Directory) throws -> Bool {
        var a = stat(), b = stat()
        return fstat(lhs.fd, &a) == 0 && fstat(rhs.fd, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    struct Stage {
        let parent, folder: Directory
        var name: String
        var committed = false

        static func stagingName(_ id: String) -> String { ".fex-duplicate-" + id }

        init(in parent: Directory, id: String) throws {
            self.parent = parent
            name = Self.stagingName(id)
            guard mkdirat(parent.fd, name, 0o700) == 0 else { throw Failure.unsafeState }
            folder = try parent.directory(name)
        }

        mutating func publish(as final: String) throws {
            guard try same(folder, parent.directory(name)),
                  renameatx_np(parent.fd, name, parent.fd, final, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.unsafeState
            }
            name = final
        }

        func discard() {
            if !committed { Self.discard(name, in: parent, matching: folder) }
        }

        static func discard(_ name: String, in parent: Directory, matching folder: Directory) {
            guard let current = try? parent.directory(name), (try? same(folder, current)) == true else { return }
            removefileat(parent.fd, name, nil, removefile_flags_t(REMOVEFILE_RECURSIVE))
        }
    }
}
