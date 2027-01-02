// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// Families in the pinned Winetricks settings list with a packaged Wine consumer.
/// Build each ID and its fixed argv together; never parse arguments out of a selection.
enum DarwinFEXWinetricks: String, CaseIterable, Sendable {
    case fontsmooth, csmt, cfc, gsm, psm, vsm, renderer, videomemorysize

    static let executable = #"C:\windows\system32\reg.exe"#
    static let desktop = #"HKCU\Control Panel\Desktop"#
    static let direct3D = #"HKCU\Software\Wine\Direct3D"#

    struct Choice: Sendable {
        let id: String
        let title: String
        fileprivate let commands: [[String]]
    }

    var wineD3D: Bool { self != .fontsmooth }

    var choices: [Choice] {
        let key = wineD3D ? Self.direct3D : Self.desktop
        func choice(_ option: String, _ title: String, _ commands: [String]...) -> Choice {
            Choice(id: "\(rawValue)=\(option)", title: title, commands: commands)
        }
        func string(_ name: String, _ value: String) -> [String] {
            ["add", key, "/v", name, "/t", "REG_SZ", "/d", value, "/f"]
        }
        func dword(_ name: String, _ value: Int) -> [String] {
            ["add", key, "/v", name, "/t", "REG_DWORD", "/d", String(value), "/f"]
        }
        switch self {
        case .fontsmooth:
            // Set the mode before enabling smoothing. Leave gamma and disabled subpixel preferences alone.
            let enable = string("FontSmoothing", "2"), clearType = dword("FontSmoothingType", 2)
            return [choice("disable", tr("app.off"), string("FontSmoothing", "0")),
                    choice("gray", tr("tag_color.gray"), dword("FontSmoothingType", 1), enable),
                    choice("rgb", "ClearType · RGB", dword("FontSmoothingOrientation", 1), clearType, enable),
                    choice("bgr", "ClearType · BGR", dword("FontSmoothingOrientation", 0), clearType, enable)]
        case .csmt:
            // WineD3D cs.c: force combines WINED3D_CSMT_ENABLE (1) and WINED3D_CSMT_SERIALIZE (2).
            return [choice("off", tr("winetricks.csmt", tr("app.off")), dword("csmt", 0)),
                    choice("on", tr("winetricks.csmt", tr("app.on")), dword("csmt", 1)),
                    choice("force", tr("winetricks.csmt_force"), dword("csmt", 3))]
        case .cfc:
            // wined3d_main.c compares the string to "enabled"; glsl_shader.c checks relative indices.
            return [choice("disabled", tr("winetricks.cfc", tr("app.off")), string("CheckFloatConstants", "disabled")),
                    choice("enabled", tr("winetricks.cfc", tr("app.on")), string("CheckFloatConstants", "enabled"))]
        case .gsm, .psm, .vsm:
            // These are caps, not requests for shader support. WineD3D clamps each stage independently.
            let stage = self == .gsm ? "GS" : self == .psm ? "PS" : "VS"
            return (0...3).map { level in
                choice(String(level), tr("winetricks.shader_model", stage, String(level)), dword("MaxShaderModel" + stage, level))
            }
        case .renderer:
            // Wine maps gdi and no3d to the same mode. Mesa proves GL, not a Vulkan device.
            let no3D = tr("winetricks.renderer", "GDI (3D: \(tr("app.off")))")
            return [choice("gdi", no3D, string("renderer", "gdi")),
                    choice("gl", tr("winetricks.renderer", "OpenGL"), string("renderer", "gl")),
                    choice("no3d", no3D, string("renderer", "no3d"))]
        case .videomemorysize:
            // WineD3D uses atoi() on a positive string in MiB. Zero is not auto-detection.
            let sizes = [512, 1024, 2048].map { mib in
                choice(String(mib), tr("winetricks.vram", "\(mib) MiB"), string("VideoMemorySize", String(mib)))
            }
            return sizes + [choice("default", tr("winetricks.vram", tr("app.automatic")),
                                   ["delete", key, "/v", "VideoMemorySize", "/f"])]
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
        // Only the Mesa receipt also covers the guest wined3d.dll.
        return (setup.client, WinetricksCatalog(fexWineD3D: features.contains(.mesaGraphics)))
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

    func installFEXWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL) async throws {
        let (client, catalog) = try fexWinetricksSetup(for: prefix)
        let verbs = try catalog.selection(names)
        let commands = try verbs.flatMap { verb -> [[String]] in
            guard let setting = verb.fexChoice else { throw FineWineError(tr("winetricks.invalid")) }
            return setting.commands
        }
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        guard try client.running(prefix: prefix.directory).isEmpty else { throw FineWineError(tr("winetricks.running")) }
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
    }
}
