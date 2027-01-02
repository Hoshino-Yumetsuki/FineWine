import CryptoKit
import Foundation

/// What a run command on a runner tells the app while it runs, and how it ended.
public enum RunnerEvent: Sendable {
    /// A stderr line: a `vm:` step or another note (`RunnerProgress`).
    case progress(RunnerProgress)
    /// It has ended; `message` is what to tell the user for a failure, nil otherwise.
    case ended(RunnerOutcome, message: String?)
}

/// The runner processes FineWine started, by prefix folder: what "running" means for a prefix
/// on a runner (§2A.7: there are no Wine processes to find), and what Force Shut Down ends.
public final class RunnerProcesses: @unchecked Sendable {
    public static let shared = RunnerProcesses()
    private let lock = NSLock()
    private var byPrefix: [String: [Int32: String]] = [:]

    public init() {}

    func add(_ pid: Int32, name: String, prefix: URL) {
        lock.lock(); byPrefix[prefix.standardizedFileURL.path, default: [:]][pid] = name; lock.unlock()
    }

    func remove(_ pid: Int32, prefix: URL) {
        lock.lock()
        let key = prefix.standardizedFileURL.path
        byPrefix[key]?[pid] = nil
        if byPrefix[key]?.isEmpty == true { byPrefix[key] = nil }
        lock.unlock()
    }

    public func pids(prefix: URL) -> [Int32] {
        lock.lock(); defer { lock.unlock() }
        return (byPrefix[prefix.standardizedFileURL.path] ?? [:]).keys.sorted()
    }

    public func names(prefix: URL) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (byPrefix[prefix.standardizedFileURL.path] ?? [:]).values.sorted()
    }
}

extension WineTool {
    /// The runner's `tool` for this Wine tool (§2A.4).
    public var runnerTool: String {
        switch self {
        case .regedit: return "regedit"
        case .control: return "control"
        case .taskmgr: return "taskmgr"
        case .cmd: return "cmd"
        case .notepad: return "notepad"
        case .winefile: return "explorer"
        case .uninstaller: return "appsfeatures"
        case .winecfg: return "settings"
        }
    }
}

extension PrefixMetadata {
    /// Whether what is stored says the prefix was on a runner, for when its runner runtime is
    /// not installed any more: such a prefix must not fall back to Wine.
    public var looksLikeRunnerPrefix: Bool {
        runtimeID == RuntimeStore.fexRunnerID || runnerTarget != nil || programs.contains { $0.runnerKey != nil }
    }
}

extension PrefixService {
    /// The folder in a runner prefix that holds the icons of the programs listed from the target.
    public static let runnerIconsFolder = "runner-icons"

    // MARK: Which prefixes are on a runner

    /// The runner runtime the prefix names, when it names one that is installed (usable or not).
    public func runnerRuntime(for prefix: Prefix) -> WineRuntime? {
        guard let id = prefix.metadata.runtimeID, let runtime = runtimes.runtime(id: id), runtime.isRunner else { return nil }
        return runtime
    }

    /// Whether the prefix runs its programs through a runner and not Wine.
    public func isOnRunner(_ prefix: Prefix) -> Bool {
        if runnerRuntime(for: prefix) != nil { return true }
        guard let id = prefix.metadata.runtimeID else { return false }
        return runtimes.runtime(id: id) == nil && prefix.metadata.looksLikeRunnerPrefix
    }

    /// The runner a prefix uses, its client and its target; nil for a prefix on Wine. Throws when
    /// the runner can't be used or no target is chosen.
    func runnerSetup(for prefix: Prefix, needsTarget: Bool = true) throws -> (runtime: WineRuntime, client: RunnerClient, target: String)? {
        guard isOnRunner(prefix) else { return nil }
        let runtime = try self.runtime(for: prefix)
        guard let client = runtime.runnerClient else {
            throw FineWineError(tr("error.runtime_cant_use", runtime.name, tr("runtime_problem.runner_no_runner")))
        }
        let target = prefix.metadata.runnerTarget ?? ""
        if needsTarget, target.isEmpty { throw FineWineError(tr("runner.err_no_target", prefix.name, runtime.name)) }
        return (runtime, client, target)
    }

    /// The result file of a launch, beside its log.
    func runnerResultFile(forLog log: URL) -> URL {
        log.deletingPathExtension().appendingPathExtension("result.json")
    }

    // MARK: Targets and programs

    /// The targets (VMs) the prefix's runner offers.
    public func runnerTargets(for runtime: WineRuntime) throws -> [RunnerTarget] {
        guard let client = runtime.runnerClient else {
            throw FineWineError(tr("error.runtime_cant_use", runtime.name, tr("runtime_problem.runner_no_runner")))
        }
        return try client.targets()
    }

    /// Stores the target the prefix's programs run in.
    @discardableResult
    public func setRunnerTarget(_ target: String?, for prefix: Prefix) throws -> Prefix {
        var updated = prefix
        updated.metadata.runnerTarget = (target?.isEmpty ?? true) ? nil : target
        try prefixes.save(updated)
        return updated
    }

    /// The programs installed in the prefix's target. Their icons are copied into the prefix's
    /// `runner-icons` folder. May start the VM, so it can take minutes; `onLine` gets the
    /// runner's progress.
    public func runnerPrograms(in prefix: Prefix, onLine: (@Sendable (RunnerProgress) -> Void)? = nil) throws -> [RunnerProgram] {
        guard let setup = try runnerSetup(for: prefix) else { return [] }
        // The runner writes the icons into a folder outside the prefix (§2A.2: it writes
        // nothing into the prefix); FineWine copies the ones it keeps.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("finewine-runner-icons-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = setup.client
        let programs: [RunnerProgram]
        var lineHandler: (@Sendable (String) -> Void)?
        if let onLine { lineHandler = { @Sendable line in onLine(client.progress(of: line)) } }
        do {
            programs = try client.programs(prefix: prefix.directory, target: setup.target, icons: temp, onLine: lineHandler)
        } catch let error as RunnerClient.QueryError {
            let outcome = RunnerOutcome(status: error.status, result: nil, finalLine: error.finalLine)
            throw FineWineError(outcome.message(runtimeName: setup.runtime.name, target: setup.target)
                                ?? tr("runner.err_runner", setup.runtime.name, error.description))
        }
        let icons = prefix.directory.appendingPathComponent(Self.runnerIconsFolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        for program in programs {
            guard let name = program.icon, !name.contains("/"), name != "..", !name.isEmpty else { continue }
            let source = temp.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let target = Self.runnerIconFile(forKey: program.key, in: prefix)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: source, to: target)
        }
        return programs
    }

    /// Where a runner program's icon is kept in the prefix.
    public static func runnerIconFile(forKey key: String, in prefix: Prefix) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return prefix.directory.appendingPathComponent(runnerIconsFolder, isDirectory: true).appendingPathComponent("\(digest).png")
    }

    /// Keyed runner entries are not installed paths. FEX offers its own probes
    /// through the protocol; only a verified local drive can add ordinary EXEs.
    public func runnerProgramChoices(in prefix: Prefix) throws -> (offered: [RunnerProgram], installed: [Program]) {
        let offered = try runnerPrograms(in: prefix)
        guard FEXProgramDraft.supports(prefix.metadata),
              runnerRuntime(for: prefix)?.runnerHello?.isDarwinFEX == true else { return (offered, []) }
        return (offered, DarwinFEXPrograms.scan(in: prefix))
    }

    /// Re-scan selections off the UI thread. Only import a path and label still
    /// present in this guest. A stale link must not partially commit a batch.
    @discardableResult
    public func addRunnerPrograms(_ found: [RunnerProgram], installed: [Program] = [],
                                  to prefix: Prefix) throws -> (prefix: Prefix, added: Int) {
        try addRunnerPrograms(found, installed: installed, to: prefix, drive: DarwinFEXDrive())
    }

    func addRunnerPrograms(_ found: [RunnerProgram], installed: [Program], to prefix: Prefix,
                           drive: DarwinFEXDrive) throws -> (prefix: Prefix, added: Int) {
        var updated = prefix
        var added = 0
        if !installed.isEmpty {
            guard FEXProgramDraft.supports(prefix.metadata),
                  runnerRuntime(for: prefix)?.runnerHello?.isDarwinFEX == true else {
                throw FineWineError(tr("error.destination_unavailable"))
            }
            let candidates = DarwinFEXPrograms.scan(in: prefix, drive: drive)
            var seen = Set<String>()
            for selected in installed {
                guard seen.insert(selected.windowsPath.lowercased()).inserted,
                      let current = candidates.first(where: { $0.windowsPath == selected.windowsPath && $0.name == selected.name }),
                      !found.contains(where: { $0.path.caseInsensitiveCompare(current.windowsPath) == .orderedSame }) else {
                    throw FineWineError(tr("error.destination_unavailable"))
                }
                // Use the new scan, not potentially stale arguments, keys, icon paths or IDs.
                updated.metadata.programs.append(current)
                added += 1
            }
        }
        for program in found {
            if let index = updated.metadata.programs.firstIndex(where: { $0.runnerKey == program.key }) {
                updated.metadata.programs[index].name = program.name
                updated.metadata.programs[index].windowsPath = program.path
            } else {
                updated.metadata.programs.append(Program(name: program.name, windowsPath: program.path, runnerKey: program.key))
                added += 1
            }
        }
        try prefixes.save(updated, replacingFEX: prefix.metadata)
        return (updated, added)
    }

    // MARK: Running

    /// Starts a run command for a prefix and keeps its pid while it runs.
    func startOnRunner(_ arguments: [String], name: String, setup: (runtime: WineRuntime, client: RunnerClient, target: String),
                       in prefix: Prefix, log: URL, result: URL, notes extraNotes: [String] = [],
                       launchPolicy: DarwinFEXLaunchPolicy.Invocation? = nil, commandOutput: URL? = nil,
                       events: (@Sendable (RunnerEvent) -> Void)?,
                       onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        // Close the gap between dispatch and RunnerProcesses registration. Never
        // synchronously wait for a guest boot from the caller's main actor.
        if prefix.isFEXMetadataPrefix { wineAheadGate.reserve(prefix.id) }
        defer { if prefix.isFEXMetadataPrefix { wineAheadGate.release(prefix.id) } }
        let client = setup.client
        let runtimeName = setup.runtime.name
        let target = setup.target
        let directory = prefix.directory
        let pidBox = LockedBox<Int32>(0)
        let notes = extraNotes + ["FineWine: runner \(setup.runtime.id) (\(runtimeName)), target \(target)"]
        let audit = DarwinFEXLaunchLog(prefix: prefix, log: commandOutput ?? log, logsRoot: paths.logs)
        // Never put program variables or the private argument list in a log header.
        let request = try launchPolicy?.write()
        var command = arguments + (request.map { ["--launch-policy", $0.path] } ?? [])
        if DarwinFEXDownloads.isShared(in: prefix), setup.runtime.id == RuntimeStore.fexRunnerID,
           setup.runtime.runnerHello?.fexSettingsFeatures?.contains(.folders) == true {
            command.append("--share-downloads")
        }
        var started = false
        defer { if !started, let request { unlink(request.path) } }
        let pid = try client.start(command, in: directory, log: log, notes: notes + (audit?.notes ?? []), result: result,
                                   commandOutput: commandOutput, onLine: { line in
            audit?.record(line)
            events?(.progress(client.progress(of: line)))
        },
                                   onExit: { outcome in
            if let request { unlink(request.path) }
            audit?.finish(outcome)
            RunnerProcesses.shared.remove(pidBox.get(), prefix: directory)
            events?(.ended(outcome, message: outcome.message(runtimeName: runtimeName, target: target)))
            onExit(outcome.status)
        })
        started = true
        pidBox.set(pid)
        RunnerProcesses.shared.add(pid, name: name, prefix: directory)
        return pid
    }

    func launchOnRunner(_ program: Program, in prefix: Prefix,
                        setup: (runtime: WineRuntime, client: RunnerClient, target: String), commandLog: CommandLog? = nil,
                        events: (@Sendable (RunnerEvent) -> Void)?,
                        onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        var environment = program.environment
        var output: URL?
        if program.isCommand, setup.runtime.id == RuntimeStore.fexRunnerID {
            // Saved commands can predate the sheet's checks or a change of runner.
            let hello = setup.runtime.runnerHello
            guard setup.target == RuntimeStore.fexTarget,
                  let target = FEXCommandTarget(program, hello: hello, settings: prefix.metadata.settings) else {
                throw FineWineError(tr("command.fex_invalid"))
            }
            if let commandLog {
                guard FEXProgramDraft.supports(prefix.metadata), target != .localMSI,
                      hello?.fexSettingsFeatures?.contains(.launchPolicy) == true else {
                    throw FineWineError(tr("command.invalid"))
                }
                environment = try DarwinFEXCommand.environment(for: program, settings: prefix.metadata.settings, log: commandLog)
                output = commandLog.file
            }
        }
        if program.isCommand, program.windowsPath.hasPrefix("/") {
            return try launchOnRunner(executable: URL(fileURLWithPath: program.windowsPath), arguments: program.arguments,
                                      isCommand: true, environment: environment, commandOutput: output,
                                      in: prefix, setup: setup, events: events, onExit: onExit)
        }
        let item: RunnerClient.LaunchItem
        if let key = program.runnerKey, !key.isEmpty { item = .appKey(key) }
        else if !program.windowsPath.isEmpty { item = .path(program.windowsPath) }
        else { throw FineWineError(tr("error.program_missing", program.windowsPath, prefix.name)) }
        let log = logFile(for: prefix, name: program.name)
        let result = runnerResultFile(forLog: log)
        let policy: DarwinFEXLaunchPolicy.Invocation?
        if case .path = item {
            policy = try .init(runtime: setup.runtime, isCommand: program.isCommand, arguments: program.arguments,
                               environment: environment, installed: setup.target == RuntimeStore.fexTarget ? (program, prefix) : nil)
        } else {
            policy = nil // FEX app keys are probes, not installed games.
        }
        let arguments = RunnerClient.launchArguments(prefix: prefix.directory, target: setup.target, program: item,
                                                     workingDirectory: program.workingDirectory,
                                                     arguments: policy == nil ? program.arguments : [], result: result)
        return try startOnRunner(arguments, name: program.name, setup: setup, in: prefix, log: log, result: result,
                                 launchPolicy: policy, commandOutput: output, events: events, onExit: onExit)
    }

    func launchOnRunner(tool: WineTool, in prefix: Prefix,
                        setup: (runtime: WineRuntime, client: RunnerClient, target: String),
                        events: (@Sendable (RunnerEvent) -> Void)?,
                        onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        let log = logFile(for: prefix, name: tool.rawValue)
        let result = runnerResultFile(forLog: log)
        let arguments = RunnerClient.toolArguments(prefix: prefix.directory, target: setup.target, tool: tool.runnerTool, result: result)
        return try startOnRunner(arguments, name: tool.displayName, setup: setup, in: prefix, log: log, result: result,
                                 events: events, onExit: onExit)
    }

    func launchOnRunner(executable: URL, arguments: [String] = [], isCommand: Bool = false,
                        environment: [EnvironmentVariable] = [], commandOutput: URL? = nil, in prefix: Prefix,
                        setup: (runtime: WineRuntime, client: RunnerClient, target: String),
                        events: (@Sendable (RunnerEvent) -> Void)?,
                        onExit: @escaping @Sendable (Int32) -> Void) throws -> Int32 {
        // Saved commands can reach this helper without the Finder presenter. The
        // user's private guest files are never transferable installer payloads.
        guard !DarwinFEXDrive.isInState(executable) else { throw FineWineError(tr("error.destination_unavailable")) }
        let ext = executable.pathExtension.lowercased()
        guard ext == "exe" || ext == "msi" else { throw FineWineError(tr("runner.err_file_kind", executable.lastPathComponent)) }
        let log = logFile(for: prefix, name: executable.lastPathComponent)
        let result = runnerResultFile(forLog: log)
        if ext == "msi", setup.runtime.id == RuntimeStore.fexRunnerID {
            guard setup.runtime.runnerHello?.has("fex.msi.v1") == true, environment.isEmpty,
                  FEXCommandTarget.acceptsMSIArguments(arguments) else {
                throw FineWineError(tr("runner.err_file_kind", executable.lastPathComponent))
            }
        }
        let policy = ext == "msi" ? nil : try DarwinFEXLaunchPolicy.Invocation(runtime: setup.runtime, isCommand: isCommand,
                                                                               arguments: arguments, environment: environment)
        let command = RunnerClient.runFileArguments(prefix: prefix.directory, target: setup.target, file: executable,
                                                    arguments: policy == nil ? arguments : [], result: result)
        return try startOnRunner(command, name: executable.lastPathComponent, setup: setup, in: prefix, log: log, result: result,
                                 launchPolicy: policy, commandOutput: commandOutput, events: events, onExit: onExit)
    }

    // MARK: Stopping

    /// Shut Down for a runner prefix: `stop`, which asks the windows to close and ends the rest
    /// after 10 s (§2A.4). Never stops the VM.
    func shutDownOnRunner(_ prefix: Prefix) throws {
        guard let setup = try runnerSetup(for: prefix, needsTarget: false), !setup.target.isEmpty else { return }
        try setup.client.stop(prefix: prefix.directory, target: setup.target, force: false)
    }

    /// Force Shut Down for a runner prefix: SIGTERM to every runner process FineWine started for
    /// it, then `stop --force`. Returns how many runner processes there were.
    func forceShutDownOnRunner(_ prefix: Prefix) -> Int {
        let pids = RunnerProcesses.shared.pids(prefix: prefix.directory)
        pids.forEach(endProcess)
        if let setup = try? runnerSetup(for: prefix, needsTarget: false), !setup.target.isEmpty {
            _ = try? setup.client.stop(prefix: prefix.directory, target: setup.target, force: true)
        }
        return pids.count
    }
}
