// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Read-only candidates for manual selection. Unlike ProgramScanner.scan, this
/// must not enumerate profiles, search Steam libraries or follow shell folders.
public enum DarwinFEXPrograms {
    /// Call off the main thread. Missing, busy or unverified state has no candidates.
    public static func scan(in prefix: Prefix) -> [Program] {
        scan(in: prefix, drive: DarwinFEXDrive())
    }

    static func scan(in prefix: Prefix, drive: DarwinFEXDrive) -> [Program] {
        drive.withDrive(for: prefix) { locked in
            var search = Search(drive: locked, metadata: prefix.metadata)
            // Only the two known guest profiles. Never list users/ or a Downloads
            // directory. Start Menu program groups may nest; desktops are flat.
            try search.visit(["users", "user", "Desktop"], depth: 0)
            try search.visit(["users", "Public", "Desktop"], depth: 0)
            try search.visit(["users", "user", "AppData", "Roaming", "Microsoft", "Windows", "Start Menu"], depth: 6)
            try search.visit(["ProgramData", "Microsoft", "Windows", "Start Menu"], depth: 6)
            return search.found.values.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.windowsPath < $1.windowsPath : order == .orderedAscending
            }
        } ?? []
    }

    private struct Search {
        let drive: DarwinFEXDrive.LockedDrive
        let metadata: PrefixMetadata
        var found = [String: Program]()
        // Bound total work under the launch lock, not just each individual link.
        static let linkLimit = 64 << 10
        var remainingEntries = 4096
        var remainingLinks = 512
        var remainingBytes = 8 << 20

        mutating func visit(_ parts: [String], depth: Int) throws {
            guard let folder = try? drive.directory(parts) else { return }
            let copy = dup(folder.fd)
            guard copy >= 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
            guard let stream = fdopendir(copy) else { close(copy); throw DarwinFEXLocalDirectory.Failure.unsafe }
            defer { closedir(stream) }
            var names = [String]()
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
                    break
                }
                guard remainingEntries > 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
                remainingEntries -= 1
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name, !name.hasPrefix("."), !name.contains("\\") else { continue }
                names.append(name)
            }

            // Stable precedence for multiple shortcuts to the same program.
            for name in names.sorted() {
                var info = stat()
                guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == drive.device else { continue }
                if info.st_mode & S_IFMT == S_IFDIR {
                    if depth > 0 { try visit(parts + [name], depth: depth - 1) }
                    continue
                }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, name.lowercased().hasSuffix(".lnk"),
                      info.st_size > 0, info.st_size <= Self.linkLimit else { continue }
                guard remainingLinks > 0, remainingBytes >= info.st_size else {
                    throw DarwinFEXLocalDirectory.Failure.unsafe
                }
                remainingLinks -= 1
                guard let data = try? folder.read(name, limit: min(Self.linkLimit, remainingBytes)) else { continue }
                remainingBytes -= data.count
                if let program = candidate(name: String(name.dropLast(4)), data: data) {
                    let key = program.windowsPath.lowercased()
                    if found[key] == nil { found[key] = program }
                }
            }
        }

        private func candidate(name: String, data: Data) -> Program? {
            guard let target = DarwinFEXPrograms.localTarget(data), target.utf8.count <= 4096,
                  target.hasPrefix(#"C:\"#) || target.hasPrefix(#"c:\"#), !target.contains("%"),
                  ProgramScanner.isProgram(name: name, target: target) else { return nil }
            let parts = String(target.dropFirst(3)).components(separatedBy: "\\")
            // A run-file staging copy is not an installed program, even if a
            // previous interruption left it behind.
            guard parts.first?.lowercased() != "finewineinput" else { return nil }
            // The Windows Downloads path can be shadowed by a host binding at
            // launch. Do not offer an executable that could resolve differently.
            if parts.first?.lowercased() == "users" {
                guard parts.count >= 3, ["user", "public"].contains(parts[1].lowercased()),
                      parts[2].lowercased() != "downloads" else { return nil }
            }
            guard let path = try? drive.executable(parts) else { return nil }
            // Derive cwd from the verified EXE. Never import link arguments,
            // working directory, environment, description, or icon location.
            var draft = FEXProgramDraft()
            draft.name = name
            draft.executable = path
            return try? draft.program(in: metadata).get()
        }
    }

    /// ShellLink is intentionally permissive for legacy imports. Here the base
    /// and suffix must terminate within local LinkInfo, not in trailing arguments.
    private static func localTarget(_ data: Data) -> String? {
        guard data.count >= 0x4e, data.le32(at: 0) == 0x4c else { return nil }
        let flags = data.le32(at: 0x14)
        guard flags & 2 != 0 else { return nil }
        let start = flags & 1 == 0 ? 0x4c : 0x4e + Int(data.le16(at: 0x4c))
        guard start + 0x1c <= data.count else { return nil }
        let size = Int(data.le32(at: start)), header = Int(data.le32(at: start + 4))
        guard start + size <= data.count, header <= size, header == 0x1c || header >= 0x24,
              data.le32(at: start + 8) == 1 else { return nil }
        func terminated(ansi: Int, wide: Int) -> Bool {
            let unicode = header >= 0x24 ? Int(data.le32(at: start + wide)) : 0
            let offset = unicode != 0 ? unicode : Int(data.le32(at: start + ansi))
            guard offset >= header, offset < size else { return false }
            if unicode == 0 { return data[(start + offset)..<(start + size)].contains(0) }
            return stride(from: start + offset, to: start + size - 1, by: 2).contains { data.le16(at: $0) == 0 }
        }
        guard terminated(ansi: 0x10, wide: 0x1c), terminated(ansi: 0x18, wide: 0x20) else { return nil }
        return ShellLink(data: data.prefix(start + size))?.target
    }
}
