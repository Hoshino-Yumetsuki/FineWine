// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

extension RuntimeStore {
    /// Resolve this application's own signed companion even when a registered copy wins discovery.
    public var bundledFEXRuntime: WineRuntime? { bundled.flatMap { bundledFEX(beside: $0) } }
    public var managedFEXFolder: URL { paths.runtimes.appendingPathComponent(Self.fexRunnerID, isDirectory: true) }

    /// A picker may select an unpacked standalone build with a stale root. Never
    /// call its runner (not even hello) or follow the root in that description.
    public static func isFEXPackage(_ source: URL) -> Bool {
        guard let manifest = readManifest(in: source) else { return false }
        return isFEXPackage(source, manifest: manifest)
    }

    static func isFEXPackage(_ source: URL, manifest: RuntimeManifest) -> Bool {
        // A relabelled Darwin runner must not fall into the generic runner's
        // executable probe. This is classification only; the complete tree and
        // official identity are still checked before installation.
        if manifest.id.caseInsensitiveCompare(fexRunnerID) == .orderedSame { return true }
        return manifest.isRunner && ["run-fex", "bin/fexdarwin-run"].contains {
            FileManager.default.fileExists(atPath: source.appendingPathComponent($0).path)
        }
    }

    @discardableResult
    public func installFEX(from source: URL, progress: CopyProgress = CopyProgress()) throws -> WineRuntime {
        try FEXRuntimeMaintenance(store: self, progress: progress).publish(selection: source)
    }

    /// Recreate only a managed installation owned by this path. A manifest-only
    /// registration or an external build is not a folder that we can replace.
    @discardableResult
    public func regenerateFEX(progress: CopyProgress = CopyProgress()) throws -> WineRuntime {
        try FEXRuntimeMaintenance(store: self, progress: progress).publish(selection: nil)
    }
}

/// Installing is a local operation, not a source build or a separate trust store.
/// The running application's sealed payload is the reference. The user-selected
/// directory is compared as data and is never a source of executable code.
struct FEXRuntimeMaintenance {
    typealias Directory = DarwinFEXLocalDirectory
    static let marker = ".finewine-fex-managed"
    private static let id = RuntimeStore.fexRunnerID
    private static var refused: FineWineError { FineWineError(tr("runtime.fex_unverified")) }
    private static var busy: FineWineError { FineWineError(tr("runtime.fex_in_use")) }
    let store: RuntimeStore
    let progress: CopyProgress

    /// Legacy registrations can contain just a manifest. Removing one forgets
    /// the managed folder, never the external absolute root that it points at.
    static func removeManaged(from store: RuntimeStore) throws {
        let parent = try Directory(store.paths.runtimes)
        guard flock(parent.fd, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        defer { flock(parent.fd, LOCK_UN) }
        let runtime = try parent.directory(id)
        guard flock(runtime.fd, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        defer { flock(runtime.fd, LOCK_UN) }
        guard let manifest = try? JSONDecoder().decode(RuntimeManifest.self,
                                                       from: runtime.read(RuntimeStore.manifestName, limit: 65536)),
              manifest.isRunner, manifest.id == id else { throw refused }
        try parent.removeTree(id, matching: runtime)
    }

    func publish(selection: URL?) throws -> WineRuntime {
        do { return try stageAndPublish(selection: selection) }
        catch is Directory.Failure { throw Self.refused }
    }

    private func stageAndPublish(selection: URL?) throws -> WineRuntime {
        try progress.checkFEXCancellation()
        guard let reference = store.bundledFEXRuntime else { throw Self.refused }
        let source = reference.folder
        let app = source.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // This is an integrity check on our own app, NOT an authority granted
        // to any ad-hoc signed bundle selected in the picker.
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard try Directory.path(app) == Directory.path(Bundle.main.bundleURL) else { throw Self.refused }
        }
        try Self.verify("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path])
        let destination = store.managedFEXFolder
        let boundPath = try Directory.path(destination)
        guard !boundPath.hasPrefix(try Directory.path(app) + "/") else { throw Self.refused }
        try store.paths.ensureDirectories()
        let parent = try Directory(store.paths.runtimes)
        guard flock(parent.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
        defer { flock(parent.fd, LOCK_UN) }
        // Losing the manifest makes discovery fall back to the bundled row. The
        // ordinary Install action can restore that file but may never swap out
        // an unregistered directory, even one with a matching owner marker.
        let operation: Operation
        if try parent.exists(Self.id), try !parent.directory(Self.id).exists(RuntimeStore.manifestName) {
            operation = .restoreManifest
        } else {
            operation = selection == nil ? .replace : .install
        }
        let old = try existing(parent: parent, operation: operation)
        // The runner holds a shared lease from launch until its guest tree exits.
        // Deny a busy replacement before copying and block new leases during repair.
        if let old, flock(old.fd, LOCK_EX | LOCK_NB) != 0 { throw Self.busy }
        defer { if let old { flock(old.fd, LOCK_UN) } }
        if let selection {
            try checkSelection(selection, against: reference)
        }

        // The list scans just the immediate children of Runtimes. Never expose a
        // staging runtime.json, even if the process exits just before the swap.
        let key = ".fex-staging-\(UUID().uuidString)"
        guard mkdirat(parent.fd, key, 0o700) == 0 else { throw Self.refused }
        let container = try parent.directory(key)
        defer { try? parent.removeTree(key, matching: container) }
        let scratch = store.paths.runtimes.appendingPathComponent(key, isDirectory: true)
        let stage = scratch.appendingPathComponent(Self.id, isDirectory: true)
        try FolderCopy.copy(source, to: stage, progress: progress)
        let candidate = try Directory(stage)
        progress.beginVerification(progress.totalBytes * (operation == .restoreManifest ? 2 : 1))
        defer { progress.endVerification() }
        try Self.compareTree(source, stage, progress: progress)
        try progress.checkFEXCancellation()
        var manifest = reference.manifest
        manifest.root = boundPath
        // The real build root in the bundled manifest may still exist. Only the
        // private staging copy gets a new authoritative root and owner marker.
        guard unlinkat(candidate.fd, RuntimeStore.manifestName, 0) == 0 else { throw Self.refused }
        try candidate.create(RuntimeStore.manifestName, data: JSONEncoder().encode(manifest))
        try verifyStagedRuntime(stage, source: source)
        try candidate.create(Self.marker, data: Data(boundPath.utf8))
        if operation == .restoreManifest {
            // Verify the entire surviving tree as data, including the marker.
            // Only the private, signed staging copy was used for hello/targets.
            try Self.compareTree(stage, destination, progress: progress, manifest: .absent)
        }
        try progress.checkFEXCancellation()

        // Neither a replaced installation nor a switched parent is an acceptable
        // overwrite target after potentially long file verification.
        let current = try existing(parent: parent, operation: operation)
        try Self.requireSame(parent, Directory(store.paths.runtimes))
        try Self.requireSame(container, parent.directory(key))
        try Self.requireSame(candidate, container.directory(Self.id))
        if let old, let current { try Self.requireSame(old, current) }
        if operation == .restoreManifest {
            guard let old, renameatx_np(candidate.fd, RuntimeStore.manifestName, old.fd,
                                        RuntimeStore.manifestName, UInt32(RENAME_EXCL)) == 0 else { throw Self.refused }
        } else {
            let flags = UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
            guard renameatx_np(container.fd, Self.id, parent.fd, Self.id, flags) == 0 else { throw Self.refused }
        }
        return WineRuntime(manifest: manifest, root: destination, kind: .managed)
    }

    private enum Operation { case install, replace, restoreManifest }

    private func existing(parent: Directory, operation: Operation) throws -> Directory? {
        let registered = store.runtime(id: Self.id)
        if operation == .install {
            guard registered?.kind == .bundled, try !parent.exists(Self.id) else { throw Self.refused }
            return nil
        }
        let path = try Directory.path(store.managedFEXFolder)
        let old = try parent.directory(Self.id)
        guard try old.read(Self.marker, limit: Int(PATH_MAX)) == Data(path.utf8) else { throw Self.refused }
        if operation == .restoreManifest {
            guard registered?.kind == .bundled, try !old.exists(RuntimeStore.manifestName) else { throw Self.refused }
            return old
        }
        guard registered?.kind == .managed, registered?.folder.path == store.managedFEXFolder.path,
              registered?.manifest.root == path, registered?.manifest.runner == "runner.py",
              let manifest = try? JSONDecoder().decode(RuntimeManifest.self,
                                                       from: old.read(RuntimeStore.manifestName, limit: 65536)),
              manifest == registered?.manifest else { throw Self.refused }
        return old
    }

    private static func requireSame(_ a: Directory, _ b: Directory) throws {
        var x = stat(), y = stat()
        guard fstat(a.fd, &x) == 0, fstat(b.fd, &y) == 0, x.st_dev == y.st_dev, x.st_ino == y.st_ino
        else { throw refused }
    }

    private func checkSelection(_ selected: URL, against reference: WineRuntime) throws {
        // The app itself can be root-owned. Its fixed layout and signature have
        // already been verified, and we still verify the entire staging copy.
        if try Directory.path(selected) == Directory.path(reference.folder) { return }
        let folder = try Directory(selected)
        let data = try folder.read(RuntimeStore.manifestName, limit: 65536)
        guard var m = try? JSONDecoder().decode(RuntimeManifest.self, from: data),
              m.root == nil || m.root?.hasPrefix("/") == true else { throw Self.refused }
        m.root = reference.folder.path
        guard m == reference.manifest else { throw Self.refused }
        try Self.compareTree(reference.folder, selected, progress: progress, manifest: .relocated)
    }

    enum RootManifest { case exact, relocated, absent }

    /// Compare every path and file against a fixed trusted tree. A link must have
    /// exactly the same relative text as in the app. Resolve only the reference
    /// link, never a user-selected link. The targets must stay in the runtime.
    static func compareTree(_ source: URL, _ other: URL, progress: CopyProgress,
                            manifest: RootManifest = .exact) throws {
        let fm = FileManager.default
        func visit(_ left: URL, _ right: URL, depth: Int) throws {
            try progress.checkFEXCancellation()
            guard depth < 128 else { throw refused }
            var names = try fm.contentsOfDirectory(atPath: left.path)
            if depth == 0, manifest == .absent {
                guard let index = names.firstIndex(of: RuntimeStore.manifestName) else { throw refused }
                names.remove(at: index)
            }
            let found = try fm.contentsOfDirectory(atPath: right.path)
            guard names.count == found.count, Set(names.map { Data($0.utf8) }) == Set(found.map { Data($0.utf8) })
            else { throw refused }
            for name in names {
                if manifest == .relocated && depth == 0 && name == RuntimeStore.manifestName { continue }
                let a = left.appendingPathComponent(name), b = right.appendingPathComponent(name)
                var x = stat(), y = stat()
                // Symlink permissions are not copied by createSymbolicLink and do not
                // grant execution. Compare their types and exact target strings instead.
                guard lstat(a.path, &x) == 0, lstat(b.path, &y) == 0,
                      x.st_mode & S_IFMT == y.st_mode & S_IFMT,
                      (x.st_mode & S_IFMT == S_IFLNK || x.st_mode == y.st_mode) else { throw refused }
                switch x.st_mode & S_IFMT {
                case S_IFDIR: try visit(a, b, depth: depth + 1)
                case S_IFLNK:
                    let link = try fm.destinationOfSymbolicLink(atPath: a.path)
                    guard !link.hasPrefix("/"), try fm.destinationOfSymbolicLink(atPath: b.path).utf8.elementsEqual(link.utf8),
                          let target = realpath(a.path, nil) else { throw refused }
                    defer { free(target) }
                    guard String(cString: target).hasPrefix(try Directory.path(source) + "/") else { throw refused }
                case S_IFREG:
                    guard x.st_size == y.st_size else { throw refused }
                    try checkContents(a, b, size: x.st_size, progress: progress)
                default: throw refused
                }
            }
        }
        try visit(source, other, depth: 0)
    }

    private static func checkContents(_ a: URL, _ b: URL, size: Int64, progress: CopyProgress) throws {
        func openFile(_ file: URL) throws -> FileHandle {
            let fd = try open(Directory.path(file), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw refused }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size
            else { close(fd); throw refused }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let x = try openFile(a), y = try openFile(b)
        var left = size
        while left > 0 {
            try progress.checkFEXCancellation()
            let count = min(Int(left), 1 << 20)
            guard let chunk = try x.read(upToCount: count), chunk.count == count,
                  try y.read(upToCount: count) == chunk else { throw refused }
            left -= Int64(count)
            progress.recordVerifiedBytes(Int64(count))
        }
    }

    private func verifyStagedRuntime(_ stage: URL, source: URL) throws {
        let display = "FineWine FEX Display.app"
        let libraries = try FileManager.default.contentsOfDirectory(atPath: stage.appendingPathComponent("graphics/lib").path)
        let binaries = [display, "bin/fexdarwin-run", "bin/FineWineRunnerPlan", "graphics/bin/virgl_test_server",
                        "graphics/libexec/virgl_render_server", "graphics/dxmt-native.framework/Versions/A/dxmt-native"]
            + libraries.filter { $0.hasSuffix(".dylib") }.map { "graphics/lib/" + $0 }
        try Self.verify("/usr/bin/codesign", ["--verify", "--strict"] + binaries.map { stage.appendingPathComponent($0).path })
        try Self.verify("/usr/bin/python3", ["-IB", source.appendingPathComponent("verify-images.py").path,
                                          "--graphics", stage.path])
        let client = RunnerClient(executable: stage.appendingPathComponent("runner.py"), runtimeID: Self.id)
        let hello = try client.hello(), targets = try client.targets()
        guard hello.isDarwinFEX, hello.has("fex.display.v1"), targets.hasSingleFEXTarget else { throw Self.refused }
    }

    private static func verify(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationReason == .exit, p.terminationStatus == 0 else { throw refused }
    }
}
