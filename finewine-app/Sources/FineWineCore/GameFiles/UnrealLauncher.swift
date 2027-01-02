// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

extension UnrealEngineProject {
    /// A store or updater is not necessarily a game's bootstrap. A link is valid
    /// only for this saved launcher and a packaged binary in its installation.
    static func selection(for program: Program, in prefix: Prefix) -> Selection? {
        guard !program.isCommand, program.runnerKey == nil, let game = program.unrealGamePath,
              prefix.metadata.programs.filter({ !$0.isCommand && $0.runnerKey == nil &&
                  $0.windowsPath.caseInsensitiveCompare(program.windowsPath) == .orderedSame }) == [program]
        else { return nil }
        return Selection(launcher: program.windowsPath, game: game)
    }

    /// A picker validates the shape only. Reopen both images on the active
    /// drive at launch, without using an alias, an absolute Mac path or a scan.
    public static func acceptsGame(_ game: String, for launcher: String) -> Bool {
        Selection(launcher: launcher, game: game) != nil
    }

    struct Selection {
        let game: String
        private let parent: [String], package: [String], binary: [String]
        private let launcherName: String, project: String

        init?(launcher: String, game: String) {
            func path(_ path: String) -> [String]? {
                guard path.utf8.count <= 4096, path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#),
                      path.lowercased().hasSuffix(".exe") else { return nil }
                let parts = String(path.dropFirst(3)).components(separatedBy: "\\")
                guard (2...64).contains(parts.count), parts.allSatisfy(UnrealEngineConfig.validName),
                      let first = parts.first?.lowercased(), !["windows", "users", "finewineinput"].contains(first)
                else { return nil }
                return parts
            }
            guard var base = path(launcher), let launcherName = base.popLast(), launcherName.count > 4,
                  let parts = path(game), parts.count >= base.count + 4, parts.starts(with: base),
                  parts[parts.count - 3].lowercased() == "binaries", let exe = parts.last,
                  let project = try? packagedName(String(exe.dropLast(4)), platform: parts[parts.count - 2],
                                                  parent: parts[parts.count - 4]) else { return nil }
            self.game = game
            self.launcherName = launcherName
            self.project = project
            parent = base
            package = Array(parts.dropLast(3).dropFirst(base.count))
            binary = Array(parts.suffix(3))
        }

        func apply(in prefix: Prefix) throws -> Int {
            let drive = try Directory(taking: open(prefix.driveC.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            guard try drive.directory(["users"]) != nil else { return 0 }
            let users = try FileManager.default.contentsOfDirectory(atPath: prefix.driveC.appendingPathComponent("users").path)
                .filter { $0.lowercased() != "public" && !$0.hasPrefix(".") }
            return try apply(to: drive, users: users, policy: LaunchPlanner.UnrealPolicy(prefix.metadata.settings),
                             performanceCores: HostMachine.performanceCores, requireAMD64: false)
        }

        func apply(to drive: Directory, users: [String], policy: LaunchPlanner.UnrealPolicy,
                   performanceCores: Int, requireAMD64: Bool) throws -> Int {
            func installed(_ name: String, in folder: Directory) throws -> Bool {
                guard let file = try folder.regular(name) else { return false }
                let fd = openat(folder.fd, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
                guard fd >= 0 else { return false }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_dev == file.st_dev, opened.st_ino == file.st_ino,
                      let kind = OpenedFileInput(URL(fileURLWithPath: name), descriptor: fd)?.kind else { return false }
                return kind == .amd64 || (!requireAMD64 && kind == .arm64)
            }
            // No profile creation or fallback for a link: only edit existing
            // portable INIs. A profile root makes the choice ambiguous.
            guard let base = try drive.directory(parent), try installed(launcherName, in: base),
                  let root = try base.directory(package), let bin = try root.directory(Array(binary.dropLast())),
                  let name = binary.last, try installed(name, in: bin),
                  let config = try root.directory(["Saved", "Config"]),
                  let edits = policy.edits(steamAppID: nil, performanceCores: performanceCores,
                                           detectProject: { project }) else { return 0 }
            for user in users {
                if let profile = try drive.directory(["users", user, "AppData", "Local", project, "Saved", "Config"]) {
                    for platform in UnrealEngineConfig.platforms where try profile.directory([platform]) != nil { return 0 }
                }
            }
            let pending = try UnrealEngineConfig.platforms.compactMap { platform in
                try config.directory([platform])?.prepare(set: edits.set, remove: edits.remove, createIfMissing: false)
            }
            for publish in pending { try publish() }
            return pending.count
        }
    }
}
