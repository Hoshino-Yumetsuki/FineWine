// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// The private directories owned by run-fex, not Wine's per-executable or
/// system-wide caches. Both operations read disk and belong off the main thread.
public struct DarwinFEXShaderCaches: Sendable {
    public enum Failure: Error, Equatable, Sendable { case busy, unsafeState }

    public static func entries(for prefix: Prefix) throws -> [ShaderCaches.Entry] {
        try Self().entries(for: prefix)
    }

    @discardableResult
    public static func clear(for prefix: Prefix) throws -> [URL] {
        try Self().clear(for: prefix)
    }

    let root: URL
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    // Match RunnerClient.processEnvironment. A test can supply an isolated home,
    // but callers cannot choose an arbitrary cache or take a path from metadata.
    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment) throws {
        root = try Self.stateRoot(environment: environment, home: home, isolated: isolated).url
    }

    // Health checks walk from this same home one component at a time, without creating the root.
    static let statePath = "Library/Application Support/FineWine-FEX-Darwin"
    static func stateRoot(environment: [String: String], home: URL, isolated: Bool) throws -> (home: URL, url: URL) {
        let path: String
        if let override = environment[FineWinePaths.homeOverrideVariable], override.hasPrefix("/") {
            path = override
        } else if let base = FineWinePaths.developmentHome(environment: [:], home: home, isolated: isolated) {
            path = base.path
        } else {
            path = environment["HOME"] ?? home.path
        }
        let base = URL(fileURLWithPath: try Self.plainPath(path), isDirectory: true)
        return (base, base.appendingPathComponent(statePath, isDirectory: true))
    }

    /// runner.py expands just these two Darwin aliases before writing runner.owner.
    /// Do not use realpath or resolve arbitrary symlinks, even to compute a size.
    private static func plainPath(_ path: String) throws -> String {
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard path.hasPrefix("/"), !path.utf8.contains(0), !parts.isEmpty, !parts.contains("..") else {
            throw Failure.unsafeState
        }
        let base = parts.first == "tmp" || parts.first == "var" ? "/private/" : "/"
        return base + parts.joined(separator: "/")
    }

    func entries(for prefix: Prefix) throws -> [ShaderCaches.Entry] {
        try inspect(prefix, removing: false).filter { $0.bytes > 0 }
    }

    func clear(for prefix: Prefix) throws -> [URL] {
        try inspect(prefix, removing: true).map(\.url)
    }

    /// The scheduler and manual clear share the exact same trust boundary. No
    /// directory is created, and no missing owner record is ever adopted.
    func withState<T>(id: UUID, directory: URL, exclusive: Bool, recoveringRestore: Bool = false,
                      _ body: (Int32, URL, Data, () throws -> Void) throws -> T) throws -> T? {
        guard ShaderPreparation.isLocalShaderPath(directory), ShaderPreparation.isLocalShaderPath(root) else {
            throw Failure.unsafeState
        }
        let path = try Self.plainPath(directory.path)
        let base = root.path.lowercased() + "/", folder = path.lowercased() + "/"
        guard !base.hasPrefix(folder), !folder.hasPrefix(base) else { throw Failure.unsafeState }
        let uuid = id.uuidString.lowercased()
        let placement = try DarwinFEXPlacement.resolve(id: id, entry: directory, root: root)
        let url = placement.url
        // Embedded placements inherit the listing's /var or /tmp spelling, unlike the local root.
        let parent = open(try Self.plainPath(url.deletingLastPathComponent().path), Self.directoryFlags)
        if parent < 0 && errno == ENOENT { return nil }
        guard parent >= 0 else { throw Failure.unsafeState }
        defer { close(parent) }
        let parentInfo = try Self.privateDirectory(parent)
        let state = openat(parent, uuid, Self.directoryFlags)
        if state < 0 && errno == ENOENT { return nil } // Never create or claim state.
        guard state >= 0 else { throw Failure.unsafeState }
        defer { close(state) }
        let info = try Self.privateDirectory(state)
        guard info.st_dev == parentInfo.st_dev else { throw Failure.unsafeState }

        // claim() in runner.py holds this exact flock across the entire process
        // group, including shutdown. A stale socket is not a substitute for it.
        if exclusive && flock(state, LOCK_EX | LOCK_NB) != 0 {
            throw errno == EWOULDBLOCK ? Failure.busy : Failure.unsafeState
        }
        // Only startup rollback can use a partially restored tree. This is also checked
        // in runner.py after taking the same lock, before it consumes any guest files.
        if !(recoveringRestore && exclusive), try Self.lookup(DarwinFEXRestoreTransaction.marker, at: state) != nil {
            throw FineWineError(tr("snapshot.fex_interrupted"))
        }
        if placement.embedded {
            guard try DarwinFEXPlacement.resolve(id: id, entry: directory, root: root).owner == placement.owner else {
                throw Failure.unsafeState
            }
        }
        let data = try Self.verifyOwner(state: state, path: path, uuid: uuid, expected: placement.owner)
        return try body(state, url, data) {
            let check = open(try Self.plainPath(url.path), Self.directoryFlags)
            guard check >= 0 else { throw Failure.unsafeState }
            defer { close(check) }
            let current = try Self.privateDirectory(check)
            guard current.st_ino == info.st_ino, current.st_dev == info.st_dev,
                  try DarwinFEXPlacement.resolve(id: id, entry: directory, root: root).owner == placement.owner,
                  try Self.verifyOwner(state: state, path: path, uuid: uuid, expected: placement.owner) == data else { throw Failure.unsafeState }
        }
    }

    private func inspect(_ prefix: Prefix, removing: Bool) throws -> [ShaderCaches.Entry] {
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Failure.unsafeState }
        return try withState(id: prefix.id, directory: prefix.directory, exclusive: removing) { state, url, _, verify in
            let device = try Self.privateDirectory(state).st_dev
            var caches: [(parent: Int32, node: Node)] = []
            var entries: [ShaderCaches.Entry] = []
            var ancestors: [(parent: Int32, name: String, inode: ino_t, fd: Int32)] = []
            defer { for dir in ancestors { close(dir.fd) } }

            func directory(_ name: String, at parent: Int32, requirePrivate: Bool = false) throws -> stat? {
                guard let info = try Self.lookup(name, at: parent) else { return nil }
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device,
                      info.st_uid == getuid(), info.st_mode & (requirePrivate ? 0o077 : 0o022) == 0 else {
                    throw Failure.unsafeState
                }
                return info
            }

            func collect(_ name: String, kind: ShaderCaches.Kind, under path: [String] = []) throws {
                var parent = state, folder = url
                // Only the leaf is disposable. Pin each ancestor without scanning its siblings.
                for part in path {
                    guard let info = try directory(part, at: parent) else { return }
                    let fd = try Node.openDirectory(part, at: parent, inode: info.st_ino, device: device)
                    ancestors.append((parent, part, info.st_ino, fd))
                    parent = fd
                    folder.appendPathComponent(part, isDirectory: true)
                }
                guard let info = try directory(name, at: parent, requirePrivate: true) else { return }
                let node = try Node(name, at: parent, info: info, device: device, depth: 0)
                // A renderer owns one directory tree, even when it contains several
                // independently labelled caches. Only unlink each validated tree once.
                caches.append((parent, node))
                let location = folder.appendingPathComponent(name, isDirectory: true)
                let metal = kind == .dxmtShaders ? (node.children ?? []).filter {
                    $0.children != nil && ShaderCaches.metalFolders.contains($0.name)
                }.sorted { $0.name < $1.name } : []
                let bytes = node.bytes - metal.reduce(0) { $0 + $1.bytes }
                if bytes > 0 || (removing && metal.isEmpty && !node.keepDirectory) {
                    entries.append(.init(kind: kind, url: location, bytes: bytes, shared: false))
                }
                for child in metal {
                    entries.append(.init(kind: .metal, url: location.appendingPathComponent(child.name, isDirectory: true),
                                         bytes: child.bytes, shared: false))
                }
            }

            try collect("dxmt-cache", kind: .dxmtShaders)
            try collect("dxmt-pipelines", kind: .dxmtPipelines)
            try collect("dxmt-recipes", kind: .dxmtRecipes)
            try collect("mesa", kind: .mesa, under: ["home", ".cache"])
            if removing {
                // Preflight all trees and recheck ownership before the first unlink.
                try verify()
                for dir in ancestors {
                    guard try directory(dir.name, at: dir.parent)?.st_ino == dir.inode else { throw Failure.unsafeState }
                }
                for cache in caches {
                    guard try directory(cache.node.name, at: cache.parent, requirePrivate: true)?.st_ino == cache.node.inode
                    else { throw Failure.unsafeState }
                }
                for cache in caches { try cache.node.remove(at: cache.parent, device: device) }
            }
            return entries
        } ?? []
    }

    private static func privateDirectory(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw Failure.unsafeState
        }
        return info
    }

    private struct Identity: Decodable { let id, runtimeID, runnerTarget: String }

    private static func verifyOwner(state: Int32, path: String, uuid: String, expected: Data) throws -> Data {
        let prefix = open(path, directoryFlags)
        guard prefix >= 0 else { throw Failure.unsafeState }
        defer { close(prefix) }
        var directory = stat()
        guard fstat(prefix, &directory) == 0, directory.st_uid == getuid(), directory.st_mode & 0o022 == 0 else {
            throw Failure.unsafeState
        }
        guard try record("runner.owner", at: state, limit: expected.count, privateFile: true) == expected else {
            throw Failure.unsafeState
        }
        for marker in ["drive_c", "dosdevices", "system.reg", DarwinFEXSnapshot.sentinel] {
            guard try lookup(marker, at: prefix) == nil else { throw Failure.unsafeState }
        }
        // Bound parsing independently of the number of programs in the prefix.
        let data = try record(PrefixStore.metadataName, at: prefix, limit: 16 << 20, privateFile: false)
        guard let saved = try? JSONDecoder().decode(Identity.self, from: data), saved.id.lowercased() == uuid,
              saved.runtimeID == RuntimeStore.fexRunnerID, saved.runnerTarget == RuntimeStore.fexTarget else {
            throw Failure.unsafeState
        }
        return data
    }

    private static func record(_ name: String, at parent: Int32, limit: Int, privateFile: Bool) throws -> Data {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafeState }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & (privateFile ? 0o077 : 0o022) == 0,
              info.st_size > 0, info.st_size <= limit,
              let data = try FileHandle(fileDescriptor: fd).read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw Failure.unsafeState }
        return data
    }

    private static func lookup(_ name: String, at parent: Int32) throws -> stat? {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw Failure.unsafeState }
        return nil
    }

    /// Retain inode identities, not absolute paths, between validation and removal.
    /// Only directories and unshared regular files on the state volume are caches.
    private struct Node {
        let name: String
        let inode: ino_t
        let children: [Node]?
        let bytes: Int64
        private(set) var keepDirectory = false

        init(_ name: String, at parent: Int32, info: stat, device: dev_t, depth: Int) throws {
            // DXMT's DB and chunks are flat. Allow Metal and Mesa subdirectories, but
            // do not recurse without bound through an unexpected tree.
            guard depth < 32, info.st_dev == device, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                throw Failure.unsafeState
            }
            self.name = name
            inode = info.st_ino
            if info.st_mode & S_IFMT == S_IFREG {
                guard info.st_nlink == 1, info.st_blocks >= 0, info.st_blocks <= Int64.max / Int64(DEV_BSIZE) else {
                    throw Failure.unsafeState
                }
                bytes = info.st_blocks * Int64(DEV_BSIZE)
                children = nil
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeState }
            let fd = try Self.openDirectory(name, at: parent, inode: info.st_ino, device: device)
            guard let stream = fdopendir(fd) else { close(fd); throw Failure.unsafeState }
            defer { closedir(stream) }
            var items: [Node] = [], total: Int64 = 0
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Failure.unsafeState }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let file = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                guard let file else { throw Failure.unsafeState }
                if file == "." || file == ".." { continue }
                guard let child = try lookup(file, at: fd) else { continue } // A running renderer may prune a chunk.
                let node = try Node(file, at: fd, info: child, device: device, depth: depth + 1)
                // WSD stores crash recovery for the user's input source here. It is
                // not a shader, and must survive a manual clear before the next run.
                if depth == 0 && name == "dxmt-cache" && file == ".game-input-source.plist" {
                    guard node.children == nil else { throw Failure.unsafeState }
                    keepDirectory = true
                    continue
                }
                guard node.bytes <= Int64.max - total else { throw Failure.unsafeState }
                total += node.bytes
                items.append(node)
            }
            bytes = total
            children = items
        }

        static func openDirectory(_ name: String, at parent: Int32, inode: ino_t, device: dev_t) throws -> Int32 {
            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { throw Failure.unsafeState }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                close(fd)
                throw Failure.unsafeState
            }
            return fd
        }

        func remove(at parent: Int32, device: dev_t) throws {
            if let children {
                let fd = try Self.openDirectory(name, at: parent, inode: inode, device: device)
                defer { close(fd) }
                for child in children { try child.remove(at: fd, device: device) }
                if keepDirectory { return }
            }
            guard let current = try lookup(name, at: parent), current.st_ino == inode, current.st_dev == device,
                  current.st_uid == getuid(), current.st_mode & 0o022 == 0,
                  current.st_mode & S_IFMT == (children == nil ? S_IFREG : S_IFDIR),
                  children != nil || current.st_nlink == 1,
                  unlinkat(parent, name, children == nil ? 0 : AT_REMOVEDIR) == 0 else { throw Failure.unsafeState }
        }
    }
}
