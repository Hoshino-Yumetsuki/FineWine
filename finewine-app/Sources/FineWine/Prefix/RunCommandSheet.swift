import AppKit
import SwiftUI
import FineWineCore

/// Keep the logging choices and their destination together so a prefix change invalidates
/// the whole draft immediately, even before SwiftUI delivers its next change notification.
struct RunCommandTarget {
    let prefixID: UUID
    let opened = Date()
    var logging = false
    var channels = ""
    var logFile: URL?

    mutating func select(_ id: UUID) {
        if prefixID != id { self = RunCommandTarget(prefixID: id) }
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
    @State private var variables: [EnvironmentVariable] = []
    @State private var error: String?
    @FocusState private var commandFocused: Bool

    init(prefixID: UUID) {
        _target = State(initialValue: RunCommandTarget(prefixID: prefixID))
    }

    private var prefixID: UUID { target.prefixID }
    private var prefix: Prefix? { model.prefix(prefixID) }
    private var onRunner: Bool { prefix.map(model.isOnRunner) ?? false }
    private var presentation = RunnerPresentation()
    private var runner: RunnerSettings {
        presentation.settings(for: prefix.flatMap { model.runtime(for: $0) }, selectedID: prefix?.metadata.runtimeID)
    }

    private var fexPackage: Bool {
        guard prefix?.metadata.runtimeID == RuntimeStore.fexRunnerID,
              let path = ProgramScanner.splitArguments(command).first else { return false }
        return path.hasPrefix("/") && path.lowercased().hasSuffix(".msi")
    }

    private func showsCommandLog(in prefix: Prefix) -> Bool {
        guard onRunner else { return true }
        guard runner.usesFEX && runner.showsLaunchPolicy else { return false }
        let program = try? Program.command(command, in: prefix, onRunner: true)
        return runner.allowsCommandLog(for: program, in: prefix.metadata, onRunner: true)
    }

    var body: some View {
        let empty = command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let disabled = empty || prefix == nil || model.busy[prefixID] != nil
            || (!onRunner && !EnvironmentVariable.perProgramProblems(variables).isEmpty)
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
                    TextField(l10n.tr("command.line"), text: $command, prompt: Text(#"notepad "C:\My Files\notes.txt""#))
                        .labelsHidden().textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .focused($commandFocused)
                    Button(l10n.tr("command.browse")) { Task { await browse() } }.fwButton().fixedSize()
                }
                if !onRunner || (runner.usesFEX && runner.showsLaunchPolicy && !fexPackage) {
                    Divider()
                    Text(l10n.tr("editor.environment_card")).font(.headline)
                    ViewThatFits(in: .vertical) {
                        environmentEditor.fixedSize(horizontal: false, vertical: true)
                        ScrollView { environmentEditor.padding(4) }
                    }
                    .frame(maxHeight: 156, alignment: .top)
                }
            }
            .glassCard()
            if let prefix, showsCommandLog(in: prefix) { logOptions(prefix).id(prefix.id) }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(l10n.tr("command.save")) { submit(save: true) }
                    .fwButton().disabled(disabled)
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }.fwButton().keyboardShortcut(.cancelAction)
                Button(l10n.tr("dialog.run_btn")) { submit(save: false) }
                    .fwProminentButton().keyboardShortcut(.defaultAction).disabled(disabled)
            }
        }
        .padding(22)
        .frame(width: 590)
        .background { Backdrop() }
        .task(id: prefix?.metadata.runtimeID) { await presentation.observe(prefix?.metadata.runtimeID, in: model) }
        .onAppear { commandFocused = true }
        .onChange(of: command) { error = nil }
        .onChange(of: prefixID) { error = nil }
    }

    private var environmentEditor: some View {
        EnvironmentEditor(variables: $variables, refusesPrefixOnly: true, fex: runner.usesFEX)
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
        guard let prefix, model.busy[prefix.id] == nil else { return }
        do {
            var program = try Program.command(command, in: prefix, onRunner: onRunner,
                                              environment: fexPackage ? [] : runner.commandEnvironment(variables, onRunner: onRunner))
            if save {
                guard let name = Panels.askForName(title: l10n.tr("command.save"), current: program.name,
                                                  action: l10n.tr("app.save"), allowUnchanged: true) else { return }
                program.name = name
                model.replace(try model.service.addProgram(program, to: prefix))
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
