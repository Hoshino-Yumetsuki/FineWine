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

    /// EXE arguments can follow a different EXE. Installer switches belong
    /// only to the selected package, in both Run and the saved command editor.
    static func pickedLine(_ path: String, replacing current: Program?, fex: Bool) -> String {
        let old = current?.windowsPath ?? ""
        let carryArguments = !fex || (path.lowercased().hasSuffix(".exe") && old.lowercased().hasSuffix(".exe") &&
                                     (old.hasPrefix("/") || old.lowercased().hasPrefix(#"c:\"#)))
        return line(path, arguments: carryArguments ? current?.arguments ?? [] : [], fex: fex)
    }

    static func line(_ path: String, arguments: [String], fex: Bool) -> String {
        var target = ProgramScanner.quotedArgument(path)
        // A picked or saved target is already unambiguous. Don't let the pasted-file
        // heuristic turn `/tool.exe other.exe` into a different local executable.
        if fex, path.hasPrefix("/"), !arguments.isEmpty, target == path { target = "\"\(path)\"" }
        return ([target] + arguments.map(ProgramScanner.quotedArgument)).joined(separator: " ")
    }

    // Program.command also recognizes a pasted, existing Mac file with spaces.
    // Reject newlines before it trims the line. Classification still requires a receipt.
    static func parseFEXLine(_ text: String, in prefix: Prefix) -> Program? {
        guard FEXProgramDraft.supports(prefix.metadata), !text.contains(where: \.isNewline),
              let parsed = try? Program.command(text, in: prefix, onRunner: true) else { return nil }
        return DarwinFEXDocument.notepadCommand(parsed) ?? parsed
    }

    // These are runner `tool` requests, not programs resolved through PATH.
    // No shell, explorer, parameters, command environment, output override or saved alias.
    func fexTools(in prefix: Prefix, hello: RunnerHello?) -> [WineTool] {
        guard prefix.id == prefixID, FEXProgramDraft.supports(prefix.metadata),
              prefix.metadata.settings.keepsFEXDownloadsPrivate,
              let hello, hello.isDarwinFEX, hello.has("fex.display.v1") else { return [] }
        return [.notepad, .regedit, .taskmgr, .control, .winecfg, .uninstaller]
    }

    func fexTool(_ text: String, in prefix: Prefix, hello: RunnerHello?) -> WineTool? {
        guard text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let name = text.trimmingCharacters(in: .whitespaces).lowercased()
        return fexTools(in: prefix, hello: hello).first { name == $0.rawValue || name == $0.rawValue + ".exe" }
    }

    // Bad options must not hide the editor that can fix them. Only an invalid
    // destination removes the candidate and its options altogether.
    struct FEXCandidate {
        let program: Program
        let allowsOptions: Bool
        let problem: String?

        func validated(as name: String? = nil) throws -> Program {
            if let problem { throw FineWineError(problem) }
            if program.windowsPath.hasPrefix("/"), DarwinFEXDrive.isInState(URL(fileURLWithPath: program.windowsPath)) {
                throw FineWineError(tr("command.fex_invalid"))
            }
            guard let name else { return program }
            guard let title = FEXProgramDraft.displayName(name) else { throw FineWineError(tr("editor.name_label")) }
            var saved = program
            saved.name = title
            return saved
        }
    }

    func fexCommand(_ text: String, in prefix: Prefix, hello: RunnerHello?) -> FEXCandidate? {
        guard prefix.id == prefixID, let hello, var program = Self.parseFEXLine(text, in: prefix),
              let destination = FEXCommandTarget(program, hello: hello),
              destination != .guestDocument || prefix.metadata.settings.keepsFEXDownloadsPrivate else { return nil }
        let runner = RunnerSettings(fexHello: hello)
        guard destination != .localMSI, runner.showsLaunchPolicy else {
            return FEXCandidate(program: program, allowsOptions: false, problem: nil)
        }
        program.environment = runner.commandEnvironment(variables, onRunner: true)
        do {
            let visible = variables.filter { runner.showsFEXVariable($0.name) }
            if let problem = EnvironmentVariable.perProgramProblems(visible).first { throw FineWineError(problem) }
            try DarwinFEXLaunchPolicy.validateProgramEnvironment(visible, hello: hello, prefix: prefix.metadata.settings)
            return FEXCandidate(program: program, allowsOptions: true, problem: nil)
        } catch {
            return FEXCandidate(program: program, allowsOptions: true, problem: error.localizedDescription)
        }
    }

    func commandLog(for program: Program, in prefix: Prefix, runner: RunnerSettings,
                    onRunner: Bool, hello: RunnerHello? = nil, defaultFile: @autoclosure () -> URL) -> CommandLog? {
        guard logging, prefix.id == prefixID,
              runner.allowsCommandLog(for: program, in: prefix.metadata, onRunner: onRunner, hello: hello) else { return nil }
        return CommandLog(file: logFile ?? defaultFile(), extraChannels: channels)
    }
}

struct RunCommandSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = LanguageManager.shared
    @State private var target: RunCommandTarget
    @State private var command = ""
    @State private var browsing = false
    private var presentation = RunnerPresentation()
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
        guard let prefix, prefix.isFEXMetadataPrefix else { return nil }
        return presentation.hello(for: model.runtime(for: prefix))
    }
    private var runner: RunnerSettings {
        presentation.settings(for: prefix.flatMap { model.runtime(for: $0) }, selectedID: prefix?.metadata.runtimeID)
    }

    var body: some View {
        let empty = command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let documents = prefix.map {
            FEXProgramDraft.supports($0.metadata) && $0.metadata.settings.keepsFEXDownloadsPrivate && DarwinFEXDocument.supported(by: fexHello)
        } ?? false
        let tools = prefix.map { target.fexTools(in: $0, hello: fexHello) } ?? []
        let tool = prefix.flatMap { target.fexTool(command, in: $0, hello: fexHello) }
        let candidate = prefix.flatMap { target.fexCommand(command, in: $0, hello: fexHello) }
        let problem = fex && !empty && tool == nil && candidate == nil ? l10n.tr("command.fex_invalid") : candidate?.problem
        let showsOptions = fex ? candidate?.allowsOptions == true : !onRunner
        let disabled = browsing || empty || problem != nil || prefix == nil || model.busy[prefixID] != nil
            || (fex && model.copies[prefixID] != nil)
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
                              prompt: Text(fex && !documents ? l10n.tr("command.fex_placeholder") : #"notepad "C:\My Files\notes.txt""#))
                        .labelsHidden().textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .focused($commandFocused)
                    if !tools.isEmpty {
                        Menu {
                            ForEach(tools) { item in
                                Button { command = item.rawValue; commandFocused = true } label: {
                                    Label(item.displayName, systemImage: item.symbol)
                                }
                            }
                        } label: {
                            Label(l10n.tr("context.wine_tools"), systemImage: "wrench.and.screwdriver").labelStyle(.iconOnly)
                        }
                        .fixedSize().disabled(browsing).help(l10n.tr("context.wine_tools"))
                    }
                    Button(l10n.tr("command.browse")) { Task { await browse() } }
                        .fwButton().fixedSize().disabled(browsing || !canRun)
                }
                if fex {
                    VStack(alignment: .leading, spacing: 4) {
                        if let tool {
                            Label(tool.displayName, systemImage: tool.symbol)
                            Text(tool.summary)
                        } else {
                            Text(l10n.tr("command.fex_detail"))
                            if documents { Text(l10n.tr("command.fex_documents")) }
                        }
                    }
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
            if let message = problem ?? error {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(l10n.tr("command.save")) { submit(save: true) }
                    .fwButton().disabled(disabled || tool != nil)
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }.fwButton().keyboardShortcut(.cancelAction)
                Button(l10n.tr("dialog.run_btn")) { submit(save: false) }
                    .fwProminentButton().keyboardShortcut(.defaultAction).disabled(disabled || !canRun)
            }
        }
        .padding(22)
        .frame(width: 590)
        .background { Backdrop() }
        .task(id: prefix?.metadata.runtimeID) { await presentation.observe(prefix?.metadata.runtimeID, in: model) }
        .onAppear { commandFocused = true }
        .onChange(of: command) { error = nil }
        .onChange(of: prefixID) { error = nil }
        .onChange(of: target.variables) { error = nil }
        .onChange(of: target.channels) { error = nil }
    }

    private var environmentEditor: some View {
        EnvironmentEditor(variables: $target.variables, refusesPrefixOnly: true, runner: runner)
    }

    private func browse() async {
        guard let prefix, !browsing else { return }
        let current = fex ? RunCommandTarget.parseFEXLine(command, in: prefix)
                          : (try? Program.command(command, in: prefix, onRunner: onRunner))
        let path: String
        if onRunner {
            let opened = target.opened, original = command
            browsing = true
            defer { browsing = false }
            guard let selection = await OpenedFilePresenter.browseCommand(in: prefix, model: model),
                  prefixID == prefix.id, target.opened == opened, command == original else { return }
            path = selection
        } else {
            let start = WindowsPath.folderToBrowse(from: current?.windowsPath ?? "", inPrefix: prefix.directory)
            guard let url = Panels.chooseExecutable(in: start, message: l10n.tr("command.detail"), shellTarget: true) else { return }
            path = WindowsPath.windowsPath(for: url, inPrefix: prefix.directory)
        }
        command = RunCommandTarget.pickedLine(path, replacing: current, fex: prefix.isFEXMetadataPrefix)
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
        guard !browsing, let prefix, model.busy[prefix.id] == nil, save || model.canOpenFile(in: prefix),
              !prefix.isFEXMetadataPrefix || model.copies[prefix.id] == nil else { return }
        do {
            let hello = fexHello
            var program: Program
            let candidate = target.fexCommand(command, in: prefix, hello: hello)
            if prefix.isFEXMetadataPrefix {
                // Re-check the private target at dispatch, not just when the sheet appeared.
                guard model.isOnRunner(prefix),
                      model.service.prefixes.load(directory: prefix.directory)?.metadata == prefix.metadata else {
                    throw FineWineError(l10n.tr("error.destination_unavailable"))
                }
                if !save, let tool = target.fexTool(command, in: prefix, hello: hello) {
                    model.launch(tool, in: prefix)
                    dismiss()
                    return
                }
                guard let candidate else { throw FineWineError(l10n.tr("command.fex_invalid")) }
                program = try candidate.validated()
            } else {
                program = try Program.command(command, in: prefix, onRunner: onRunner,
                                              environment: runner.commandEnvironment(target.variables, onRunner: onRunner))
            }
            if save {
                let runtime = model.runtime(for: prefix), revision = model.restoreRevisions[prefix.id, default: 0]
                guard let name = Panels.askForName(title: l10n.tr("command.save"), current: program.name,
                                                  action: l10n.tr("app.save"), allowUnchanged: true) else { return }
                // The naming panel runs a modal event loop. Don't save into a stale prefix or receipt.
                guard let current = self.prefix, OpenedFilePresenter.sameTarget(prefix, current),
                      model.busy[current.id] == nil, hello == fexHello else { return }
                if current.isFEXMetadataPrefix {
                    guard let candidate, model.copies[current.id] == nil, runtime == model.runtime(for: current),
                          revision == model.restoreRevisions[current.id, default: 0],
                          current.metadata.settings == prefix.metadata.settings,
                          model.service.prefixes.load(directory: current.directory)?.metadata == current.metadata else {
                        throw FineWineError(l10n.tr("error.destination_unavailable"))
                    }
                    // An alias can change while the name panel is open. Recheck the
                    // selected file, not a fresh interpretation of the command text.
                    program = try candidate.validated(as: name)
                } else { program.name = name }
                model.replace(try model.service.addProgram(program, to: current))
            } else {
                let log = target.commandLog(for: program, in: prefix, runner: runner, onRunner: onRunner,
                                            hello: hello, defaultFile: defaultLogFile(prefix))
                model.runCommand(program, in: prefix, log: log)
            }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
