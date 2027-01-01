// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// A selection is an explicit program folder, not permission to clone a Wine installation.
/// It carries no launcher arguments, shortcuts, registry commands or host mappings.
public struct FEXBottleProgram: Sendable, Equatable {
    fileprivate typealias Directory = DarwinFEXLocalDirectory
    public let bottle: CrossOverBottle
    public let executable: URL
    public let folder: URL
    fileprivate let parts: [String]
    fileprivate let rootIndex: Int
    private let identity: Identity

    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int

        init(_ fd: Int32) throws {
            var item = stat()
            guard fstat(fd, &item) == 0, item.st_uid == getuid(), item.st_mode & 0o022 == 0 else { throw invalid }
            device = item.st_dev
            inode = item.st_ino
            seconds = item.st_ctimespec.tv_sec
            nanos = item.st_ctimespec.tv_nsec
        }
    }

    fileprivate static var invalid: FineWineError { FineWineError(tr("bottle.fex_invalid")) }

    /// Only a private, local directory below drive_c. In e.g. Games/Title/Bin/Game.exe
    /// the user reviews and imports Games/Title, never all of Games or just Bin.
    public init?(bottle: CrossOverBottle, executable: URL) {
        guard bottle.is64Bit, !executable.hasDirectoryPath, executable.pathExtension.lowercased() == "exe",
              executable.query == nil, executable.fragment == nil,
              ShaderPreparation.isLocalShaderPath(executable), !DarwinFEXDrive.isInState(executable),
              let base = try? Directory.path(bottle.driveC), let path = try? Directory.path(executable),
              path.hasPrefix(base + "/") else { return nil }
        let parts = String(path.dropFirst(base.count + 1)).components(separatedBy: "/")
        guard parts.count >= 2, parts.count <= 64, parts.allSatisfy({
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") && $0.utf8.count <= 255
        }),
              let first = parts.first?.lowercased(),
              !["windows", "users", "programdata", "documents and settings", "finewineinput", "$recycle.bin",
                "system volume information", "perflogs", "recovery", "temp", "dosdevices"].contains(first)
        else { return nil }
        let boundary = ["program files", "program files (x86)", "games"].contains(first) ? 1 : 0
        guard parts.count > boundary + 1,
              !["common files", "windows nt", "internet explorer"].contains(parts[boundary].lowercased()) else { return nil }
        // A vendor or library directory may contain unrelated programs. Only
        // step out of conventional binary subdirectories, and show the full
        // resulting folder in the sheet before the user confirms the import.
        var index = parts.count - 2
        while index > boundary, ["bin", "bin64", "binaries", "x64", "win64"].contains(parts[index].lowercased()) {
            index -= 1
        }
        guard parts[index].lowercased() != "home",
              FEXProgramDraft.guestPath("C:\\" + parts.joined(separator: "\\"), directory: false) != nil else { return nil }
        self.bottle = bottle
        self.executable = executable
        self.parts = parts
        self.rootIndex = index
        folder = parts[...index].reduce(bottle.driveC) { $0.appendingPathComponent($1, isDirectory: true) }
        guard let identity = try? Self.executableIdentity(bottle: bottle, executable: executable, parts: parts) else { return nil }
        self.identity = identity
    }

    private static func executableIdentity(bottle: CrossOverBottle, executable: URL, parts: [String]) throws -> Identity {
        let source = try Directory(bottle.directory), device = try source.device()
        let headers = try CrossOverBottle.registryHeader(in: source).split(whereSeparator: \.isNewline)
        guard try !source.exists(PrefixStore.metadataName), try !source.exists(DarwinFEXSnapshot.sentinel),
              headers.first == "WINE REGISTRY Version 2", headers.filter({ $0.hasPrefix("#arch=") }) == ["#arch=win64"],
              let leaf = parts.last else { throw invalid }
        var folder = source
        for name in ["drive_c"] + parts.dropLast() {
            folder = try folder.directory(name)
            guard try folder.device() == device else { throw invalid }
        }
        let fd = withExtendedLifetime(folder) {
            openat(folder.fd, leaf, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_nlink == 1,
              OpenedFileInput(executable, descriptor: fd)?.kind == .amd64 else { throw invalid }
        return try Identity(fd)
    }

    fileprivate func source() throws -> (parent: Directory, version: WindowsVersion?) {
        guard try Self.executableIdentity(bottle: bottle, executable: executable, parts: parts) == identity else { throw Self.invalid }
        let root = try Directory(bottle.directory)
        guard try root.device() == identity.device else { throw Self.invalid }
        var parent = try root.directory("drive_c")
        for name in parts.prefix(rootIndex) { parent = try parent.directory(name) }
        guard try parent.device() == identity.device else { throw Self.invalid }
        // Import a closed enum, never arbitrary registry keys or the environment.
        var version: WindowsVersion?
        if try root.exists("user.reg") {
            let bytes = try root.read("user.reg", limit: 16 << 20)
            guard let text = String(data: bytes, encoding: .utf8), !bytes.contains(0) else { throw Self.invalid }
            version = WineRegistryReader(text: text).string(key: PrefixRegistrySnapshot.wineKey, name: "Version")
                .flatMap(WindowsVersion.init(rawValue:))
        }
        return (parent, version)
    }
}

extension PrefixService {
    /// The caller must already have explicitly selected a registered FEX runtime and an EXE.
    /// The two queries below are for that runtime, not executables inside the source bottle.
    public func importFEXBottleProgram(_ program: FEXBottleProgram, name: String, runtime: WineRuntime,
                                       progress: CopyProgress = CopyProgress(),
                                       stage: (@Sendable (String) -> Void)? = nil) throws -> Prefix {
        func checkTarget() throws {
            guard runtime.id == RuntimeStore.fexRunnerID, runtime.isRunner, runtimes.runtime(id: runtime.id) == runtime,
                  runtime.isUsable, let hello = runtime.runnerHello, hello.isDarwinFEX,
                  hello.fexSettingsFeatures?.contains(.registry) == true else {
                throw FineWineError(tr("error.destination_unavailable"))
            }
            let targets = try runnerTargets(for: runtime)
            guard targets.hasSingleFEXTarget else {
                throw FineWineError(tr("runner.fex.targets_err"))
            }
            guard findProcesses(program.bottle.directory).isEmpty else {
                throw FineWineError(tr("bottle.err_running", program.bottle.name))
            }
        }
        try progress.checkFEXCancellation()
        try checkTarget()
        return try prefixes.importFEXBottleProgram(program, name: name, progress: progress, stage: stage, verify: checkTarget)
    }
}

extension PrefixStore {
    /// A desktop listing and private UUID home, published in the same order as Restore as New.
    /// The runner performs its normal first boot. No donor system hive, dosdevices or 'ready' marker.
    func importFEXBottleProgram(_ program: FEXBottleProgram, name: String, progress: CopyProgress,
                                stage: (@Sendable (String) -> Void)? = nil, verify: () throws -> Void) throws -> Prefix {
        typealias Directory = DarwinFEXLocalDirectory
        let name = try Self.validatedName(name)
        func checkName() throws {
            guard !takenNames().contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw FineWineError(tr("error.prefix_exists", name))
            }
        }
        try checkName()
        return try longOperation {
            do {
                try progress.checkFEXCancellation()
                let states = try fexSnapshotStates ?? DarwinFEXShaderCaches()
                let volume = fexCreationVolume ?? DarwinFEXCreationVolume()
                let sourcePath = try Directory.path(program.bottle.directory).lowercased() + "/"
                for location in [paths.prefixes, states.root] {
                    let destination = try Directory.path(location).lowercased() + "/"
                    guard !destination.hasPrefix(sourcePath), !sourcePath.hasPrefix(destination) else { throw FEXBottleProgram.invalid }
                }
                stage?(tr("bottle.stage_measuring"))
                let source = try program.source(), leaf = program.parts[program.rootIndex]
                let tree = DarwinFEXTreeCopy(progress: progress)
                let before = try tree.fingerprint(leaf, from: source.parent, contents: false)
                let size = try tree.measureTree(leaf, from: source.parent)
                let free = try volume.freeBytes(metadataFolder: paths.prefixes)
                guard free >= Self.minimumFreeBytes, free - Self.minimumFreeBytes >= size.bytes else {
                    let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                    throw FineWineError(tr("bottle.err_space", program.bottle.name, format(size.bytes),
                                           format(max(0, free - Self.minimumFreeBytes))))
                }
                var metadata = PrefixMetadata(name: name, runtimeID: RuntimeStore.fexRunnerID, createdAt: Self.now())
                metadata.runnerTarget = RuntimeStore.fexTarget
                metadata.settings.keepFEXDownloadsInPrefix = true
                if let version = source.version { metadata.settings.windowsVersion = version }
                let uuid = metadata.id.uuidString.lowercased(), final = Self.folderName(for: name, id: metadata.id)
                let directory = paths.prefixes.appendingPathComponent(final, isDirectory: true)
                let root = try Directory.ensure(states.root), listing = try Directory.ensure(paths.prefixes)
                _ = try root.device(requirePrivate: true)
                _ = try listing.device()
                guard try !root.exists(uuid), try !listing.exists(final) else { throw FEXBottleProgram.invalid }
                var guest = try DarwinFEXDuplicate.Stage(in: root, id: uuid)
                defer { guest.discard() }
                var entry = try DarwinFEXDuplicate.Stage(in: listing, id: uuid)
                defer { entry.discard() }
                guard flock(guest.folder.fd, LOCK_EX | LOCK_NB) == 0 else { throw FineWineError(tr("runner.fex.busy")) }
                try guest.folder.create("runner.owner", data: Data(try Directory.path(directory).utf8))
                try DarwinFEXSnapshotWork.record(.newPrefix, token: metadata.id, entry: entry, guest: guest)
                var target = guest.folder
                for part in ["home", "prefix", "drive_c"] + program.parts.prefix(program.rootIndex) {
                    target = try target.directory(part, create: true)
                }
                stage?(tr("bottle.stage_copying"))
                progress.beginStage(size.bytes)
                try tree.copyTree(leaf, from: source.parent, to: target)
                let staged = states.root.appendingPathComponent(guest.name, isDirectory: true)
                let drive = try DarwinFEXDrive.openLocked(stateFD: guest.folder.fd, url: staged).drive
                var draft = FEXProgramDraft()
                draft.executable = try drive.executable(program.parts)
                metadata.programs = [try draft.program(in: metadata).get()]
                try entry.folder.create(Self.metadataName, data: Self.encoder.encode(metadata))
                try verify()
                try checkName()
                let current = try program.source()
                guard current.version == source.version, progress.copiedBytes == size.bytes,
                      try DarwinFEXDuplicate.same(source.parent, current.parent),
                      try tree.fingerprint(leaf, from: source.parent, contents: false) == before,
                      try DarwinFEXDuplicate.same(root, Directory(states.root)),
                      try DarwinFEXDuplicate.same(listing, Directory(paths.prefixes)) else { throw FEXBottleProgram.invalid }
                try progress.checkFEXCancellation()
                try guest.publish(as: uuid)
                try entry.publish(as: final)
                guest.committed = true
                entry.committed = true
                DarwinFEXSnapshotWork.clear(entry.folder)
                DarwinFEXSnapshotWork.clear(guest.folder)
                return Prefix(metadata: metadata, directory: directory)
            } catch let error as FineWineError { throw error }
            catch let error as POSIXError { throw FineWineError(error.localizedDescription) }
            catch { throw FEXBottleProgram.invalid }
        }
    }
}
