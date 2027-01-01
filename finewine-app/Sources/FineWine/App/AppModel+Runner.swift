import AppKit
import FineWineCore

/// The runner's program picker for one prefix.
struct RunnerProgramsRequest: Identifiable {
    let id: UUID
}

/// The loading window of one run command on a runner, touched on the main actor only.
@MainActor
private final class RunnerLaunchStatus: @unchecked Sendable {
    var window = RunnerLoadingWindow()
    var token: UUID?
}

extension PrefixMetadata {
    /// Check the named runtime, not a bundled Wine fallback for a missing runner.
    func usesRunner(in runtimes: [WineRuntime]) -> Bool {
        runtimes.first { $0.id == runtimeID }?.isRunner ?? looksLikeRunnerPrefix
    }
}

extension Prefix {
    /// Menu actions can run later, including after another prefix in a batch has restarted.
    func winebootTarget(current: Prefix?, runtimes: [WineRuntime], busy: Bool) -> Prefix? {
        guard !busy, let current, OpenedFilePresenter.sameTarget(self, current),
              !current.isFEXMetadataPrefix, !current.metadata.usesRunner(in: runtimes) else { return nil }
        return current
    }
}

/// Prefixes on a runner runtime (runner contract §2A).
extension AppModel {
    /// Whether the prefix runs its programs through a runner, from the runtimes already listed.
    func isOnRunner(_ prefix: Prefix) -> Bool {
        prefix.metadata.runtimeID != nil && prefix.metadata.usesRunner(in: runtimes)
    }

    /// Usable Wine runtimes only: for what needs Wine (a prefix made for an opened file, a bottle).
    var usableWineRuntimes: [WineRuntime] { usableRuntimes.filter { !$0.isRunner } }

    /// What a run command on a runner says while it runs: the loading window while the VM gets
    /// ready (§2A.12: only for a `vm:` line other than `ready`; closed at `ready` or the end),
    /// and an alert when the runner could not run it.
    func runnerEvents(starting name: String, in prefix: Prefix) -> @Sendable (RunnerEvent) -> Void {
        let status = RunnerLaunchStatus()
        let runtime = runtime(for: prefix)
        let alertTitle = tr("dialog.err_prog_start", name)
        return { event in
            Task { @MainActor in
                switch event {
                case .progress(let progress):
                    switch status.window.take(progress) {
                    case .show(let message):
                        let title = runtime?.isFEXDarwinRunner == true
                            ? tr("splash.starting_program", name) : tr("runner.starting_title", name)
                        status.token = StatusSplash.shared.show(title: title, message: message)
                    case .update(let message): StatusSplash.shared.update(status.token, message: message)
                    case .close: StatusSplash.shared.hide(status.token)
                    case .none: break
                    }
                case .ended(_, let message):
                    if status.window.end() == .close { StatusSplash.shared.hide(status.token) }
                    if let message {
                        AppModel.shared.alert = AppAlert(title: alertTitle, message: message)
                        AppModel.shared.openMainWindow()
                    }
                }
            }
        }
    }

    /// The targets (VMs) a runner offers, asked off the main thread.
    func runnerTargets(for runtime: WineRuntime) async -> Result<[RunnerTarget], Error> {
        let service = UncheckedBox(service)
        return await Task.detached(priority: .userInitiated) {
            Result { try service.value.runnerTargets(for: runtime) }
        }.value
    }

    func setRunnerTarget(_ target: String?, for prefix: Prefix) {
        do { replace(try service.setRunnerTarget(target, for: self.prefix(prefix.id) ?? prefix)) }
        catch { show(error, title: tr("dialog.err_settings_save")) }
    }

    /// The menu bar and Add New use the same picker. FEX's listing isn't a
    /// Wine prefix: only its verified drive can supply an installed executable.
    func chooseProgram(in prefix: Prefix) {
        if prefix.isFEXMetadataPrefix {
            Task {
                let path = await OpenedFilePresenter.browseCommand(
                    in: prefix, model: self, installedOnly: true,
                    missingDrive: { self.findInstalledPrograms(in: $0) })
                guard let path, let current = OpenedFilePresenter.currentPrefix(prefix, in: self) else { return }
                var draft = FEXProgramDraft()
                draft.executable = path
                switch draft.program(in: current.metadata) {
                case .success(let program): addProgram(program, to: current)
                case .failure(let problem): show(FineWineError(draft.pathHint(problem)), title: tr("dialog.err_prog_add"))
                }
            }
        } else if isOnRunner(prefix) {
            findInstalledPrograms(in: prefix)
        } else if let url = Panels.chooseExecutable(in: prefix.driveC, message: tr("dialog.choose_program_in_prefix")),
                  let current = OpenedFilePresenter.currentPrefix(prefix, in: self) {
            addProgram(Program(name: url.deletingPathExtension().lastPathComponent,
                               windowsPath: WindowsPath.windowsPath(for: url, inPrefix: current.directory)), to: current)
        }
    }

    /// Only an explicit picker request scans the guest's Start Menu and desktop.
    func runnerProgramChoices(in prefix: Prefix) async -> Result<(offered: [RunnerProgram], installed: [Program]), Error> {
        let service = UncheckedBox(service)
        return await Task.detached(priority: .userInitiated) {
            Result { try service.value.runnerProgramChoices(in: prefix) }
        }.value
    }

    func addRunnerPrograms(_ programs: [RunnerProgram], installed: [Program], to prefix: Prefix) async throws {
        guard let current = OpenedFilePresenter.currentPrefix(prefix, in: self) else {
            throw FineWineError(tr("error.destination_unavailable"))
        }
        busy[current.id] = tr("runner.programs_add")
        defer { busy[current.id] = nil }
        let service = UncheckedBox(service)
        let result = try await Task.detached(priority: .userInitiated) {
            try service.value.addRunnerPrograms(programs, installed: installed, to: current)
        }.value
        replace(result.prefix)
        iconRevision += 1
    }
}
