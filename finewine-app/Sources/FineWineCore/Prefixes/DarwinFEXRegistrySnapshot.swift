// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// A read-only report of the last flushed guest registry, not the desired
/// PrefixSettings, a registry ownership receipt or a query to a running Wine.
public enum DarwinFEXRegistrySnapshot {
    /// Call off the main thread. A busy, unverified or empty prefix has no report.
    public static func read(for prefix: Prefix) -> PrefixRegistrySnapshot? {
        guard let caches = try? DarwinFEXShaderCaches() else { return nil }
        return read(for: prefix, caches: caches)
    }

    static func read(for prefix: Prefix, caches: DarwinFEXShaderCaches) -> PrefixRegistrySnapshot? {
        guard FEXProgramDraft.supports(prefix.metadata) else { return nil }
        do {
            // Only hold the nonblocking runner lock while capturing bytes. Never
            // reopen by URL after validation, or consult a metadata-folder hive.
            let hives = try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
                state, _, _, verify -> (user: Data?, system: Data?) in
                var info = stat(), volume = statfs()
                guard fstat(state, &info) == 0, fstatfs(state, &volume) == 0,
                      volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Failure.unsafeState }
                let home = try directory("home", at: state, device: info.st_dev)
                defer { close(home) }
                let guest = try directory("prefix", at: home, device: info.st_dev)
                defer { close(guest) }
                let user = try hive("user.reg", at: guest, device: info.st_dev, limit: 16 << 20)
                let system = try hive("system.reg", at: guest, device: info.st_dev, limit: 32 << 20)
                try verify()
                return (user: user, system: system)
            }
            guard let hives else { return nil }
            let snapshot = try decode(user: hives.user, system: hives.system)
            return snapshot == PrefixRegistrySnapshot() ? nil : snapshot
        } catch { return nil }
    }

    private typealias Failure = DarwinFEXShaderCaches.Failure
    private static let flags = O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC

    private static func directory(_ name: String, at parent: Int32, device: dev_t) throws -> Int32 {
        let fd = openat(parent, name, flags | O_DIRECTORY)
        guard fd >= 0 else { throw Failure.unsafeState }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw Failure.unsafeState
        }
        return fd
    }

    // An absent hive contributes no fields. An unsafe one invalidates the whole
    // snapshot: do not present a seemingly valid partial result after a redirect.
    private static func hive(_ name: String, at parent: Int32, device: dev_t, limit: Int) throws -> Data? {
        var entry = stat()
        guard fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unsafeState
        }
        guard entry.st_mode & S_IFMT == S_IFREG, entry.st_dev == device else { throw Failure.unsafeState }
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { throw Failure.unsafeState }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == device,
              info.st_ino == entry.st_ino, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= limit,
              let data = try FileHandle(fileDescriptor: fd).read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size, !data.contains(0) else { throw Failure.unsafeState }
        return data
    }

    private static func decode(user: Data?, system: Data?) throws -> PrefixRegistrySnapshot {
        func field(_ value: String) -> String? {
            guard !value.isEmpty, value.utf8.count <= 256,
                  value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
            return value
        }
        func retina(_ value: String) -> Bool? {
            switch value.lowercased() {
            case "y", "yes": return true
            case "n", "no": return false
            default: return nil
            }
        }
        var result = PrefixRegistrySnapshot()
        if let user {
            let values = try reader(user, fields: PrefixRegistrySnapshot.userFields)
            result.readUser(values, field: field, retina: retina, desktopName: { $0 })
            // abi12/0012 uses the same-scope DWORD alongside a Wine version preset.
            if result.windowsVersion != nil, let build = values.dword(key: PrefixRegistrySnapshot.wineKey,
                                                                     name: "VersionBuild") {
                result.windowsBuild = String(build)
            }
        }
        if let system, result.windowsBuild == nil {
            let values = try reader(system, fields: PrefixRegistrySnapshot.systemFields)
            result.windowsBuild = PrefixRegistrySnapshot.currentBuild(in: values).flatMap(field)
                ?? values.string(key: PrefixRegistrySnapshot.currentVersionKey, name: "CurrentBuildNumber").flatMap(field)
        }
        return result
    }

    /// WineRegistryReader's selective URL initializer reopens paths. Keep only
    /// these ASCII sections from the pinned bytes, then use its text parser for
    /// escaping, repeated keys, case folding, value types and last-value wins.
    private static func reader(_ data: Data, fields: [String: Set<String>]) throws -> WineRegistryReader {
        let headers = Set(fields.keys.map { $0.lowercased().replacingOccurrences(of: "\\", with: "\\\\") })
        var selected = Data()
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var keep = false
            var rest = bytes[...]
            while !rest.isEmpty {
                let end = rest.firstIndex(of: 10) ?? rest.endIndex
                let line = rest[..<end].drop { $0 == 32 || $0 == 9 }
                rest = rest[end...].dropFirst()
                if line.first == UInt8(ascii: "[") {
                    keep = false
                    guard let close = line.lastIndex(of: UInt8(ascii: "]")),
                          close - line.startIndex <= 128 else { continue }
                    let key = String(decoding: line[..<close].dropFirst(), as: UTF8.self)
                    keep = headers.contains(key.lowercased())
                }
                guard keep else { continue }
                guard selected.count + line.count + 1 <= 1 << 20 else { throw Failure.unsafeState }
                selected.append(contentsOf: line)
                selected.append(10)
            }
        }
        guard let text = String(data: selected, encoding: .utf8) else { throw Failure.unsafeState }
        return WineRegistryReader(text: text)
    }
}
