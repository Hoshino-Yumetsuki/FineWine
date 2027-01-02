// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Offline Winetricks settings and per-setting resets, not a script interpreter.
/// Compile the fixed argv and the expected HKCU values from the same edits.
enum DarwinFEXWinetricks: String, CaseIterable, Sendable {
    case fontsmooth, fontgamma, theme, csmt, cfc, gsm, psm, vsm, renderer, videomemorysize
    case shaderBackend = "shader_backend"

    static let executable = #"C:\windows\system32\reg.exe"#
    private static let desktop = #"Control Panel\Desktop"#
    private static let personalize = #"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"#
    private static let direct3D = #"Software\Wine\Direct3D"#

    struct Edit: Sendable {
        enum Value: Sendable { case string(String), dword(UInt32), remove }
        let key: String
        let name: String
        let value: Value

        var arguments: [String] {
            let target = ["HKCU\\" + key, "/v", name]
            switch value {
            case .string(let s): return ["add"] + target + ["/t", "REG_SZ", "/d", s, "/f"]
            case .dword(let n): return ["add"] + target + ["/t", "REG_DWORD", "/d", String(n), "/f"]
            case .remove: return ["delete"] + target + ["/f"]
            }
        }

        var removesValue: Bool {
            if case .remove = value { return true }
            return false
        }

        func matches(_ user: WineRegistryReader) -> Bool {
            switch value {
            case .string(let s): return user.string(key: key, name: name) == s
            case .dword(let n): return user.dword(key: key, name: name) == n
            case .remove: return user.value(key: key, name: name) == nil
            }
        }
    }

    struct Choice: Sendable {
        let id: String
        let title: String
        let edits: [Edit]

        var requiresHive: Bool { edits.contains(where: \.removesValue) }
        func matches(_ user: WineRegistryReader) -> Bool { edits.allSatisfy { $0.matches(user) } }
    }

    private var key: String {
        switch self {
        case .fontsmooth, .fontgamma: return Self.desktop
        case .theme: return Self.personalize
        default: return Self.direct3D
        }
    }

    var wineD3D: Bool { key == Self.direct3D }

    /// Capture only a stopped guest's flushed HKCU, never a log or a hive in the listing.
    /// A new prefix has no snapshot. Bad ownership, a busy guest or a broken hive must not
    /// be mistaken for an empty registry (in particular for a successful reset).
    static func read(in prefix: Prefix, caches: DarwinFEXShaderCaches) throws -> WineRegistryReader? {
        typealias Directory = DarwinFEXLocalDirectory
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Directory.Failure.unsafe }
        let capture = try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: true) {
            fd, url, metadata, verify -> Data? in
            var locked = stat(), opened = stat()
            var folder = try Directory(url)
            guard try PrefixStore.decoder.decode(PrefixMetadata.self, from: metadata) == prefix.metadata,
                  fstat(fd, &locked) == 0, fstat(folder.fd, &opened) == 0,
                  locked.st_ino == opened.st_ino, try folder.device() == locked.st_dev else { throw Directory.Failure.unsafe }
            for part in ["home", "prefix"] {
                guard try folder.exists(part) else { try verify(); return nil }
                folder = try folder.directory(part)
                guard try folder.device() == locked.st_dev else { throw Directory.Failure.unsafe }
            }
            guard try folder.exists("user.reg") else { try verify(); return nil }
            var entry = stat()
            guard fstatat(folder.fd, "user.reg", &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  entry.st_mode & S_IFMT == S_IFREG, entry.st_dev == locked.st_dev else { throw Directory.Failure.unsafe }
            let bytes = try folder.read("user.reg", limit: 16 << 20)
            try verify()
            return bytes
        }
        guard let data = capture ?? nil else { return nil }
        guard data.last == 10, !data.contains(0), let text = String(data: data, encoding: .utf8),
              text.hasPrefix("WINE REGISTRY Version 2\n") || text.hasPrefix("WINE REGISTRY Version 2\r\n") else {
            throw Directory.Failure.invalidData
        }
        let user = WineRegistryReader(text: text)
        guard user.hasKey(desktop) else { throw Directory.Failure.invalidData }
        return user
    }

    var choices: [Choice] {
        func choice(_ option: String, _ title: String, _ edits: Edit...) -> Choice {
            Choice(id: "\(rawValue)=\(option)", title: title, edits: edits)
        }
        func string(_ name: String, _ value: String) -> Edit { Edit(key: key, name: name, value: .string(value)) }
        func dword(_ name: String, _ value: UInt32) -> Edit { Edit(key: key, name: name, value: .dword(value)) }
        func remove(_ name: String) -> Edit { Edit(key: key, name: name, value: .remove) }
        let standard = tr("app.default")
        switch self {
        case .fontsmooth:
            // Set the mode before enabling smoothing. Leave gamma and disabled subpixel preferences alone.
            let enable = string("FontSmoothing", "2"), clearType = dword("FontSmoothingType", 2)
            return [choice("disable", tr("app.off"), string("FontSmoothing", "0")),
                    choice("gray", tr("tag_color.gray"), dword("FontSmoothingType", 1), enable),
                    choice("rgb", "ClearType · RGB", dword("FontSmoothingOrientation", 1), clearType, enable),
                    choice("bgr", "ClearType · BGR", dword("FontSmoothingOrientation", 0), clearType, enable)]
        case .fontgamma:
            // win32u/font.c clamps nonzero gamma to 1000...2200. SPI uses 0 for the Wine default.
            let levels: [UInt32] = [1000, 1400, 1800, 2200]
            return levels.map { choice(String($0), "FontSmoothingGamma · \($0)", dword("FontSmoothingGamma", $0)) }
                + [choice("default", "FontSmoothingGamma · \(standard)", dword("FontSmoothingGamma", 0))]
        case .theme:
            // Only the Windows dark-mode preferences. The recurring Mac appearance policy owns
            // Control Panel\Colors and ThemeManager; never replace or remove that palette here.
            let apps = "AppsUseLightTheme", system = "SystemUsesLightTheme"
            let title = "Windows UXTheme · ShouldAppsUseDarkMode / ShouldSystemUseDarkMode"
            return [choice("dark", "\(title): \(tr("app.on"))", dword(apps, 0), dword(system, 0)),
                    choice("light", "\(title): \(tr("app.off"))", dword(apps, 1), dword(system, 1)),
                    choice("default", "\(title): \(standard)", remove(apps), remove(system))]
        case .csmt:
            // WineD3D cs.c: force combines WINED3D_CSMT_ENABLE (1) and WINED3D_CSMT_SERIALIZE (2).
            return [choice("off", tr("winetricks.csmt", tr("app.off")), dword("csmt", 0)),
                    choice("on", tr("winetricks.csmt", tr("app.on")), dword("csmt", 1)),
                    choice("force", tr("winetricks.csmt_force"), dword("csmt", 3)),
                    choice("default", tr("winetricks.csmt", standard), remove("csmt"))]
        case .cfc:
            // wined3d_main.c compares the string to "enabled"; glsl_shader.c checks relative indices.
            return [choice("disabled", tr("winetricks.cfc", tr("app.off")), string("CheckFloatConstants", "disabled")),
                    choice("enabled", tr("winetricks.cfc", tr("app.on")), string("CheckFloatConstants", "enabled")),
                    choice("default", tr("winetricks.cfc", standard), remove("CheckFloatConstants"))]
        case .gsm, .psm, .vsm:
            // These are caps, not requests for shader support. WineD3D clamps each stage independently.
            let stage = self == .gsm ? "GS" : self == .psm ? "PS" : "VS"
            let name = "MaxShaderModel" + stage
            return (UInt32(0)...3).map { level in
                choice(String(level), tr("winetricks.shader_model", stage, String(level)), dword(name, level))
            } + [choice("default", tr("winetricks.shader_model", stage, standard), remove(name))]
        case .renderer:
            // Wine maps gdi and no3d to the same mode. Mesa proves GL, not a Vulkan device.
            let no3D = tr("winetricks.renderer", "GDI (3D: \(tr("app.off")))")
            return [choice("gdi", no3D, string("renderer", "gdi")),
                    choice("gl", tr("winetricks.renderer", "OpenGL"), string("renderer", "gl")),
                    choice("no3d", no3D, string("renderer", "no3d")),
                    choice("default", tr("winetricks.renderer", standard), remove("renderer"))]
        case .videomemorysize:
            // WineD3D uses atoi() on a positive string in MiB. Zero is not auto-detection.
            let sizes = [512, 1024, 2048].map { mib in
                choice(String(mib), tr("winetricks.vram", "\(mib) MiB"), string("VideoMemorySize", String(mib)))
            }
            return sizes + [choice("default", tr("winetricks.vram", tr("app.automatic")), remove("VideoMemorySize"))]
        case .shaderBackend:
            // arb/none are not parsed by this Wine; glsl-vkd3d fails the offscreen pixel probe.
            return [choice("glsl", "WineD3D · OpenGL GLSL", string("shader_backend", "glsl")),
                    choice("default", "WineD3D · GLSL: \(standard)", remove("shader_backend"))]
        }
    }
}

extension PrefixService {
    /// Check the live runner and current target even if the sheet has a cached
    /// hello. The runner rechecks ownership and claims the guest on launch.
    func fexWinetricksSetup(for prefix: Prefix) throws -> (client: RunnerClient, catalog: WinetricksCatalog) {
        guard FEXProgramDraft.supports(prefix.metadata),
              prefixes.load(directory: prefix.directory)?.metadata == prefix.metadata,
              let setup = try runnerSetup(for: prefix), setup.runtime.id == RuntimeStore.fexRunnerID,
              setup.target == RuntimeStore.fexTarget else { throw FineWineError(tr("winetricks.unavailable")) }
        let hello = try setup.client.hello()
        guard let features = hello.fexSettingsFeatures, features.contains(.winetricksSettings),
              try setup.client.check(prefix: prefix.directory, target: setup.target).ok,
              let stored = prefixes.load(directory: prefix.directory), stored.metadata == prefix.metadata else {
            throw FineWineError(tr("winetricks.unavailable"))
        }
        // The Winetricks receipt already covers win32u. Mesa covers wined3d.dll;
        // native controls, not the appearance policy alone, covers uxtheme.dll.
        let theme = features.contains(.appearance) && hello.fexDisplayFeatures?.contains(.nativeControls) == true
        return (setup.client, WinetricksCatalog(fexWineD3D: features.contains(.mesaGraphics), fexTheme: theme))
    }

    private func fexWinetricksLogDirectory(_ log: URL, in prefix: Prefix, create: Bool) throws -> DarwinFEXLocalDirectory {
        let folder = paths.logs.appendingPathComponent(prefix.directory.lastPathComponent, isDirectory: true)
        // Foundation can leave %00 and %2F escaped in both path and lastPathComponent.
        // Decode the URL once, not the filename: a literal "%00" is encoded as %2500.
        let leaf = log.lastPathComponent
        guard !log.hasDirectoryPath, log.query == nil, log.fragment == nil, log.pathExtension == "log",
              let decoded = URLComponents(url: log, resolvingAgainstBaseURL: true)?.percentEncodedPath.removingPercentEncoding,
              decoded == log.path, !decoded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              !leaf.contains("/"),
              let path = try? DarwinFEXLocalDirectory.path(log),
              path == (try DarwinFEXLocalDirectory.path(folder.appendingPathComponent(leaf, isDirectory: false))) else {
            throw FineWineError(tr("winetricks.invalid"))
        }
        let root = try DarwinFEXLocalDirectory(paths.root).directory("Logs", create: create)
        return try root.directory(prefix.directory.lastPathComponent, create: create)
    }

    /// The sheet starts following the log *before* the writer has validated its path.
    /// A failed exclusive create must not leave the sheet reading a link or waiting on a FIFO.
    public func winetricksLogReader(_ log: URL, in prefix: Prefix) -> FileHandle? {
        guard prefix.isFEXMetadataPrefix else { return try? FileHandle(forReadingFrom: log) }
        guard let parent = try? fexWinetricksLogDirectory(log, in: prefix, create: false) else { return nil }
        let fd = openat(parent.fd, log.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func installFEXWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL, caches: DarwinFEXShaderCaches) async throws {
        let (client, catalog) = try fexWinetricksSetup(for: prefix)
        let verbs = try catalog.selection(names)
        let choices = verbs.compactMap(\.fexChoice)
        guard choices.count == verbs.count else { throw FineWineError(tr("winetricks.invalid")) }
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        guard try client.running(prefix: prefix.directory).isEmpty else { throw FineWineError(tr("winetricks.running")) }
        func readHKCU() throws -> WineRegistryReader? {
            do { return try DarwinFEXWinetricks.read(in: prefix, caches: caches) }
            catch DarwinFEXShaderCaches.Failure.busy { throw FineWineError(tr("winetricks.running")) }
            catch { throw FineWineError(tr("runner.fex.no_registry")) }
        }
        let before = try readHKCU()
        guard before != nil || !choices.contains(where: \.requiresHive) else {
            throw FineWineError(tr("runner.fex.no_registry"))
        }
        // reg delete fails for a missing value. Skip only proven matches, never
        // reinterpret a failing process or an unreadable hive as a successful reset.
        let commands = choices.flatMap(\.edits).filter { edit in
            guard let before else { return true }
            return !edit.matches(before)
        }.map(\.arguments)
        let parent = try fexWinetricksLogDirectory(log, in: prefix, create: true)
        let leaf = log.lastPathComponent
        let fd = openat(parent.fd, leaf, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw FineWineError(tr("error.step_failed", leaf, Int(errno))) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        func record(_ line: String) throws { try output.write(contentsOf: Data((line + "\n").utf8)) }
        try record("Winetricks · FEX x64 · \(verbs.map(\.id).joined(separator: " "))")
        // Each launch has its own result file. The sheet follows one combined
        // log; no Downloads grant, program environment, shell or user script.
        let work = log.deletingLastPathComponent().appendingPathComponent(".winetricks-\(UUID().uuidString)", isDirectory: true)
        guard mkdirat(parent.fd, work.lastPathComponent, 0o700) == 0 else {
            throw FineWineError(tr("error.step_failed", leaf, Int(errno)))
        }
        let scratch = try parent.directory(work.lastPathComponent)
        defer { try? parent.removeTree(work.lastPathComponent, matching: scratch) }
        for (index, command) in commands.enumerated() {
            try Task.checkCancellation()
            guard let current = prefixes.load(directory: prefix.directory), current.metadata == prefix.metadata else {
                throw FineWineError(tr("winetricks.unavailable"))
            }
            let step = work.appendingPathComponent("\(index).log")
            let result = runnerResultFile(forLog: step)
            let arguments = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                program: .path(DarwinFEXWinetricks.executable), arguments: command, result: result)
            try record("reg.exe \(command.joined(separator: " "))")
            let pid = LockedBox<Int32>(0)
            let outcome: RunnerOutcome = try await withCheckedThrowingContinuation { continuation in
                do {
                    let process = try client.start(arguments, in: prefix.directory, log: step, result: result, commandOutput: step) {
                        continuation.resume(returning: $0)
                    }
                    pid.set(process)
                    RunnerProcesses.shared.add(process, name: "Winetricks", prefix: prefix.directory)
                } catch { continuation.resume(throwing: error) }
            }
            RunnerProcesses.shared.remove(pid.get(), prefix: prefix.directory)
            if let data = try? scratch.read(step.lastPathComponent, limit: 256 * 1024) {
                try output.write(contentsOf: data)
            }
            // A zero POSIX status alone may mean unknown or a truncated guest exit code.
            guard outcome.status == 0, outcome.result?.protocol == 1, outcome.result?.failure == nil,
                  outcome.kind == .exited(0) else {
                let problem = outcome.message(runtimeName: "FEX x64", target: RuntimeStore.fexTarget)
                    ?? tr("error.step_failed", "reg.exe", outcome.result?.exitCode ?? (outcome.status == 0 ? -1 : Int(outcome.status)))
                try record(problem)
                throw FineWineError(problem)
            }
        }
        // A successful reg.exe exit is not proof the settings persisted. In particular,
        // check the whole batch after the last launch has reapplied its own policy.
        do {
            guard let after = try readHKCU() else { throw FineWineError(tr("runner.fex.no_registry")) }
            let missing = choices.filter { !$0.matches(after) }.map(\.id)
            guard missing.isEmpty else { throw FineWineError("HKCU ≠ " + missing.joined(separator: ", ")) }
            try record("HKCU ✓ " + choices.map(\.id).joined(separator: " "))
        } catch {
            try record(error.localizedDescription)
            throw error
        }
    }
}
