// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// An offline subset of Winetricks settings. Never evaluate a script or use a
/// user-supplied verb as a command, path, registry key, value or argument.
enum DarwinFEXWinetricks: String, CaseIterable, Sendable {
    case disabled = "fontsmooth=disable"
    case gray = "fontsmooth=gray"
    case rgb = "fontsmooth=rgb"
    case bgr = "fontsmooth=bgr"
    case csmtOff = "csmt=off"
    case csmtOn = "csmt=on"

    static let executable = #"C:\windows\system32\reg.exe"#
    static let desktop = #"HKCU\Control Panel\Desktop"#
    static let direct3D = #"HKCU\Software\Wine\Direct3D"#

    var wineD3D: Bool { self == .csmtOff || self == .csmtOn }

    var title: String {
        switch self {
        case .disabled: return tr("app.off")
        case .gray: return tr("tag_color.gray")
        case .rgb: return "ClearType · RGB"
        case .bgr: return "ClearType · BGR"
        case .csmtOff, .csmtOn: return tr("winetricks.csmt", tr(self == .csmtOn ? "app.on" : "app.off"))
        }
    }

    var commands: [[String]] {
        func set(_ name: String, _ type: String, _ value: String) -> [String] {
            ["add", wineD3D ? Self.direct3D : Self.desktop, "/v", name, "/t", type, "/d", value, "/f"]
        }
        switch self {
        case .csmtOff, .csmtOn:
            // WineD3D reads WINED3D_CSMT_ENABLE from a DWORD, not a string.
            return [set("csmt", "REG_DWORD", self == .csmtOn ? "1" : "0")]
        // Configure the mode before enabling smoothing. Preserve gamma and
        // leave the subpixel preference alone when disabling it.
        case .disabled: return [set("FontSmoothing", "REG_SZ", "0")]
        case .gray: return [set("FontSmoothingType", "REG_DWORD", "1"), set("FontSmoothing", "REG_SZ", "2")]
        case .rgb, .bgr:
            return [set("FontSmoothingOrientation", "REG_DWORD", self == .rgb ? "1" : "0"),
                    set("FontSmoothingType", "REG_DWORD", "2"), set("FontSmoothing", "REG_SZ", "2")]
        }
    }
}

extension PrefixService {
    /// Check the live runner and current target even if the sheet has a cached
    /// hello. The runner rechecks ownership and claims the guest on launch.
    func fexWinetricksSetup(for prefix: Prefix) throws -> (client: RunnerClient, catalog: WinetricksCatalog) {
        guard FEXProgramDraft.supports(prefix.metadata),
              let setup = try runnerSetup(for: prefix), setup.runtime.id == RuntimeStore.fexRunnerID,
              setup.target == RuntimeStore.fexTarget else { throw FineWineError(tr("winetricks.unavailable")) }
        let hello = try setup.client.hello()
        guard let features = hello.fexSettingsFeatures, features.contains(.winetricksSettings),
              try setup.client.check(prefix: prefix.directory, target: setup.target).ok,
              let stored = prefixes.load(directory: prefix.directory), stored.metadata == prefix.metadata else {
            throw FineWineError(tr("winetricks.unavailable"))
        }
        // The Mesa receipt also covers the guest wined3d.dll. The registry
        // tool receipt alone only proves the original font settings path.
        return (setup.client, WinetricksCatalog(fexWineD3D: features.contains(.mesaGraphics)))
    }

    func installFEXWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL) async throws {
        let (client, catalog) = try fexWinetricksSetup(for: prefix)
        let verbs = try catalog.selection(names)
        let commands = try verbs.flatMap { verb -> [[String]] in
            guard let setting = DarwinFEXWinetricks(rawValue: verb.id) else { throw FineWineError(tr("winetricks.invalid")) }
            return setting.commands
        }
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        guard try client.running(prefix: prefix.directory).isEmpty else { throw FineWineError(tr("winetricks.running")) }
        let folder = paths.logs.appendingPathComponent(prefix.directory.lastPathComponent, isDirectory: true)
        guard log.isFileURL, !log.hasDirectoryPath, log.query == nil, log.fragment == nil,
              log.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL,
              log.pathExtension == "log", log.lastPathComponent == log.standardizedFileURL.lastPathComponent else {
            throw FineWineError(tr("winetricks.invalid"))
        }
        let root = try DarwinFEXLocalDirectory(paths.root).directory("Logs", create: true)
        let parent = try root.directory(prefix.directory.lastPathComponent, create: true)
        let fd = openat(parent.fd, log.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw FineWineError(tr("error.step_failed", log.lastPathComponent, Int(errno))) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        func record(_ line: String) throws { try output.write(contentsOf: Data((line + "\n").utf8)) }
        try record("Winetricks · FEX x64 · \(verbs.map(\.id).joined(separator: " "))")
        // Each launch has its own result file. The sheet follows one combined
        // log; no Downloads grant, program environment, shell or user script.
        let work = folder.appendingPathComponent(".winetricks-\(UUID().uuidString)", isDirectory: true)
        let scratch = try parent.directory(work.lastPathComponent, create: true)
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
                    let process = try client.start(arguments, in: prefix.directory, log: step, result: result) {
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
