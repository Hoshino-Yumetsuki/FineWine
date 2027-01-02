// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation
import Metal

/// A job contains no writable path. Both the scheduler and the worker derive
/// the two local folders from the runner's UUID and verify its durable owner.
public struct DarwinFEXShaderPreparation: Codable, Sendable {
    public static let feature = "fex.dxmt-recipes.v1"
    private static let renderer = "graphics/dxmt-native.framework/Versions/A/dxmt-native"
    private static let receipt = ".prepared-v1"
    private typealias Failure = DarwinFEXShaderCaches.Failure

    private let id: UUID
    private let prefix: URL
    private let runtime: URL
    private let driver: String
    private let stamp: String
    private let limitMiB: Int
    private let revision: String
    public let count: Int

    /// Both contracts are required. RunnerClient can use this same gate when
    /// deciding whether to forward the app's opt-in on a launch command.
    public static func supports(_ hello: RunnerHello) -> Bool {
        hello.isDarwinFEX && hello.has(feature) && hello.has("fex.pipeline-archive.v1")
    }

    /// Never infer support from a DXMT file name, archive or shader IPC alone.
    public static func pending(for prefix: Prefix, runtime: WineRuntime?, stamp: String) throws -> Self? {
        guard let runtime, let driver = recipeDriver(for: prefix, runtime: runtime) else { return nil }
        return try pending(for: prefix, runtime: runtime.root, driver: driver, stamp: stamp,
                           caches: DarwinFEXShaderCaches())
    }

    static func recipeDriver(for prefix: Prefix, runtime: WineRuntime) -> String? {
        guard FEXProgramDraft.supports(prefix.metadata), ShaderPreparation.isLocalShaderPath(prefix.directory),
              ShaderPreparation.prepares, prefix.metadata.settings.metalPipelineArchive, runtime.isRunner,
              runtime.id == RuntimeStore.fexRunnerID, ShaderPreparation.isLocalShaderPath(runtime.root),
              let hello = runtime.runnerHello, supports(hello) else { return nil }
        return driverID(in: runtime.root)
    }

    private static func driverID(in runtime: URL) -> String? {
        guard ShaderPreparation.isLocalShaderPath(runtime) else { return nil }
        let image = runtime.appendingPathComponent(renderer, isDirectory: false)
        let fd = open(image.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              WineRuntime.fileContains(image, marker: DXMTShaderRecipes.directoryVariable) else { return nil }
        return ShaderPreparation.machOUUID(of: image)
    }

    // Snapshot names and file identities. The recording bridge publishes only
    // immutable files. A clear/recreate, new recording, archive eviction, new
    // driver or OS/GPU change invalidates a successful preparation receipt.
    struct Snapshot {
        let state: DarwinFEXLocalDirectory
        let records: DarwinFEXLocalDirectory
        let archives: DarwinFEXLocalDirectory
        let folder: URL
        let limitMiB: Int
        let files: [String]
        let bytes: Int64
        let count: Int
        let revision: String
        let generation: timespec
        let recordsChanged: timespec
        let archivesChanged: timespec

        private struct Settings: Decodable { let settings: PrefixSettings }

        init(fd: Int32, url: URL, metadata: Data, driver: String, stamp: String) throws {
            let settings = try JSONDecoder().decode(Settings.self, from: metadata).settings
            guard let limit = try DarwinFEXGraphics(settings: settings, globalArchiveGiB: nil).pipelineArchiveMiB,
                  ShaderPreparation.isLocalShaderPath(url) else { throw Failure.unsafeState }
            limitMiB = limit
            folder = url
            state = try DarwinFEXLocalDirectory(url)
            records = try state.directory("dxmt-recipes")
            archives = try state.directory("dxmt-pipelines")
            var original = stat(), info = stat(), fs = statfs()
            guard fstat(fd, &original) == 0, fstat(state.fd, &info) == 0,
                  original.st_dev == info.st_dev, original.st_ino == info.st_ino,
                  fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.unsafeState }
            generation = original.st_mtimespec
            guard fstat(records.fd, &info) == 0 else { throw Failure.unsafeState }
            recordsChanged = info.st_mtimespec
            guard fstat(archives.fd, &info) == 0 else { throw Failure.unsafeState }
            archivesChanged = info.st_mtimespec
            var names: [String] = [], chunks: [String] = [], size: Int64 = 0, recipes = 0
            for dir in [records, archives] {
                guard fstat(dir.fd, &info) == 0, info.st_dev == original.st_dev, info.st_mode & 0o077 == 0 else {
                    throw Failure.unsafeState
                }
                names.append("directory:\(info.st_ino)")
                let copy = dup(dir.fd)
                guard copy >= 0 else { throw Failure.unsafeState }
                guard let stream = fdopendir(copy) else { close(copy); throw Failure.unsafeState }
                defer { closedir(stream) }
                while true {
                    errno = 0
                    guard let entry = readdir(stream) else {
                        guard errno == 0 else { throw Failure.unsafeState }
                        break
                    }
                    let length = Int(entry.pointee.d_namlen)
                    let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                    guard let name else { throw Failure.unsafeState }
                    if name == "." || name == ".." { continue }
                    guard fstatat(dir.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == original.st_dev,
                          info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
                          info.st_mode & 0o022 == 0 else { throw Failure.unsafeState }
                    if dir === records {
                        if name == receipt { continue }
                        guard name.hasSuffix(".dxmtrecipe") || name.hasSuffix(".metallib") else { continue }
                        guard info.st_mode & 0o077 == 0 else { throw Failure.unsafeState }
                        if name.hasSuffix(".dxmtrecipe") { recipes += 1 }
                    } else {
                        guard name.hasSuffix(".mtlarchive") else { continue }
                        guard info.st_size > 0, info.st_size <= Int64.max - size else { throw Failure.unsafeState }
                        chunks.append(name)
                        size += info.st_size
                    }
                    names.append("\(name):\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)")
                }
            }
            files = chunks
            bytes = size
            count = recipes
            let input = [driver, stamp, String(limit)] + names.sorted()
            revision = SHA256.hash(data: Data(input.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
        }

        private func unchanged(_ directory: DarwinFEXLocalDirectory, since stamp: timespec) -> Bool {
            var now = stat()
            return fstat(directory.fd, &now) == 0 && now.st_mtimespec.tv_sec == stamp.tv_sec &&
                now.st_mtimespec.tv_nsec == stamp.tv_nsec && now.st_nlink > 0
        }

        var current: Bool { unchanged(state, since: generation) }
        var stable: Bool {
            current && unchanged(records, since: recordsChanged) && unchanged(archives, since: archivesChanged)
        }

        func fits(_ additional: Int64) -> Bool {
            limitMiB == 0 || additional <= (Int64(limitMiB) << 20) - bytes
        }

        func markPrepared() throws {
            let tmp = ".prepared-" + UUID().uuidString
            try records.create(tmp, data: Data(revision.utf8))
            guard renameat(records.fd, tmp, records.fd, receipt) == 0 else {
                unlinkat(records.fd, tmp, 0)
                throw Failure.unsafeState
            }
        }
    }

    static func pending(for prefix: Prefix, runtime: URL, driver: String, stamp: String,
                        caches: DarwinFEXShaderCaches) throws -> Self? {
        guard FEXProgramDraft.supports(prefix.metadata), ShaderPreparation.isLocalShaderPath(prefix.directory) else { return nil }
        return try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: false) { fd, url, data, _ -> Self? in
            // Skip even the scan if another process already owns the launch.
            guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return nil }
            guard flock(fd, LOCK_UN) == 0 else { throw Failure.unsafeState }
            let state = try DarwinFEXLocalDirectory(url)
            guard try state.exists("dxmt-recipes"), try state.exists("dxmt-pipelines") else { return nil }
            let s = try Snapshot(fd: fd, url: url, metadata: data, driver: driver, stamp: stamp)
            guard s.count > 0, s.fits(1), s.stable,
                  (try? s.records.read(receipt, limit: 64)) != Data(s.revision.utf8) else { return nil }
            // A driver upgrade must not launch a worker just because the old
            // renderer left a directory of perfectly valid but unusable lists.
            let store = try DXMTShaderRecipes(directory: url.appendingPathComponent("dxmt-recipes"), driver: driver)
            var matching = 0
            _ = try store.visit(stop: { !s.current }) { _, _ in matching += 1; return false }
            guard matching > 0, s.stable else { return nil }
            return Self(id: prefix.id, prefix: prefix.directory, runtime: runtime, driver: driver, stamp: stamp,
                        limitMiB: s.limitMiB, revision: s.revision, count: matching)
        } ?? nil
    }

    /// No UUID lock during expensive GPU work. A separate lock on the records
    /// directory excludes duplicate preparers. Discard this batch on runner
    /// contention or if either directory changed.
    func perform(caches: DarwinFEXShaderCaches, stop: @escaping () -> Bool,
                 build: (URL, [URL], () -> Bool, (URL) throws -> Void) throws -> ShaderPreparer.Result) throws -> ShaderPreparer.Result {
        func locked<T>(expected: String? = revision, _ action: (Snapshot) throws -> T) throws -> T {
            guard let result = try caches.withState(id: id, directory: prefix, exclusive: false, { fd, url, data, verify in
                // The potentially large walk is outside the runner's critical
                // section. Only the final identity check and rename need it.
                let s = try Snapshot(fd: fd, url: url, metadata: data, driver: driver, stamp: stamp)
                guard s.limitMiB == limitMiB, expected == nil || s.revision == expected, s.count >= count, count > 0,
                      !stop(), flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
                try verify()
                guard s.stable else { throw Failure.busy }
                return try action(s)
            }) else { throw Failure.unsafeState }
            return result
        }
        let start = try locked { snapshot in
            guard flock(snapshot.records.fd, LOCK_EX | LOCK_NB) == 0,
                  (try? snapshot.records.read(Self.receipt, limit: 64)) != Data(revision.utf8) else { throw Failure.busy }
            return snapshot
        }
        defer { _ = flock(start.records.fd, LOCK_UN) }
        let recipes = start.folder.appendingPathComponent("dxmt-recipes", isDirectory: true)
        let archives = start.folder.appendingPathComponent("dxmt-pipelines", isDirectory: true)
        let cancelled = { !start.current }
        var published: String?
        let result = try build(recipes, start.files.map { archives.appendingPathComponent($0, isDirectory: false) },
                               { stop() || cancelled() }) { file in
            try locked { s in
                guard !cancelled(), published == nil, file.deletingLastPathComponent().path == recipes.path,
                      file.pathExtension == "mtlarchive", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
                else { throw Failure.unsafeState }
                let name = file.lastPathComponent
                var st = stat()
                guard fstatat(s.records.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_uid == getuid(),
                      st.st_nlink == 1, st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o022 == 0,
                      st.st_size > 0, s.fits(st.st_size), !stop(),
                      renameatx_np(s.records.fd, name, s.archives.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure.unsafeState
                }
                published = name
            }
        }
        guard !result.stopped, result.failed == 0 else { return result }
        guard !stop(), !cancelled(), (published != nil) == (result.built > 0) else { throw Failure.busy }
        // A successful publication changes the archive revision. Never stamp a
        // later game's output or count a failed/partial batch as complete.
        try locked(expected: published == nil ? revision : nil) { current in
            let expectedFiles = start.files + (published.map { [$0] } ?? [])
            guard !cancelled(), !stop(), current.count == start.count, Set(current.files) == Set(expectedFiles) else {
                throw Failure.busy
            }
            try current.markPrepared()
        }
        return result
    }

    public func run(stop: @escaping () -> Bool) throws -> ShaderPreparer.Result {
        guard ShaderPreparation.prepares, ShaderPreparation.isLocalShaderPath(prefix),
              Self.driverID(in: runtime) == driver, !stop() else { throw Failure.unsafeState }
        return try perform(caches: DarwinFEXShaderCaches(), stop: { stop() || !ShaderPreparation.prepares }) { directory, files, cancelled, publish in
            guard !cancelled(), let device = MTLCreateSystemDefaultDevice(),
                  ShaderPreparation.stamp(osBuild: ShaderPreparation.osBuild, gpuName: device.name) == stamp else {
                throw Failure.unsafeState
            }
            let local = try DXMTShaderRecipes(directory: directory, driver: driver)
            var lookup: [MTLBinaryArchive] = []
            for file in files {
                if cancelled() { throw Failure.busy }
                let descriptor = MTLBinaryArchiveDescriptor()
                descriptor.url = file
                if let archive = try? device.makeBinaryArchive(descriptor: descriptor) { lookup.append(archive) }
            }
            return try local.prepare(device: device, lookup: lookup, stop: cancelled, publish: publish)
        }
    }
}
