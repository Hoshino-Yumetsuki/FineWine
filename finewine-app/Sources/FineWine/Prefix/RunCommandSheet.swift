import AppKit
import SwiftUI
import FineWineCore

/// The command line can be retargeted. Its environment and log destination cannot.
struct RunCommandTarget {
    let prefixID: UUID
    let opened = Date()
    var variables: [EnvironmentVariable] = []
    var logging = false
    var channels = ""
    var logFile: URL?

    mutating func select(_ id: UUID) {
        if prefixID != id { self = RunCommandTarget(prefixID: id) }
    }

    func fexCommand(_ text: String, in prefix: Prefix, hello: RunnerHello?) -> (program: Program, allowsOptions: Bool)? {
        guard prefix.id == prefixID, FEXProgramDraft.supports(prefix.metadata), let hello,
              var program = try? Program.command(text, in: prefix, onRunner: true),
              let destination = FEXCommandTarget(program, hello: hello) else { return nil }
        let runner = RunnerSettings(fexHello: hello)
        let allowsOptions = destination != .localMSI && runner.showsLaunchPolicy
        if allowsOptions { program.environment = runner.commandEnvironment(variables, onRunner: true) }
        return (program, allowsOptions)
    }

    func commandLog(for program: Program, in prefix: Prefix, runner: RunnerSettings,
                    onRunner: Bool, defaultFile: @autoclosure () -> URL) -> CommandLog? {
        guard logging, prefix.id == prefixID,
              runner.allowsCommandLog(for: program, in: prefix.metadata, onRunner: onRunner) else { return nil }
        return CommandLog(file: logFile ?? defaultFile(), extraChannels: channels)
    }
}

struct RunCommandSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = LanguageManager.shared
    @State private var target: RunCommandTarget
    @State private var command = ""
    @State private var receipt: (runtime: WineRuntime, hello: RunnerHello)?
    @State private var error: String?
    @FocusState private var commandFocused: Bool

    init(prefixID: UUID) {
        _target = State(initialValue: RunCommandTarget(prefixID: prefixID))
    }

    private var prefixID: UUID { target.prefixID }
    private var prefix: Prefix? { model.prefix(prefixID) }
    private var onRunner: Bool { fex || (prefix.map(model.isOnRunner) ?? false) }
    private var fex: Bool { prefix?.isFEXMetadataPrefix == true }
    private var fexHello: RunnerHello? {
        guard let prefix, prefix.isFEXMetadataPrefix, let receipt, receipt.runtime == model.runtime(for: prefix) else { return nil }
        return receipt.hello
    }
    private var runner: RunnerSettings { fex ? RunnerSettings(fexHello: fexHello) : .standard }

    // MSI is not a RunnerSettings feature. Read it and the EXE launch policy from
    // one hello, off the main actor, including refreshes of an unchanged manifest.
    private func observeRunner() async {
        receipt = nil
        guard fex else { return }
        for await runtimes in model.$runtimes.values {
            guard !Task.isCancelled else { return }
            receipt = nil
            guard let runtime = runtimes.first(where: { $0.id == RuntimeStore.fexRunnerID && $0.isRunner }) else { continue }
            let hello = await Task.detached(priority: .userInitiated) {
                runtime.isUsable ? runtime.runnerHello : nil
            }.value
            guard !Task.isCancelled else { return }
            if let hello, hello.isDarwinFEX { receipt = (runtime, hello) }
        }
    }

    var body: some View {
        let empty = command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let candidate = prefix.flatMap { target.fexCommand(command, in: $0, hello: fexHello) }
        let invalid = fex && !empty && candidate == nil
        let showsOptions = fex ? candidate?.allowsOptions == true : !onRunner
        let disabled = empty || invalid || prefix == nil || model.busy[prefixID] != nil
            || (!onRunner && !EnvironmentVariable.perProgramProblems(target.variables).isEmpty)
        let canRun = prefix.map {
            model.canOpenFile(in: $0) && (!$0.isFEXMetadataPrefix || (FEXProgramDraft.supports($0.metadata) && fexHello != nil))
        } ?? false
        VStack(alignment: .leading, spacing: 16) {
            Label(l10n.tr("command.title"), systemImage: "play.rectangle")
                .font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 12) {
                Picker(l10n.tr("shell.panel_prefix"), selection: Binding(get: { prefixID }, set: { target.select($0) })) {
                    ForEach(model.listedPrefixes) { item in
                        Text(item.name).tag(item.id).disabled(model.busy[item.id] != nil)
                    }
                }
                .pickerStyle(.menu)
                HStack {
                    Text(l10n.tr("command.line"))
                    TextField(l10n.tr("command.line"), text: $command,
                              prompt: Text(fex ? l10n.tr("command.fex_placeholder") : #"notepad "C:\My Files\notes.txt""#))
                        .labelsHidden().textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .focused($commandFocused)
                    Button(l10n.tr("command.browse")) { Task { await browse() } }.fwButton().fixedSize().disabled(!canRun)
                }
                if fex {
                    Text(l10n.tr("command.fex_detail")).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showsOptions {
                    Divider()
                    Text(l10n.tr("editor.environment_card")).font(.headline)
                    ViewThatFits(in: .vertical) {
                        environmentEditor.fixedSize(horizontal: false, vertical: true)
                        ScrollView { environmentEditor.padding(4) }
                    }
                    .id(prefixID)
                    .frame(maxHeight: 156, alignment: .top)
                }
            }
            .glassCard()
            if let prefix, showsOptions { logOptions(prefix).id(prefix.id) }
            if let message = invalid ? l10n.tr("command.fex_invalid") : error {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(l10n.tr("command.save")) { submit(save: true) }
                    .fwButton().disabled(disabled)
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }.fwButton().keyboardShortcut(.cancelAction)
                Button(l10n.tr("dialog.run_btn")) { submit(save: false) }
                    .fwProminentButton().keyboardShortcut(.defaultAction).disabled(disabled || !canRun)
            }
        }
        .padding(22)
        .frame(width: 590)
        .background { Backdrop() }
        .task(id: prefix?.metadata.runtimeID) { await observeRunner() }
        .onAppear { commandFocused = true }
        .onChange(of: command) { error = nil }
        .onChange(of: prefixID) { error = nil }
    }

    private var environmentEditor: some View {
        EnvironmentEditor(variables: $target.variables, refusesPrefixOnly: true, runner: runner)
    }

    private func browse() async {
        guard let prefix else { return }
        let current = try? Program.command(command, in: prefix, onRunner: onRunner)
        let path: String
        if onRunner {
            guard let url = await OpenedFilePresenter.browse(in: prefix, model: model), prefixID == prefix.id else { return }
            path = url.path
        } else {
            let start = WindowsPath.folderToBrowse(from: current?.windowsPath ?? "", inPrefix: prefix.directory)
            guard let url = Panels.chooseExecutable(in: start, message: l10n.tr("command.detail"), shellTarget: true) else { return }
            path = WindowsPath.windowsPath(for: url, inPrefix: prefix.directory)
        }
        // Selecting an installer must not copy switches (including silent mode) from a prior command.
        let installer = prefix.metadata.runtimeID == RuntimeStore.fexRunnerID && path.lowercased().hasSuffix(".msi")
        command = ([path] + (installer ? [] : current?.arguments ?? [])).map(ProgramScanner.quotedArgument).joined(separator: " ")
        commandFocused = true
    }

    private func defaultLogFile(_ prefix: Prefix) -> URL {
        model.service.logFile(for: prefix, name: prefix.name, date: target.opened)
    }

    private func logOptions(_ prefix: Prefix) -> some View {
        let file = target.logFile ?? defaultLogFile(prefix)
        return VStack(alignment: .leading, spacing: 10) {
            Toggle(l10n.tr("command.log"), isOn: $target.logging).toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(l10n.tr("command.channels"))
                    TextField("+seh,+tid", text: $target.channels)
                        .textFieldStyle(.roundedBorder).font(.body.monospaced())
                    Menu {
                        ForEach(["+timestamp", "+tid", "+pid", "+seh", "+loaddll", "+file", "+reg", "+d3d", "+vulkan"], id: \.self) { channel in
                            Button(channel) {
                                if !target.channels.isEmpty && !target.channels.hasSuffix(",") { target.channels += "," }
                                target.channels += channel
                            }
                            .disabled(target.channels.split(separator: ",").contains(Substring(channel)))
                        }
                    } label: {
                        Label(l10n.tr("command.channels"), systemImage: "plus").labelStyle(.iconOnly)
                    }
                    .fixedSize()
                }
                HStack {
                    Text(l10n.tr("command.file"))
                    Text((file.path as NSString).abbreviatingWithTildeInPath)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(file.path).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button(l10n.tr("app.change")) {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = file.lastPathComponent
                        panel.directoryURL = file.deletingLastPathComponent()
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, prefixID == prefix.id { target.logFile = panel.url }
                    }.fwButton().fixedSize()
                }
            }
            .padding(.leading, 20).disabled(!target.logging).opacity(target.logging ? 1 : 0.55)
        }
        .glassCard()
    }

    private func submit(save: Bool) {
        guard let prefix, model.busy[prefix.id] == nil, save || model.canOpenFile(in: prefix) else { return }
        do {
            let hello = fexHello
            var program: Program
            if prefix.isFEXMetadataPrefix {
                guard let candidate = target.fexCommand(command, in: prefix, hello: hello) else {
                    throw FineWineError(l10n.tr("command.fex_invalid"))
                }
                program = candidate.program
                if program.windowsPath.hasPrefix("/"), DarwinFEXDrive.isInState(URL(fileURLWithPath: program.windowsPath)) {
                    throw FineWineError(l10n.tr("command.fex_invalid"))
                }
                if let problem = EnvironmentVariable.perProgramProblems(program.environment).first { throw FineWineError(problem) }
            } else {
                program = try Program.command(command, in: prefix, onRunner: onRunner,
                                              environment: runner.commandEnvironment(target.variables, onRunner: onRunner))
            }
            if save {
                guard let name = Panels.askForName(title: l10n.tr("command.save"), current: program.name,
                                                  action: l10n.tr("app.save"), allowUnchanged: true) else { return }
                // The naming panel runs a modal event loop. Don't save into a stale prefix or receipt.
                guard let current = self.prefix, OpenedFilePresenter.sameTarget(prefix, current),
                      model.busy[current.id] == nil, hello == fexHello else { return }
                program.name = name
                model.replace(try model.service.addProgram(program, to: current))
            } else {
                let log = target.commandLog(for: program, in: prefix, runner: runner, onRunner: onRunner,
                                            defaultFile: defaultLogFile(prefix))
                model.runCommand(program, in: prefix, log: log)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
