// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Inspect only the local UUID tree. No runner handshake, process lookup, repair or guest file scan.
/// The shader-cache lookup intentionally combines all owner failures; diagnostics distinguish a
/// conflicting identity from unsafe files and take a shared lock *before* reading runner.owner.
struct DarwinFEXHealth {
    private typealias Directory = DarwinFEXLocalDirectory
    private enum Failure: Error { case conflict, busy, unsafe }
    private struct Identity: Decodable { let id: UUID; let runtimeID, runnerTarget: String? }
    private let root: (home: URL, url: URL)?

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment) {
        root = try? DarwinFEXShaderCaches.stateRoot(environment: environment, home: home, isolated: isolated)
    }

    func check(_ prefix: Prefix, freeBytes: (URL) -> Int64?) -> [PrefixHealth.Finding] {
        do {
            return try inspect(prefix, freeBytes: freeBytes)
        } catch Failure.conflict {
            return [.init(kind: .fexIdentityConflict, severity: .problem, detail: tr("runner.fex.health_conflict"))]
        } catch Failure.busy {
            return [.init(kind: .fexBusy, severity: .notice, detail: tr("runner.fex.busy"))]
        } catch {
            return [.init(kind: .fexUntrusted, severity: .problem, detail: tr("runner.fex.health_untrusted"))]
        }
    }

    private func inspect(_ prefix: Prefix, freeBytes: (URL) -> Int64?) throws -> [PrefixHealth.Finding] {
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Failure.conflict }
        guard let root, ShaderPreparation.isLocalShaderPath(root.url), ShaderPreparation.isLocalShaderPath(prefix.directory)
        else { throw Failure.unsafe }
        let path = try Directory.path(prefix.directory)
        let namespace = root.url.path.lowercased() + "/", folder = path.lowercased() + "/"
        guard !namespace.hasPrefix(folder), !folder.hasPrefix(namespace) else { throw Failure.unsafe }
        let metadata = try verifiedMetadata(prefix)
        let uuid = prefix.id.uuidString.lowercased()
        let home = try Directory(root.home)
        let homeDevice = try localInfo(home).st_dev
        let placement = try DarwinFEXPlacement.resolve(id: prefix.id, entry: prefix.directory, root: root.url)
        let components = DarwinFEXShaderCaches.statePath.components(separatedBy: "/")
        guard let parent = try child(components, in: home, device: homeDevice) else { return [notInitialized] }
        guard try localInfo(parent).st_mode & 0o077 == 0 else { throw Failure.unsafe }
        guard let anchor = try child([uuid], in: parent, device: homeDevice) else { return [notInitialized] }
        let state = try placement.embedded ? Directory(placement.url) : anchor
        let device = try state.device()
        let locked = try localInfo(state)
        guard locked.st_mode & 0o077 == 0 else { throw Failure.unsafe }
        guard flock(state.fd, LOCK_SH | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? Failure.busy : Failure.unsafe
        }
        defer { _ = flock(state.fd, LOCK_UN) }
        if try state.exists(DarwinFEXRestoreTransaction.marker) {
            return [.init(kind: .fexUntrusted, severity: .problem, detail: tr("snapshot.fex_interrupted"))]
        }
        let stateURL = placement.url
        func verify() throws {
            let current = try localInfo(Directory(stateURL))
            guard current.st_dev == device, current.st_ino == locked.st_ino, current.st_mode & 0o077 == 0,
                  try verifiedMetadata(prefix) == metadata,
                  let owner = try regular("runner.owner", in: state, device: device), owner.st_mode & 0o077 == 0
            else { throw Failure.unsafe }
            guard try state.read("runner.owner", limit: 4096) == placement.owner,
                  try DarwinFEXPlacement.resolve(id: prefix.id, entry: prefix.directory, root: root.url).owner == placement.owner
            else { throw Failure.conflict }
        }
        try verify()
        var findings = [try bootstrap(in: state, device: device)]
        if let free = freeBytes(stateURL), free < PrefixStore.minimumFreeBytes {
            let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            findings.append(.init(kind: .lowDiskSpace, severity: .problem,
                                  detail: tr("move.err_low_space", "FEX " + tr("tools.c_drive_label"),
                                             format(free), format(PrefixStore.minimumFreeBytes))))
        }
        try verify()
        return findings
    }

    private func verifiedMetadata(_ prefix: Prefix) throws -> Data {
        let folder = try Directory(prefix.directory)
        _ = try localInfo(folder)
        for name in ["drive_c", "system.reg", "dosdevices"] where try folder.exists(name) { throw Failure.conflict }
        let data = try folder.read(PrefixStore.metadataName, limit: 16 << 20)
        let saved = try JSONDecoder().decode(Identity.self, from: data)
        guard saved.id == prefix.id, saved.runtimeID == RuntimeStore.fexRunnerID,
              saved.runnerTarget == RuntimeStore.fexTarget else { throw Failure.conflict }
        return data
    }

    private var notInitialized: PrefixHealth.Finding {
        .init(kind: .notInitialized, severity: .notice, detail: tr("runner.fex.health_new"))
    }

    // wine-session.sh publishes .finewine-ready only after the INF pass. A timestamp alone
    // may describe an interrupted install. Check file types and sizes, never DLL/registry contents.
    func bootstrap(in state: DarwinFEXLocalDirectory, device: dev_t) throws -> PrefixHealth.Finding {
        guard let wine = try child(["home", "prefix"], in: state, device: device) else { return notInitialized }
        let ready = try regular(".finewine-ready", in: wine, device: device)
        let stamp = try regular(".update-timestamp", in: wine, device: device)
        let registry = try regular("system.reg", in: wine, device: device)
        let drive = try child(["drive_c"], in: wine, device: device)
        let devices = try child(["dosdevices"], in: wine, device: device)
        guard ready != nil else { return notInitialized }
        guard let drive else {
            return .init(kind: .missingDriveC, severity: .problem, detail: tr("runner.fex.health_drive"))
        }
        guard let stamp, stamp.st_size > 0, let registry, registry.st_size > 0,
              let system = try child(["windows", "system32"], in: drive, device: device),
              try regular("kernel32.dll", in: system, device: device) != nil else {
            return .init(kind: .notInitialized, severity: .problem, detail: tr("runner.fex.health_incomplete"))
        }
        guard let devices, link("c:", in: devices, matches: "../drive_c"), link("z:", in: devices, matches: "/") else {
            return .init(kind: .driveCLink, severity: .problem, detail: tr("runner.fex.health_link"))
        }
        // Never return an empty findings list: the local tree is not a runner or launch test.
        return .init(kind: .fexLocalInitialized, severity: .notice, detail: tr("runner.fex.health_initialized"))
    }

    private func localInfo(_ directory: Directory) throws -> stat {
        var info = stat(), volume = statfs()
        guard fstat(directory.fd, &info) == 0, fstatfs(directory.fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.unsafe }
        return info
    }

    private func child(_ names: [String], in root: Directory, device: dev_t) throws -> Directory? {
        var folder = root
        for name in names {
            guard try folder.exists(name) else { return nil }
            folder = try folder.directory(name)
            var info = stat()
            guard fstat(folder.fd, &info) == 0, info.st_dev == device else { throw Failure.unsafe }
        }
        return folder
    }

    private func regular(_ name: String, in folder: Directory, device: dev_t) throws -> stat? {
        var info = stat()
        if fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unsafe
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_dev == device,
              info.st_nlink == 1, info.st_mode & 0o022 == 0 else { throw Failure.unsafe }
        return info
    }

    // Compare the raw guest link bytes, including length. Never resolve C: or Z: on macOS.
    private func link(_ name: String, in folder: Directory, matches expected: String) -> Bool {
        let capacity = expected.utf8.count + 1
        var bytes = [CChar](repeating: 0, count: capacity)
        let count = readlinkat(folder.fd, name, &bytes, capacity)
        return count == expected.utf8.count && bytes.withUnsafeBytes { $0.prefix(count).elementsEqual(expected.utf8) }
    }
}
