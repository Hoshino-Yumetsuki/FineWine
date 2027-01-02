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

    /// A cheap UI check, not authorization. The move reopens and verifies both ends under lock.
    public func fexMoveDestinations(for runtime: WineRuntime) -> [RuntimePlace] {
        FEXRuntimeMaintenance(store: self, progress: CopyProgress()).destinations(for: runtime)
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
        // This may be the only reachable copy of an interrupted move.
        guard try !parent.exists(receiptName) else { throw refused }
        let runtime = try parent.directory(id)
        guard flock(runtime.fd, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        defer { flock(runtime.fd, LOCK_UN) }
        guard let manifest = try? JSONDecoder().decode(RuntimeManifest.self,
                                                       from: runtime.read(RuntimeStore.manifestName, limit: 65536)),
              manifest.isRunner, manifest.id == id else { throw refused }
        let path = try Directory.path(store.managedFEXFolder)
        if manifest.root != path || (try? runtime.read(marker, limit: Int(PATH_MAX))) != Data(path.utf8) {
            guard try FileManager.default.contentsOfDirectory(atPath: path) == [RuntimeStore.manifestName] else { throw refused }
        }
        try parent.removeTree(id, matching: runtime)
    }

    func publish(selection: URL?) throws -> WineRuntime {
        do { return try stageAndPublish(selection: selection) }
        catch is Directory.Failure { throw Self.refused }
    }

    private func signedReference() throws -> WineRuntime {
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
        guard try !Directory.path(store.managedFEXFolder).hasPrefix(Directory.path(app) + "/") else { throw Self.refused }
        return reference
    }

    private func stageAndPublish(selection: URL?) throws -> WineRuntime {
        let reference = try signedReference()
        let source = reference.folder, destination = store.managedFEXFolder
        let boundPath = try Directory.path(destination)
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
        let scratch = try Scratch(in: parent)
        defer { scratch.discard() }
        let container = scratch.folder
        let stage = scratch.stage(in: store.paths.runtimes)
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
        try scratch.check()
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

    private struct Scratch {
        let parent, folder: Directory
        let key = ".fex-staging-\(UUID().uuidString)"

        init(in parent: Directory) throws {
            self.parent = parent
            guard mkdirat(parent.fd, key, 0o700) == 0 else { throw refused }
            folder = try parent.directory(key)
        }

        func stage(in url: URL) -> URL {
            url.appendingPathComponent(key, isDirectory: true).appendingPathComponent(id, isDirectory: true)
        }

        func check() throws { try requireSame(folder, parent.directory(key)) }
        func discard(matching runtime: Directory? = nil) {
            if let runtime, (try? folder.exists(id)) != false,
               (try? requireSame(runtime, folder.directory(id))) == nil { return }
            try? parent.removeTree(key, matching: folder)
        }
    }

    private func existing(parent: Directory, operation: Operation) throws -> Directory? {
        let registered = store.runtime(id: Self.id)
        // An unplugged or partially committed move must not be replaced by an
        // install or repair of the bundled fallback.
        guard try !parent.exists(Self.receiptName) else { throw Self.refused }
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
        guard registered?.kind == .managed, let folder = registered?.folder, try Directory.path(folder) == path,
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

    enum RootManifest { case exact, relocated, absent, managed }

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
            var found = try fm.contentsOfDirectory(atPath: right.path)
            if depth == 0, manifest == .managed {
                // The caller validates both path-bound files through the locked descriptor.
                guard let index = found.firstIndex(of: marker) else { throw refused }
                found.remove(at: index)
            }
            guard names.count == found.count, Set(names.map { Data($0.utf8) }) == Set(found.map { Data($0.utf8) })
            else { throw refused }
            for name in names {
                if (manifest == .relocated || manifest == .managed) && depth == 0 && name == RuntimeStore.manifestName { continue }
                let a = left.appendingPathComponent(name), b = right.appendingPathComponent(name)
                var x = stat(), y = stat()
                // Symlink permissions are not copied by createSymbolicLink and do not
                // grant execution. Compare their types and exact target strings instead.
                guard lstat(a.path, &x) == 0, lstat(b.path, &y) == 0,
                      x.st_mode & S_IFMT == y.st_mode & S_IFMT,
                      (x.st_mode & S_IFMT == S_IFLNK || x.st_mode == y.st_mode) else { throw refused }
                if manifest == .managed {
                    guard y.st_uid == getuid(), y.st_mode & S_IFMT != S_IFREG || y.st_nlink == 1 else { throw refused }
                }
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

    private func verifyStagedRuntime(_ stage: URL, source: URL, probe: URL? = nil) throws {
        let display = "FineWine FEX Display.app"
        let libraries = try FileManager.default.contentsOfDirectory(atPath: stage.appendingPathComponent("graphics/lib").path)
        let binaries = [display, "bin/fexdarwin-run", "bin/FineWineRunnerPlan", "graphics/bin/virgl_test_server",
                        "graphics/libexec/virgl_render_server", "graphics/dxmt-native.framework/Versions/A/dxmt-native"]
            + libraries.filter { $0.hasSuffix(".dylib") }.map { "graphics/lib/" + $0 }
        try Self.verify("/usr/bin/codesign", ["--verify", "--strict"] + binaries.map { stage.appendingPathComponent($0).path })
        try Self.verify("/usr/bin/python3", ["-IB", source.appendingPathComponent("verify-images.py").path,
                                          "--graphics", stage.path])
        let client = RunnerClient(executable: (probe ?? stage).appendingPathComponent("runner.py"), runtimeID: Self.id)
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

// MARK: Moving an owned installation

extension FEXRuntimeMaintenance {
    // An external registration alone never grants permission to delete its
    // directory. Bind the copy we published to this Mac, the drive and its
    // directory inode, independently of its mutable mount path and manifest.
    private static let receiptName = ".finewine-fex-location"
    private struct Receipt: Codable {
        let uuid, path: String
        let folder: DarwinFEXPlacement.Identity
        // Present only while moving back. Discovery prefers a published local
        // copy, but a matching marker alone must not make it a resumable move.
        let returning: DarwinFEXPlacement.Identity?

        static func file(in local: Directory) throws -> Record<Self> {
            try Record(root: local, name: receiptName, limit: 16384)
        }
    }

    private static var unavailable: FineWineError { FineWineError(tr("error.destination_unavailable")) }

    /// Use the existing drive registration *and* its on-disk UUID note. Never
    /// discover, register or create a FineWine root as a side effect of moving.
    private struct Drive {
        let uuid: String
        let root: Directory
        let folder: URL

        init(_ uuid: String, in store: RuntimeStore) throws {
            let drives = PrefixDriveStore(paths: store.paths, volumes: store.volumes)
            let local = try Directory(store.paths.root)
            let data = try local.read(drives.file.lastPathComponent, limit: 4 << 20)
            let saved = try JSONDecoder().decode(PrefixDriveStore.Saved.self, from: data)
            guard !uuid.isEmpty, uuid != "custom", saved.drives.filter({ $0.uuid == uuid }).count == 1 else {
                throw unavailable
            }
            let mounted = store.volumes.mounted().filter { $0.uuid == uuid }
            guard mounted.count == 1, let volume = mounted.first, volume.prefixProblem == nil,
                  volume.root.standardizedFileURL.path != "/", Self.safePath(volume.root) else { throw unavailable }
            let parent = RuntimeStore.runtimesFolder(on: volume)
            let root = try Directory(parent.deletingLastPathComponent())
            let note = try root.read(PrefixDriveStore.markerName, limit: 4096)
            guard try JSONDecoder().decode([String: String].self, from: note)["volume"] == uuid,
                  let mountedRoot = store.volumes.volume(containing: parent.deletingLastPathComponent()),
                  mountedRoot.uuid == uuid, mountedRoot.root.path == volume.root.path else { throw unavailable }
            _ = try root.device()
            self.uuid = uuid
            self.root = root
            self.folder = parent.appendingPathComponent(id, isDirectory: true)
            if try root.exists(RuntimeStore.runtimesFolderName) { _ = try runtimes() }
        }

        static func safePath(_ url: URL) -> Bool {
            ShaderPreparation.isLocalShaderPath(url) && !DarwinFEXDrive.isInState(url) &&
                !url.pathComponents.contains { $0.lowercased().hasSuffix(".app") }
        }

        func runtimes(create: Bool = false) throws -> Directory {
            let parent = try root.directory(RuntimeStore.runtimesFolderName, create: create)
            guard try root.device() == parent.device() else { throw refused }
            return parent
        }

        func check(_ parent: Directory, in store: RuntimeStore) throws {
            let current = try Drive(uuid, in: store)
            guard folder.path == current.folder.path else { throw unavailable }
            try requireSame(root, current.root)
            try requireSame(parent, current.runtimes())
        }

        func owns(_ receipt: Receipt, _ directory: Directory) throws -> Bool {
            try receipt.uuid == uuid && receipt.path == folder.path && receipt.folder == DarwinFEXPlacement.Identity(directory)
        }
    }

    /// Other explicit external registrations retain their existing discovery
    /// semantics. Only an owned move has a receipt. Never probe a runner here.
    static func acceptsRegistration(_ url: URL, in store: RuntimeStore) -> Bool {
        do {
            let local = try Directory(store.paths.runtimes)
            guard let receipt = try Receipt.file(in: local).value, receipt.path == url.path else { return true }
            let drive = try Drive(receipt.uuid, in: store)
            let folder = try drive.runtimes().directory(id)
            guard try drive.owns(receipt, folder) else { return false }
            let manifest = try ownedManifest(folder, at: url)
            // RuntimeRow may ask for hello immediately after discovery. A disk
            // reattached with a changed script must not supply that executable.
            guard let reference = store.bundledFEXRuntime else { return false }
            var expected = reference.manifest
            expected.root = try Directory.path(url)
            return try manifest == expected && matchesRunner(folder, reference: reference)
        } catch { return false }
    }

    private static func matchesRunner(_ folder: Directory, reference: WineRuntime) throws -> Bool {
        try folder.read("runner.py", limit: 1 << 20) == Data(contentsOf: reference.folder.appendingPathComponent("runner.py"))
    }

    /// Remove on an external row means forget, never delete the external tree.
    static func forgetReceipt(for path: String, in store: RuntimeStore) {
        guard let local = try? Directory(store.paths.runtimes), let receipt = try? Receipt.file(in: local).value,
              receipt.path == path || URL(fileURLWithPath: receipt.path).standardizedFileURL.path == path else { return }
        _ = unlinkat(local.fd, receiptName, 0)
    }

    private static func ownedManifest(_ folder: Directory, at url: URL) throws -> RuntimeManifest {
        let path = try Directory.path(url)
        guard try folder.read(marker, limit: Int(PATH_MAX)) == Data(path.utf8) else { throw refused }
        let data = try folder.read(RuntimeStore.manifestName, limit: 65536)
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: data)
        guard manifest.id == id, manifest.isRunner, manifest.runner == "runner.py", manifest.root == path,
              let contents = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
              try contents.isEqual(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))) else { throw refused }
        return manifest
    }

    private func owned(_ runtime: WineRuntime, reference: WineRuntime) throws -> Directory {
        var expected = reference.manifest
        expected.root = try Directory.path(runtime.folder)
        let folder = try Directory(runtime.folder)
        guard runtime.manifest == expected, try Self.ownedManifest(folder, at: runtime.folder) == expected,
              try Self.matchesRunner(folder, reference: reference),
              try folder.device() == Directory(runtime.folder.deletingLastPathComponent()).device() else { throw Self.refused }
        return folder
    }

    func destinations(for runtime: WineRuntime) -> [RuntimePlace] {
        guard runtime.id == Self.id, runtime.isRunner, runtime.kind != .bundled,
              Drive.safePath(store.paths.runtimes), let reference = store.bundledFEXRuntime else { return [] }
        do {
            let local = try Directory(store.paths.runtimes)
            let receipt = try Receipt.file(in: local).value
            let registry = try Self.registry(in: store).value ?? []
            if runtime.kind == .external {
                guard let receipt, receipt.path == runtime.folder.path,
                      try Drive(receipt.uuid, in: store).owns(receipt, owned(runtime, reference: reference)) else { return [] }
                if try !local.exists(Self.id) { return registry.contains(receipt.path) ? [.thisMac] : [] }
                guard let returning = receipt.returning, try DarwinFEXPlacement.Identity(local.directory(Self.id)) == returning
                else { return [] }
                return [.thisMac]
            }
            guard try Directory.path(runtime.folder) == Directory.path(store.managedFEXFolder) else { return [] }
            let folder = try owned(runtime, reference: reference)
            if let receipt, let returning = receipt.returning {
                let drive = try Drive(receipt.uuid, in: store)
                let disk = try drive.runtimes()
                guard receipt.path == drive.folder.path, try DarwinFEXPlacement.Identity(folder) == returning else { return [] }
                if try disk.exists(Self.id) {
                    guard try drive.owns(receipt, disk.directory(Self.id)) else { return [] }
                } else if registry.contains(receipt.path) { return [] }
                return [.thisMac]
            }
            return store.volumes.mounted().compactMap { volume in
                guard let uuid = volume.uuid, let drive = try? Drive(uuid, in: store) else { return nil }
                if let receipt, receipt.uuid != uuid || receipt.path != drive.folder.path { return nil }
                if let parent = try? drive.runtimes(), (try? parent.exists(Self.id)) != false {
                    guard let receipt, let existing = try? parent.directory(Self.id),
                          (try? drive.owns(receipt, existing)) == true else { return nil }
                } else if registry.contains(drive.folder.path) { return nil }
                return .drive(uuid)
            }
        } catch { return [] }
    }

    func move(_ runtime: WineRuntime, to url: URL) throws -> WineRuntime {
        try progress.checkFEXCancellation()
        guard runtime.id == Self.id, runtime.isRunner, let path = try? Directory.path(url),
              let place = destinations(for: runtime).first(where: {
                  guard let target = store.targetDirectory(for: $0, runtimeID: Self.id, volumes: store.volumes) else { return false }
                  return (try? Directory.path(target)) == path
              }) else { throw Self.refused }
        return try move(runtime, to: place)
    }

    func move(_ runtime: WineRuntime, to place: RuntimePlace) throws -> WineRuntime {
        try progress.checkFEXCancellation()
        guard runtime.id == Self.id, runtime.isRunner, Drive.safePath(store.paths.runtimes) else { throw Self.refused }
        do {
            let local = try Directory(store.paths.runtimes)
            guard flock(local.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
            defer { flock(local.fd, LOCK_UN) }
            let location = try Receipt.file(in: local)
            let uuid: String
            switch (runtime.kind, place) {
            case (.managed, .drive(let drive)) where location.value?.returning == nil: uuid = drive
            case (.managed, .thisMac) where location.value?.returning != nil, (.external, .thisMac):
                guard let receipt = location.value else { throw Self.refused }
                uuid = receipt.uuid
            default: throw Self.refused
            }
            let drive = try Drive(uuid, in: store)
            return try relocate(runtime, outbound: place != .thisMac, local: local, drive: drive, location: location)
        } catch is Directory.Failure { throw Self.refused }
        catch is DecodingError { throw Self.refused }
    }
}

extension FEXRuntimeMaintenance {
    // Both the registry and the receipt live on this Mac. Keep the original
    // bytes (or absence) until retirement; undo must not need space or re-encode.
    private struct Record<Value: Decodable> {
        let root: Directory
        let name: String
        let limit: Int
        let original: Data?
        let value: Value?

        init(root: Directory, name: String, limit: Int) throws {
            self.root = root
            self.name = name
            self.limit = limit
            original = try root.exists(name) ? root.read(name, limit: limit) : nil
            value = try original.map { try JSONDecoder().decode(Value.self, from: $0) }
        }

        func check(_ expected: Data?) throws {
            let current = try root.exists(name) ? root.read(name, limit: limit) : nil
            guard current == expected else { throw refused }
        }

        func update(_ data: Data, staging: Directory, rollback: Bool = false) throws {
            guard data.count <= limit else { throw refused }
            if !rollback { try staging.create(name, data: data) }
            else if let original, try staging.read(name, limit: limit) != original { throw refused }
            try check(rollback ? data : original)
            let from = rollback ? root : staging, to = rollback ? staging : root
            let flags = UInt32(original == nil ? RENAME_EXCL : RENAME_SWAP)
            guard renameatx_np(from.fd, name, to.fd, name, flags) == 0 else { throw refused }
        }
    }

    private static func registry(in store: RuntimeStore) throws -> Record<[String]> {
        try Record(root: Directory(store.paths.root), name: store.paths.externalRuntimes.lastPathComponent, limit: 4 << 20)
    }

    private func relocate(_ selection: WineRuntime, outbound: Bool, local: Directory, drive: Drive,
                          location: Record<Receipt>) throws -> WineRuntime {
        let registry = try Self.registry(in: store)
        let before = registry.value ?? []
        let path = drive.folder.path
        let others = before.filter { $0 != path }
        guard before.count - others.count <= 1, !others.contains(where: {
            let url = URL(fileURLWithPath: $0, isDirectory: true)
            return url.lastPathComponent.caseInsensitiveCompare(Self.id) == .orderedSame ||
                RuntimeStore.readManifest(in: url)?.id == Self.id
        }) else { throw Self.refused }
        // Discovery deduplicates FEX rows. Retiring the selected one must
        // never activate an unrelated registration hidden behind that row.
        for dir in try FileManager.default.contentsOfDirectory(at: store.paths.runtimes, includingPropertiesForKeys: nil)
            where dir.lastPathComponent != Self.id && RuntimeStore.readManifest(in: dir)?.id == Self.id {
            throw Self.refused
        }
        let receipt = location.value
        if let receipt {
            guard receipt.uuid == drive.uuid, receipt.path == path else { throw Self.refused }
        } else if !outbound || before != others { throw Self.refused }

        let reference = try signedReference()
        func copy(at url: URL, kind: WineRuntime.Kind) throws -> WineRuntime {
            var manifest = reference.manifest
            manifest.root = try Directory.path(url)
            return WineRuntime(manifest: manifest, root: url, kind: kind)
        }
        let managed = try copy(at: store.managedFEXFolder, kind: .managed)
        let external = try copy(at: drive.folder, kind: .external)
        let runtime = outbound ? managed : external, result = outbound ? external : managed
        let resumingReturn = try !outbound && local.exists(Self.id)
        let visible = resumingReturn ? managed : runtime
        guard selection == runtime || selection == visible, store.runtime(id: Self.id) == visible else { throw Self.refused }
        func checkRoots(_ disk: Directory) throws {
            try drive.check(disk, in: store)
            try Self.requireSame(registry.root, Directory(store.paths.root))
            try Self.requireSame(local, Directory(store.paths.runtimes))
            try progress.checkFEXCancellation()
        }
        if resumingReturn, receipt?.returning == nil { throw Self.refused }
        if resumingReturn, try !drive.runtimes().exists(Self.id) {
            // The last rename committed but receipt cleanup was interrupted.
            guard before == others else { throw Self.refused }
            let disk = try drive.runtimes()
            guard flock(disk.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
            defer { flock(disk.fd, LOCK_UN) }
            let returned = try owned(managed, reference: reference)
            guard flock(returned.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
            defer { flock(returned.fd, LOCK_UN) }
            try Self.compareTree(reference.folder, managed.folder, progress: progress, manifest: .managed)
            try checkRoots(disk)
            try Self.requireSame(returned, owned(managed, reference: reference))
            try location.check(location.original)
            try registry.check(registry.original)
            try progress.checkFEXCancellation()
            guard try DarwinFEXPlacement.Identity(returned) == receipt?.returning, try !disk.exists(Self.id),
                  unlinkat(local.fd, Self.receiptName, 0) == 0 else { throw Self.refused }
            return managed
        }
        let original = try Directory(runtime.folder)
        guard flock(original.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
        defer { flock(original.fd, LOCK_UN) }
        try Self.requireSame(original, owned(runtime, reference: reference))
        try Self.compareTree(reference.folder, runtime.folder, progress: progress, manifest: .managed)
        let disk = try drive.runtimes(create: outbound)
        guard flock(disk.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
        defer { flock(disk.fd, LOCK_UN) }
        let from = outbound ? local : disk, to = outbound ? disk : local
        try Self.requireSame(original, from.directory(Self.id))
        let exists = try to.exists(Self.id)
        if !outbound {
            guard exists == resumingReturn, exists || before != others, let receipt, try drive.owns(receipt, original)
            else { throw Self.refused }
        } else if exists && receipt == nil {
            throw FineWineError(tr("error.path_exists", path))
        } else if !exists && before != others { throw Self.refused }

        let temp = try Scratch(in: to)
        var staged: Directory?
        defer { temp.discard(matching: staged) }
        let candidate: Directory
        if exists {
            // Resume only the exact published inode, in either direction.
            candidate = try owned(result, reference: reference)
            guard let receipt, try (outbound ? drive.owns(receipt, candidate) :
                                     DarwinFEXPlacement.Identity(candidate) == receipt.returning) else { throw Self.refused }
        } else {
            candidate = try stageMove(runtime, to: result, in: temp, reference: reference)
        }
        staged = candidate
        guard flock(candidate.fd, LOCK_EX | LOCK_NB) == 0 else { throw Self.busy }
        defer { flock(candidate.fd, LOCK_UN) }
        if exists { try Self.compareTree(reference.folder, result.folder, progress: progress, manifest: .managed) }

        func checkSource() throws {
            try checkRoots(disk)
            try Self.requireSame(original, owned(runtime, reference: reference))
            try temp.check()
        }
        guard store.runtime(id: Self.id) == visible else { throw Self.refused }
        try checkSource()
        try Self.requireSame(candidate, (exists ? to : temp.folder).directory(Self.id))
        try location.check(location.original)
        try registry.check(registry.original)
        try progress.checkFEXCancellation()

        // Keep runtime.json below the discovery level until publication, and
        // retain both metadata backups on this Mac even for an inbound move.
        let retired = try Scratch(in: from)
        defer { retired.discard(matching: original) }
        let backup = outbound ? retired.folder : temp.folder
        let after = outbound ? (before == others ? before + [path] : before) : others
        let registration = try JSONEncoder().encode(after)
        let proof: Data
        if exists {
            guard let saved = location.original else { throw Self.refused }
            proof = saved
        } else {
            let next = try Receipt(uuid: drive.uuid, path: path, folder: DarwinFEXPlacement.Identity(outbound ? candidate : original),
                                   returning: outbound ? nil : DarwinFEXPlacement.Identity(candidate))
            proof = try JSONEncoder().encode(next)
            try location.update(proof, staging: backup)
        }
        var published = false, registered = false
        func rollback() throws {
            if registered { try registry.update(registration, staging: backup, rollback: true) }
            guard !exists else { return }
            if published {
                // A detached source descriptor can still be open. Never discard
                // the only reachable copy or an unrelated replacement at either end.
                try Self.requireSame(original, owned(runtime, reference: reference))
                try Self.requireSame(candidate, owned(result, reference: reference))
                // Cancellation stops the move, not the ownership check for deletion.
                try Self.compareTree(reference.folder, result.folder, progress: CopyProgress(), manifest: .managed)
                try Self.requireSame(original, owned(runtime, reference: reference))
                try temp.check()
                try Self.renameRuntime(from: to, to: temp.folder, matching: candidate)
            }
            try location.update(proof, staging: backup, rollback: true)
        }
        do {
            if !exists {
                try progress.checkFEXCancellation()
                try Self.renameRuntime(from: temp.folder, to: to, matching: candidate)
                published = true
            }
            try checkSource()
            try Self.requireSame(candidate, owned(result, reference: reference))
            try location.check(proof)
            try progress.checkFEXCancellation()
            if before != after {
                try registry.update(registration, staging: backup)
                registered = true
            }
            try drive.check(disk, in: store)
            // Neither a modified destination nor new files in the source can
            // authorize retirement, even if the two root inodes haven't changed.
            try Self.compareTree(reference.folder, result.folder, progress: progress, manifest: .managed)
            try Self.compareTree(reference.folder, runtime.folder, progress: progress, manifest: .managed)
            // Flush the published name and registration before giving up the
            // original. A failed flush is still on the reversible side of commit.
            guard fcntl(to.fd, F_FULLFSYNC) == 0, fcntl(registry.root.fd, F_FULLFSYNC) == 0 else { throw Self.unavailable }
            try checkSource()
            try Self.requireSame(candidate, owned(result, reference: reference))
            try location.check(proof)
            try registry.check(registered ? registration : registry.original)
            try retired.check()
            try progress.checkFEXCancellation()
            try Self.renameRuntime(from: from, to: retired.folder, matching: original)
        } catch {
            // If the drive or a replacement prevents undo, keep the published
            // copy and its receipt for a verified retry rather than guessing.
            try rollback()
            throw error
        }
        // The source rename committed. An interrupted unlink is resumable
        // from the managed row; never clear a different receipt by path.
        if !outbound, (try? location.check(proof)) != nil { _ = unlinkat(local.fd, Self.receiptName, 0) }
        return result
    }

    private static func renameRuntime(from: Directory, to: Directory, matching folder: Directory) throws {
        try requireSame(folder, from.directory(id))
        guard renameatx_np(from.fd, id, to.fd, id, UInt32(RENAME_EXCL)) == 0 else { throw refused }
    }

    private func stageMove(_ runtime: WineRuntime, to result: WineRuntime, in temp: Scratch,
                           reference: WineRuntime) throws -> Directory {
        let stage = temp.stage(in: result.folder.deletingLastPathComponent())
        var volume = statfs()
        guard fstatfs(temp.folder.fd, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY | MNT_NOEXEC) == 0,
              let free = DarwinFEXStorage.availableBytes(on: volume) else { throw Self.unavailable }
        let bytes = FolderCopy.measure(runtime.folder).bytes
        guard free >= bytes else {
            throw FineWineError(tr("move.err_low_space", result.folder.path,
                                   ByteCountFormatter.string(fromByteCount: free, countStyle: .file),
                                   ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
        }
        try progress.checkFEXCancellation()
        progress.beginStage(bytes)
        try Self.requireSame(temp.folder, Directory(stage.deletingLastPathComponent()))
        // Scratch owns cleanup by descriptor. A path-based cleanup after an
        // unplug could otherwise delete a replacement at the old mount point.
        try FolderCopy.copyTree(runtime.folder, to: stage, progress: progress)
        let candidate = try temp.folder.directory(Self.id)
        try Self.requireSame(candidate, Directory(stage))
        progress.beginVerification(progress.totalBytes)
        defer { progress.endVerification() }
        try Self.compareTree(reference.folder, stage, progress: progress, manifest: .managed)
        guard try Self.ownedManifest(candidate, at: runtime.folder) == runtime.manifest,
              unlinkat(candidate.fd, RuntimeStore.manifestName, 0) == 0,
              unlinkat(candidate.fd, Self.marker, 0) == 0 else { throw Self.refused }
        try candidate.create(RuntimeStore.manifestName, data: JSONEncoder().encode(result.manifest))
        try progress.checkFEXCancellation()
        // Treat both disks as data. Even the hello/targets probe is run from
        // the sealed companion, never from a removable volume.
        try verifyStagedRuntime(stage, source: reference.folder, probe: reference.folder)
        try candidate.create(Self.marker, data: Data(try Directory.path(result.folder).utf8))
        return candidate
    }
}
