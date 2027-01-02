import SwiftUI
import AppKit
import FineWineCore
import UniformTypeIdentifiers

/// One prefix: its name and tags (location, runtime, Steam, size, the user's tags) over the
/// section chosen in the toolbar (Programs, Configuration, Game Files, Details).
struct PrefixDetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @Binding var section: PrefixSection
    /// The toolbar's search text: each section filters what it shows by it.
    let search: String

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch section {
                case .configuration:
                    // scrolls by itself: its Apply button floats over the settings
                    ConfigurationTab(prefix: prefix, search: search)
                        .id(model.restoreRevisions[prefix.id])
                case .files:
                    GameFilesTab(prefix: prefix, search: search)
                        // Drop file selection, snapshots and the presented editor on a target change.
                        .id(GameFilesTarget(prefix))
                        .id(model.restoreRevisions[prefix.id])
                case .programs:
                    ScrollView {
                        ProgramsTab(prefix: prefix, search: search)
                            .padding(20)
                            .frame(maxWidth: .infinity)
                    }
                case .details:
                    DetailsTab(prefix: prefix, search: search)
                }
            }
            .disabled(model.busy[prefix.id] != nil)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(prefix.name).font(.title2.weight(.semibold)).lineLimit(1)
                PrefixTagLine(prefix: prefix, section: $section)
            }
            Spacer()
            if let status = model.busy[prefix.id] {
                if let fraction = model.copies[prefix.id]?.stage.fraction {
                    ProgressView(value: fraction).frame(width: 90)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(status).foregroundStyle(.secondary).monospacedDigit()
                if let copy = model.copies[prefix.id] {
                    Button(l10n.tr("app.cancel")) { model.cancelCopy(prefix.id) }.fwButton()
                        .disabled(copy.isCancelled)
                }
            } else if model.isRunning(prefix) {
                Menu {
                    Button(l10n.tr("menu.shut_down")) { Task { await model.shutDown(prefix) } }
                    Button(l10n.tr("menu.force_shut_down"), role: .destructive) { Task { await model.forceShutDown(prefix) } }
                } label: {
                    Label(l10n.tr("menu.shut_down"), systemImage: "power")
                } primaryAction: {
                    Task { await model.shutDown(prefix) }
                }
                .menuStyle(.button).buttonStyle(.glass)
                .fwButton()
                .fixedSize()
                .help(l10n.tr("detail.stop_prefix_help"))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }
}

extension PrefixMetadata {
    /// Only local Wine writes settings to the registry and records appliedSettings.
    func hasUnappliedWineSettings(onRunner: Bool) -> Bool {
        !onRunner && settings != appliedSettings
    }
}

/// A prefix's tags, in one row: where it is kept, its runtime, Steam, its games' known
/// fixes, its profile, its size, whether it runs, and the user's own tags. Location and runtime open a menu.
struct PrefixTagLine: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.openSettings) private var openSettings
    let prefix: Prefix
    @Binding var section: PrefixSection
    @State private var knownFixes: [KnownGameFix] = []
    @State private var fexResult: (request: FEXGameFixRequest, list: FEXGameFixList)?
    @State private var runtimeRevision = 0

    var body: some View {
        if prefix.isFEXMetadataPrefix {
            let request = FEXGameFixRequest(prefix: prefix, runtime: model.runtime(for: prefix),
                                            busy: model.busy[prefix.id] != nil, running: model.isRunning(prefix),
                                            launches: model.running[prefix.id] ?? [], runtimeRevision: runtimeRevision)
            tags(fexFixes: fexResult?.request == request ? fexResult?.list : nil)
                .onReceive(model.$runtimes.dropFirst()) { _ in runtimeRevision += 1 }
                .task(id: request) {
                    guard !Task.isCancelled else { return }
                    fexResult = nil
                    guard request.canLoad, let runtime = request.runtime else { return }
                    let service = UncheckedBox(model.service)
                    let list = await Task.detached(priority: .utility) { [prefix] () -> FEXGameFixList? in
                        let runner = runtime.runnerSettings
                        guard !runner.fexGameFixKinds.isEmpty else { return nil }
                        // Do not contend for a launch lock while starting or running a game.
                        // Saved changes still have a useful read-only summary in that case.
                        let known = request.running || !request.launches.isEmpty ? [] : service.value.knownGameFixes(prefix)
                        return FEXGameFixList(known: known, changes: prefix.metadata.settings.gameFixChanges, runner: runner)
                    }.value
                    guard !Task.isCancelled, let list else { return }
                    fexResult = (request, list)
                }
        } else {
            tags(fexFixes: nil)
                .findsKnownGameFixes(of: prefix, runtimeID: model.runtime(for: prefix)?.id, found: $knownFixes)
        }
    }

    private func tags(fexFixes: FEXGameFixList?) -> some View {
        let busy = model.busy[prefix.id] != nil
        let fex = prefix.isFEXMetadataPrefix
        return FlowLayout(spacing: 6) {
            // This is the listing location. Show the verified C: separately for a runner.
            if !fex || FEXProgramDraft.supports(prefix.metadata) {
                PillMenu(text: model.placeName(prefix.place), symbol: model.placeSymbol(prefix.place)) {
                    Button(l10n.tr("app.show_in_finder")) { NSWorkspace.shared.activateFileViewerSelecting([prefix.directory]) }
                    Menu(l10n.tr("move.menu")) { MoveDestinations(prefix: prefix) }
                        .disabled(!model.canMove(prefix))
                    Button(l10n.tr("context.duplicate")) { Task { await model.duplicate(prefix) } }
                        .disabled(busy)
                }
                .help(l10n.tr("shell.location_help", prefix.directory.path))
            }

            let runtime = model.runtime(for: prefix)
            PillMenu(text: runtime?.name ?? l10n.tr("detail.no_runtime"),
                     symbol: runtime == nil ? "exclamationmark.triangle" : "cpu",
                     tint: runtime == nil ? .orange : .secondary) {
                Button(l10n.tr(fex ? "detail.tab_config" : "shell.change_runtime")) { section = .configuration }
                Button(l10n.tr("shell.manage_runtimes")) { openSettings() }
            }

            if prefix.isSteamPrefix, let appID = prefix.metadata.steamAppID {
                // made by the Steam tool for a game in the Steam library
                Pill(text: l10n.tr("steam.prefix_pill"), symbol: "gamecontroller.fill", tint: Look.accent)
                    .help(l10n.tr("steam.prefix_pill_help", appID))
            }
            if fex {
                if let fexFixes {
                    GameFixesTag(prefix: prefix, content: .fex(fexFixes) { section = .configuration })
                }
            } else if !model.isOnRunner(prefix), !knownFixes.isEmpty || !prefix.metadata.settings.gameFixChanges.isEmpty {
                GameFixesTag(prefix: prefix, content: .wine(knownFixes))
            }
            if let profile = model.profile(for: prefix) {
                Pill(text: profile.settings == prefix.metadata.settings
                        ? profile.name : l10n.tr("profile.pill_changed", profile.name),
                     symbol: "square.stack.3d.up")
                    .help(l10n.tr("profile.pill_help"))
            }
            if let size = model.sizeText(for: prefix) {
                Pill(text: size, symbol: "internaldrive").help(l10n.tr(fex ? "runner.fex.storage_scope" : "prefix.size_help"))
            }
            if model.isRunning(prefix) { Pill(text: l10n.tr("app.running"), symbol: "play.fill", tint: .green) }
            if prefix.metadata.hasUnappliedWineSettings(onRunner: fex || model.isOnRunner(prefix)) {
                Pill(text: l10n.tr("detail.settings_not_applied"), symbol: "clock.arrow.circlepath", tint: .orange)
            }
            ForEach(model.tags(for: prefix)) { TagPill(tag: $0) }
        }
    }
}

// MARK: - Programs

/// The prefix's programs as a grid of icons: a click plays one, a right-click offers the rest.
private struct ProgramsTab: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    let search: String

    private var shown: [Program] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return prefix.metadata.programs }
        return prefix.metadata.programs.filter { $0.name.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        if prefix.metadata.programs.isEmpty {
            EmptyState(symbol: "macwindow.badge.plus", title: l10n.tr("detail.no_programs_title"),
                       message: l10n.tr("detail.no_programs_desc")) {
                Button {
                    OpenedFilePresenter.runFile(in: prefix, model: model)
                } label: {
                    Label(l10n.tr("detail.run_installer"), systemImage: "arrow.down.circle")
                }
                .fwProminentButton()
                .disabled(!model.canOpenFile(in: prefix))
                .controlSize(.large)
                Button {
                    model.findInstalledPrograms(in: prefix)
                } label: {
                    Label(l10n.tr("detail.find_installed"), systemImage: "magnifyingglass")
                }
                .fwButton()
                .help(l10n.tr("detail.find_installed_help"))
            }
            .frame(minHeight: 320)
        } else if shown.isEmpty {
            NoSearchResults(search: search)
        } else {
            LazyVGrid(columns: ProgramTile.columns, spacing: 22) {
                ForEach(shown) { program in
                    ProgramTile(prefix: prefix, program: program)
                }
            }
        }
    }
}

/// Said when the search finds nothing.
struct NoSearchResults: View {
    @ObservedObject private var l10n = LanguageManager.shared
    let search: String

    var body: some View {
        ContentUnavailableView.search(text: search)
            .frame(maxWidth: .infinity, minHeight: 240)
    }
}

/// A program as an icon with its name under it. A click plays it; a right-click offers editing,
/// its shortcut app, diagnostics and removing it.
struct ProgramTile: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    let program: Program
    /// Set on Home: the right-click menu then also opens the program's prefix, and the tooltip
    /// names it.
    var openPrefix: (() -> Void)?
    @State private var editing: ProgramEditTarget?
    @State private var confirmingRemoval = false
    @State private var hovering = false
    @StateObject private var steamPlay = SteamPlayController()

    static let columns = [GridItem(.adaptive(minimum: 116, maximum: 150), spacing: 16)]

    private var hasShortcut: Bool {
        program.shortcutPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    var body: some View {
        Button {
            model.launch(program, in: prefix)
        } label: {
            VStack(spacing: 6) {
                ProgramArtwork(prefix: prefix, program: program, size: 64)
                    .overlay(alignment: .bottomTrailing) {
                        if hovering {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 22))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Look.wine)
                                .shadow(radius: 3)
                                .offset(x: 6, y: 6)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                Text(program.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.vertical, 10).padding(.horizontal, 6)
            .background(hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.snappy(duration: 0.15)) { hovering = inside } }
        .help(openPrefix == nil ? l10n.tr("shell.play_help", program.name)
              : l10n.tr("shell.play_in_help", program.name, prefix.name))
        .disabled(model.busy[prefix.id] != nil)
        .contextMenu { menu }
        .steamPlayDialogs(steamPlay)
        .sheet(item: $editing) { target in
            ProgramEditor(target: target).environmentObject(model)
        }
        .confirmationDialog(l10n.tr("detail.remove_program_title", program.name), isPresented: $confirmingRemoval) {
            Button(l10n.tr("app.remove"), role: .destructive) { model.removeProgram(program, from: prefix) }
        } message: {
            Text(l10n.tr("detail.remove_program_msg"))
        }
    }

    @ViewBuilder private var menu: some View {
        let target = ProgramEditTarget(prefix: prefix, original: program, revision: model.restoreRevisions[prefix.id, default: 0])
        Button(l10n.tr("app.play")) { model.launch(program, in: prefix) }
        // A Steam game's prefix: Steam starts it, so its tool is picked here too.
        if !program.isCommand, let appID = prefix.metadata.steamAppID, model.steamClient.isInstalled {
            SteamPlayWithMenu(appID: appID, name: program.name, controller: steamPlay)
        }
        if let openPrefix {
            Button(l10n.tr("shell.open_prefix", prefix.name), action: openPrefix)
        }
        Divider()
        Button(l10n.tr("shell.edit_program")) { editing = target }
            .disabled(prefix.isFEXMetadataPrefix && !model.canShowDriveC(prefix))
        if hasShortcut {
            Button(l10n.tr("detail.show_shortcut")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: program.shortcutPath!)])
            }
            Button(l10n.tr("detail.remove_shortcut")) { model.removeShortcut(for: program.id, in: prefix) }
        } else {
            Button(l10n.tr("detail.make_shortcut")) { model.createShortcut(for: program.id, in: prefix) }
        }
        if !prefix.isFEXMetadataPrefix || (!program.isCommand && !target.keyed) {
            Button(l10n.tr("shell.show_exe")) { model.showExecutable(target) }
                .disabled(!model.canShowDriveC(prefix))
        }
        Menu(l10n.tr("detail.diagnostics")) {
            // FEX dispatches before the Wine memory-trace setup. Here this would
            // just duplicate Play without producing the requested trace.
            if !prefix.isFEXMetadataPrefix {
                Button(l10n.tr("detail.play_memory_log")) { model.launch(program, in: prefix, memoryTrace: true) }
            }
            Button(l10n.tr("context.show_logs")) {
                let logs = model.service.paths.logs.appendingPathComponent(prefix.directory.lastPathComponent)
                try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
                NSWorkspace.shared.open(logs)
            }
            Button(l10n.tr("context.collect_logs")) { Task { await model.collectLogs(for: prefix) } }
            Button(l10n.tr("context.capture_hang_snapshot")) { Task { await model.captureHangSnapshot(for: prefix) } }
                .disabled(model.hangSnapshotBlocker(for: prefix) != nil)
        }
        Divider()
        Button(l10n.tr("detail.remove_from_finewine"), role: .destructive) { confirmingRemoval = true }
    }
}

/// A program's icon: its shortcut app's, else the one in its executable (looked up once, in
/// the background), else a placeholder.
struct ProgramArtwork: View {
    let prefix: Prefix
    let program: Program
    var size: CGFloat = 64
    // Read so the icon is looked up again when a shortcut app is made again.
    @ObservedObject private var model = AppModel.shared
    @State private var image: NSImage?

    @MainActor private static let cache = NSCache<NSString, NSImage>()

    private var key: String {
        "\(prefix.id)|\(model.restoreRevisions[prefix.id, default: 0])|\(prefix.metadata.runtimeID ?? "")|\(prefix.metadata.settings.macStyleIcons)|\(program.windowsPath)|\(program.iconPath ?? "")"
    }

    var body: some View {
        Group {
            if let path = program.shortcutPath, FileManager.default.fileExists(atPath: path) {
                ProgramIcon(shortcutPath: path, size: size)
            } else if let image {
                Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
            } else {
                ProgramIcon(shortcutPath: nil, size: size)
            }
        }
        .task(id: key) {
            if let cached = Self.cache.object(forKey: key as NSString) { image = cached; return }
            image = nil
            let program = program, prefix = prefix
            let data = await Task.detached(priority: .utility) { PrefixService.iconData(for: program, in: prefix) }.value
            guard !Task.isCancelled else { return }
            if let data, let loaded = NSImage(data: data) {
                Self.cache.setObject(loaded, forKey: key as NSString)
                image = loaded
            }
        }
    }
}

/// Guest programs have no local Wine drive. Only a confirmed, dedicated x64 prefix
/// may store artwork imported by the user; probe icons and commands stay read-only.
enum ProgramIconEditor {
    static func canImport(_ program: Program, in prefix: PrefixMetadata, runner: RunnerSettings) -> Bool {
        guard runner.usesFEX, FEXProgramDraft.supports(prefix), program.runnerKey == nil, !program.isCommand else { return false }
        var draft = FEXProgramDraft()
        draft.executable = program.windowsPath
        return !draft.suggestedName.isEmpty
    }

    static func edited(_ program: Program, original: Program) -> Program {
        var result = program
        if result.windowsPath != original.windowsPath, result.iconPath == original.iconPath { result.iconPath = nil }
        return result
    }
}

private struct ProgramEditor: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    let target: ProgramEditTarget
    private var prefix: Prefix { target.prefix }
    private var original: Program { target.original }
    @State var program: Program
    @State private var arguments: String
    @State private var commandLine: String
    @State private var icon: NSImage?
    @State private var importingIcon = false
    @State private var browsing = false
    @State private var saveError: String?
    private var presentation = RunnerPresentation()
    private var hello: RunnerHello? { presentation.hello(for: model.runtime(for: prefix)) }
    private var runner: RunnerSettings {
        presentation.settings(for: model.runtime(for: prefix), selectedID: prefix.metadata.runtimeID)
    }
    /// Whether "OpenGL through Direct3D 9" is offered for the executable, worked out from it.
    @State private var glDirectOffer: GLDirect.Offer?

    init(target: ProgramEditTarget) {
        self.target = target
        _program = State(initialValue: target.original)
        _arguments = State(initialValue: target.original.arguments.map(ProgramScanner.quotedArgument).joined(separator: " "))
        _commandLine = State(initialValue: target.editsCommandLine ? target.launchText : "")
    }

    // Parse only on input, never while rendering the editor. The raw line must
    // remain editable even if a closing quote or the target is still missing.
    private var executable: Binding<String> {
        guard target.editsCommandLine else { return $program.windowsPath }
        return Binding(get: { commandLine }, set: { text in
            commandLine = text
            let input = target.launchInput(program, text: text)
            program = input.program
            arguments = input.arguments
        })
    }

    /// Finder's panel, opened where the executable is now. The field stays editable for a
    /// path that cannot be picked.
    private func chooseExecutable() {
        if isFEXPrefix || model.isOnRunner(prefix) {
            guard !browsing, !target.keyed, isFEXPrefix || program.isCommand,
                  let current = model.currentProgramTarget(target) else { return }
            browsing = true
            Task {
                defer { browsing = false }
                guard let path = await OpenedFilePresenter.browseCommand(in: current, model: model, installedOnly: !program.isCommand),
                      model.currentProgramTarget(target) != nil else { return }
                let previous = program
                if isFEXPrefix { ProgramEditTarget.replaceExecutable(path, in: &program) }
                else { program.windowsPath = path }
                if target.editsCommandLine {
                    executable.wrappedValue = RunCommandTarget.pickedLine(path, replacing: previous, fex: true)
                }
            }
            return
        }
        let start = WindowsPath.folderToBrowse(from: program.windowsPath, inPrefix: prefix.directory)
        let shellTarget = program.isCommand
        let message = shellTarget ? l10n.tr("command.detail") : l10n.tr("dialog.choose_program_in_prefix")
        guard let url = Panels.chooseExecutable(in: start, message: message, shellTarget: shellTarget) else { return }
        program.windowsPath = WindowsPath.windowsPath(for: url, inPrefix: prefix.directory)
    }

    private var isFEXPrefix: Bool { prefix.isFEXMetadataPrefix }

    private var edited: Program {
        ProgramIconEditor.edited(program, original: original)
    }

    /// Do not derive a Mac directory from a guest path or an imported icon token.
    private func chooseFEXIcon() {
        guard !importingIcon, ProgramIconEditor.canImport(program, in: prefix.metadata, runner: runner) else { return }
        let panel = NSOpenPanel()
        panel.message = l10n.tr("editor.choose_icon_msg")
        panel.allowedContentTypes = DarwinFEXProgramIcon.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url, DarwinFEXProgramIcon.canImport(url) else { return }
        importingIcon = true
        let executable = program.windowsPath
        Task {
            defer { importingIcon = false }
            let token = await Task.detached(priority: .userInitiated) { [prefix] in
                try? DarwinFEXProgramIcon.importIcon(from: url, in: prefix)
            }.value
            guard executable == program.windowsPath, let current = model.currentProgramTarget(target),
                  ProgramIconEditor.canImport(program, in: current.metadata, runner: runner) else { return }
            guard let token, DarwinFEXProgramIcon.isToken(token) else {
                model.alert = AppAlert(title: l10n.tr("editor.no_icon_title"),
                                       message: l10n.tr("editor.no_icon_msg", url.lastPathComponent))
                return
            }
            program.iconPath = token
        }
    }

    private func chooseIcon() {
        if isFEXPrefix { chooseFEXIcon(); return }
        let start = WindowsPath.folderToBrowse(from: edited.iconPath ?? program.windowsPath, inPrefix: prefix.directory)
        guard let url = Panels.chooseIcon(in: start, message: l10n.tr("editor.choose_icon_msg")) else { return }
        guard ICNS.data(fromIconFile: url) != nil else {
            model.alert = AppAlert(title: l10n.tr("editor.no_icon_title"), message: l10n.tr("editor.no_icon_msg", url.lastPathComponent))
            return
        }
        program.iconPath = WindowsPath.windowsPath(for: url, inPrefix: prefix.directory)
    }

    private var iconRow: some View {
        HStack {
            Text(l10n.tr("editor.icon_label")).frame(width: 90, alignment: .leading)
            Group {
                if let icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "macwindow").font(.system(size: 20, weight: .medium)).foregroundStyle(Look.accent)
                }
            }
            .frame(width: 40, height: 40)
            if importingIcon {
                ProgressView().controlSize(.small)
            } else if !isFEXPrefix || edited.iconPath == nil {
                Text(edited.iconPath.map(WindowsPath.lastComponent) ?? l10n.tr("editor.icon_own"))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if !isFEXPrefix || ProgramIconEditor.canImport(program, in: prefix.metadata, runner: runner) {
                if edited.iconPath != nil {
                    Button(l10n.tr("editor.icon_reset")) { program.iconPath = nil }.fwButton()
                }
                Button(l10n.tr("editor.choose_executable")) { chooseIcon() }.fwButton()
            }
        }
        .disabled(importingIcon)
        .task(id: [edited.iconPath ?? "", edited.windowsPath]) {
            let program = edited, prefix = prefix
            let data = await Task.detached(priority: .userInitiated) { PrefixService.iconData(for: program, in: prefix) }.value
            guard !Task.isCancelled else { return }
            icon = data.flatMap(NSImage.init(data:))
        }
    }

    /// "OpenGL through Direct3D 9 (GLDirect)", for a 32-bit program with a runtime that has
    /// it; shown as well while it is on and no longer offered, so that it can be turned off.
    @ViewBuilder private var glDirectCard: some View {
        let offer = glDirectOffer ?? .runtimeLacksIt
        if offer.isOffered || program.openGLThroughDirect3D9 {
            Card(title: l10n.tr("editor.graphics_card"), symbol: "display") {
                Toggle(isOn: $program.openGLThroughDirect3D9) {
                    Text(l10n.tr("editor.gldirect_title"))
                    Text(l10n.tr("editor.gldirect_desc"))
                }
                .disabled(!offer.isOffered && !program.openGLThroughDirect3D9)
                switch offer {
                case .mayLoadOpenGL:
                    Label(l10n.tr("editor.gldirect_dynamic_note"), systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                case .runtimeLacksIt, .not32Bit:
                    Label(l10n.tr("editor.gldirect_unavailable"), systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                case .importsOpenGL:
                    EmptyView()
                }
            }
        }
    }

    /// This is a settings association, not a change of launch target or arguments.
    /// The same editor and installed-file picker serve Wine and Darwin FEX.
    private func chooseUnrealGame() {
        guard !browsing, let current = model.currentProgramTarget(target) else { return }
        let launcher = program.windowsPath
        browsing = true
        Task {
            defer { browsing = false }
            let path: String?
            if isFEXPrefix {
                path = await OpenedFilePresenter.browseCommand(in: current, model: model, installedOnly: true)
            } else {
                let folder = WindowsPath.folderToBrowse(from: launcher, inPrefix: current.directory)
                path = Panels.chooseExecutable(in: folder, message: l10n.tr("editor.unreal_hint"))
                    .map { WindowsPath.windowsPath(for: $0, inPrefix: current.directory) }
            }
            guard let path, launcher == program.windowsPath, model.currentProgramTarget(target) != nil else { return }
            guard UnrealEngineProject.acceptsGame(path, for: launcher) else {
                saveError = l10n.tr("editor.unreal_invalid")
                return
            }
            saveError = nil
            program.unrealGamePath = path
        }
    }

    private var unrealRow: some View {
        HStack {
            Text(l10n.tr("editor.unreal_game"))
            if let path = program.unrealGamePath {
                Text(verbatim: WindowsPath.lastComponent(path)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(path)
            }
            Spacer()
            if program.unrealGamePath != nil {
                Button(l10n.tr("app.remove")) { program.unrealGamePath = nil; saveError = nil }.fwButton()
            }
            if target.canLinkGame(hello: hello) {
                Button(l10n.tr("editor.choose_executable")) { chooseUnrealGame() }.fwButton()
            }
        }
        .help(l10n.tr("editor.unreal_hint"))
        .disabled(browsing || importingIcon)
    }

    private var validationProblem: String? {
        guard let current = model.currentProgramTarget(target) else {
            return l10n.tr(isFEXPrefix && model.isRunning(prefix) ? "runner.fex.busy" : "error.destination_unavailable")
        }
        do { _ = try target.validated(program, arguments: arguments, in: current, hello: hello, preview: true) }
        catch { return error.localizedDescription }
        return nil
    }

    var body: some View {
        let localCommand = target.editsCommandLine && program.windowsPath.hasPrefix("/")
        let isFEXPackage = localCommand && program.windowsPath.lowercased().hasSuffix(".msi")
        let problem = validationProblem
        VStack(alignment: .leading, spacing: 16) {
            Text(l10n.tr("editor.title")).font(.title2.weight(.semibold))
            Card(title: l10n.tr("editor.program_card"), symbol: "macwindow") {
                LabeledField(l10n.tr("editor.name_label"), text: $program.name)
                HStack {
                    LabeledField(program.isCommand ? l10n.tr("command.line") : l10n.tr("editor.executable_label"), text: executable)
                        .disabled(target.keyed || browsing)
                    if !target.keyed && (program.isCommand || isFEXPrefix || !model.isOnRunner(prefix)) {
                        Button(l10n.tr("editor.choose_executable")) { chooseExecutable() }.fwButton()
                            .disabled(browsing || importingIcon || (isFEXPrefix && !runner.usesFEX))
                    }
                }
                iconRow
                if !target.keyed && !program.isCommand && (program.unrealGamePath != nil ||
                    (target.canLinkGame(hello: hello) && WindowsPath.driveLetter(program.windowsPath) == "c")) {
                    unrealRow
                }
                if !target.keyed && !target.editsCommandLine {
                    LabeledField(l10n.tr("editor.args_label"), text: $arguments, prompt: l10n.tr("editor.args_prompt"))
                }
                if !target.keyed && !localCommand {
                    LabeledField(l10n.tr("editor.start_in_label"), text: $program.workingDirectory, prompt: l10n.tr("editor.start_in_prompt"))
                }
            }
            if runner.showsWineSettings { glDirectCard }
            if !target.keyed && !isFEXPackage && runner.showsProgramEnvironment(runnerKey: program.runnerKey) {
                Card(title: l10n.tr("editor.environment_card"), symbol: "terminal",
                     footnote: l10n.tr("editor.environment_footnote")) {
                    EnvironmentEditor(variables: $program.environment, refusesPrefixOnly: true, runner: runner)
                }
            }
            if let message = saveError ?? (isFEXPrefix && hello != nil ? problem : nil) {
                Label(message, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }.fwButton().keyboardShortcut(.cancelAction)
                Button(l10n.tr("app.save")) {
                    do {
                        try model.update(program, arguments: arguments, target: target, hello: hello)
                        dismiss()
                    } catch { saveError = l10n.tr("editor.err_save", error.localizedDescription) }
                }
                .fwProminentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(importingIcon || browsing || problem != nil)
            }
        }
        .padding(22)
        .frame(width: 540)
        .background { Backdrop() }
        .onChange(of: program) { saveError = nil }
        .onChange(of: arguments) { saveError = nil }
        .task(id: prefix.metadata.runtimeID) { await presentation.observe(prefix.metadata.runtimeID, in: model) }
        .task(id: program.windowsPath) {
            guard runner.showsWineSettings else { return }
            let windowsPath = program.windowsPath, prefix = prefix
            let runtime = try? model.service.runtime(for: prefix)
            glDirectOffer = await Task.detached(priority: .userInitiated) {
                GLDirect.offer(forExecutableAt: WindowsPath.macURL(for: windowsPath, inPrefix: prefix.directory), runtime: runtime)
            }.value
        }
    }
}

struct LabeledField: View {
    let label: String
    @Binding var text: String
    var prompt: String = ""

    init(_ label: String, text: Binding<String>, prompt: String = "") {
        self.label = label
        _text = text
        self.prompt = prompt
    }

    var body: some View {
        HStack {
            Text(label).frame(width: 90, alignment: .leading)
            TextField(prompt, text: $text).textFieldStyle(.roundedBorder)
        }
    }
}

/// Edits a list of name/value pairs.
struct EnvironmentEditor: View {
    @ObservedObject private var l10n = LanguageManager.shared
    @Binding var variables: [EnvironmentVariable]
    /// For one program's variables: names that are only set for the whole prefix
    /// (`EnvironmentVariable.isPrefixOnly`) are refused, with the reason under the list.
    var refusesPrefixOnly = false
    var runner: RunnerSettings = .standard
    private var fex: Bool { runner.usesFEX }
    @State private var newName = ""

    private func isRefused(_ name: String) -> Bool {
        !name.isEmpty && (!EnvironmentVariable.isValidName(name) || (refusesPrefixOnly && EnvironmentVariable.isPrefixOnly(name)))
    }

    /// The runtime's switches no setting covers, by group; one already in the list is left out.
    private var knownVariablesMenu: some View {
        let present = Set(variables.map { $0.name.uppercased() })
        return Menu {
            ForEach(KnownVariable.Group.allCases, id: \.self) { group in
                let entries = KnownVariable.all.filter {
                    $0.group == group && !present.contains($0.name)
                        && !(refusesPrefixOnly && EnvironmentVariable.isPrefixOnly($0.name))
                }
                if !entries.isEmpty {
                    Section(l10n.tr(group.titleKey)) {
                        ForEach(entries) { known in
                            Button {
                                variables.append(EnvironmentVariable(name: known.name, value: known.value))
                            } label: {
                                Text("\(known.name)=\(known.value)")
                                Text(l10n.tr(known.descriptionKey))
                            }
                        }
                    }
                }
            }
        } label: {
            Label(l10n.tr("editor.known_variables"), systemImage: "list.bullet.rectangle")
        }
        .menuStyle(.button).buttonStyle(.glass)
        .fixedSize()
        .controlSize(.small)
        .help(l10n.tr("editor.known_variables_help"))
    }

    private func addFEXVariable(_ name: String) {
        guard runner.supportsFEXVariable(name) else { return }
        let value = switch name {
        case "OPENSSL_ia32cap": "~0x20000000"
        case "WINEDEBUG": "-all"
        default: KnownVariable.named(name)?.value ?? ""
        }
        variables.append(EnvironmentVariable(name: name, value: value))
    }

    /// Known controls are suggestions. Ordinary Windows variables use the same name check as the runner.
    private var fexVariableControls: some View {
        let allowed = runner.supportsFEXVariable(newName)
        let duplicate = variables.contains { $0.name.caseInsensitiveCompare(newName) == .orderedSame }
        return HStack {
            TextField(l10n.tr("config.env_name_placeholder"), text: $newName)
                .textFieldStyle(.roundedBorder).font(.body.monospaced())
                .foregroundStyle(!newName.isEmpty && (!allowed || duplicate) ? Color.red : Color.primary)
            Button {
                addFEXVariable(newName)
                newName = ""
            } label: {
                Label(l10n.tr("editor.add_variable"), systemImage: "plus")
            }
            .fwButton().controlSize(.small).disabled(!allowed || duplicate)
            fexVariablesMenu
        }
    }

    private var fexVariablesMenu: some View {
        let available = runner.environmentSuggestions.filter { name in
            !variables.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }.sorted()
        return Menu {
            ForEach(available, id: \.self) { name in
                Button { addFEXVariable(name) } label: {
                    Text(name)
                    if let known = KnownVariable.named(name) { Text(l10n.tr(known.descriptionKey)) }
                }
            }
        } label: {
            Label(l10n.tr("editor.known_variables"), systemImage: "list.bullet.rectangle")
        }
        .menuStyle(.button).buttonStyle(.glass).controlSize(.small)
        .disabled(available.isEmpty)
    }

    @ViewBuilder private func row(_ binding: Binding<EnvironmentVariable>) -> some View {
        let variable = binding.wrappedValue
        HStack {
            if fex {
                Text(variable.name).font(.callout.monospaced()).textSelection(.enabled)
            } else {
                TextField(l10n.tr("config.env_name_placeholder"), text: binding.name)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .frame(width: 190)
                    .foregroundStyle(isRefused(variable.name) ? Color.red : Color.primary)
            }
            Text("=").foregroundStyle(.secondary)
            if runner.showsCompatibilityOptions && DarwinFEXLaunchPolicy.compatibilityOptionNames.contains(variable.name) {
                Picker(variable.name, selection: binding.value) {
                    if !["0", "1"].contains(variable.value) { Text(variable.value).tag(variable.value) }
                    Text("0").tag("0")
                    Text("1").tag("1")
                }
                .labelsHidden().fixedSize()
            } else if runner.showsChromiumDefaults && variable.name == DarwinFEXLaunchPolicy.chromiumFlags {
                Picker(variable.name, selection: binding.value) {
                    if !["", "none"].contains(variable.value) {
                        Image(systemName: "exclamationmark.triangle").tag(variable.value).disabled(true)
                    }
                    Text(l10n.tr("app.default")).tag("")
                    Text(verbatim: "none").tag("none")
                }
                .labelsHidden().fixedSize()
            } else if fex && variable.name == "WINE_CPU_TOPOLOGY" {
                Picker(l10n.tr("gamefix.title_processors"), selection: binding.value) {
                    ForEach(GameFixKind.processorLimits, id: \.self) { count in
                        Text("\(count)").tag(String(count))
                    }
                }
                .labelsHidden()
            } else {
                TextField(l10n.tr("config.env_value_placeholder"), text: binding.value)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
            }
            Button {
                variables.removeAll { $0.id == variable.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(l10n.tr("editor.remove_variable"))
        }
        if let known = KnownVariable.named(variable.name) {
            Text(l10n.tr(known.descriptionKey))
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 4)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach($variables) { $variable in
                if !fex || runner.showsFEXVariable(variable.name) {
                    row($variable)
                }
            }
            if refusesPrefixOnly && !fex {
                ForEach(EnvironmentVariable.perProgramProblems(variables), id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if fex {
                fexVariableControls
            } else {
                HStack {
                    Button {
                        variables.append(EnvironmentVariable(name: "", value: ""))
                    } label: {
                        Label(l10n.tr("editor.add_variable"), systemImage: "plus")
                    }
                    .fwButton()
                    .controlSize(.small)
                    knownVariablesMenu
                }
            }
        }
    }
}

// MARK: - Details

/// The groups of a prefix's details, listed beside them as in the Mac's System Settings.
enum DetailsCategory: String, CaseIterable, Identifiable {
    case general, storage, windows, snapshots
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return tr("shell.config_general")
        case .storage: return tr("storage.title")
        case .windows: return tr("details.reports_card")
        case .snapshots: return tr("snapshot.card")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "info.circle.fill"
        case .storage: return "internaldrive.fill"
        case .windows: return "macwindow"
        case .snapshots: return "clock.arrow.trianglehead.counterclockwise.rotate.90"
        }
    }

    var color: Color {
        switch self {
        case .general: return .gray
        case .storage: return .blue
        case .windows: return .indigo
        case .snapshots: return .orange
        }
    }
}

/// Details: the prefix's name, where it is kept, duplicating and deleting it (General), where
/// its space goes (Storage), what Windows reports in it, and its snapshots, a category at a time.
private struct DetailsTab: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    let search: String
    @State private var name: String
    @State private var confirmingDelete = false
    @State private var snapshot: PrefixRegistrySnapshot?
    @State private var snapshotUnavailable = false
    @State private var snapshotRevision = 0
    @State private var category: DetailsCategory = .general

    init(prefix: Prefix, search: String) {
        self.prefix = prefix
        self.search = search
        _name = State(initialValue: prefix.name)
    }

    /// The texts each category is found by.
    private func texts(_ category: DetailsCategory) -> [String] {
        switch category {
        case .general:
            let common = [l10n.tr("details.name_card"), prefix.name, l10n.tr("details.about_card"), l10n.tr("details.created")]
            if prefix.isFEXMetadataPrefix { return common + [l10n.tr("app.rename"), l10n.tr("context.show_drive_c")] }
            return common + [l10n.tr("drive.stored_on_label"), l10n.tr("details.location"), prefix.directory.path,
                             model.placeName(prefix.place), l10n.tr("move.menu"), l10n.tr("details.duplicate_delete_card"),
                             l10n.tr("details.duplicate_label"), l10n.tr("details.delete_label")]
        case .storage:
            return [l10n.tr("storage.title"), l10n.tr("storage.total"), l10n.tr("storage.largest_files"),
                    l10n.tr("storage.free"), l10n.tr("storage.contents"), l10n.tr("shell.files_size")]
        case .windows:
            return [l10n.tr("details.reports_card"), l10n.tr("details.win_version"), l10n.tr("details.build"), l10n.tr("details.dpi"),
                    l10n.tr("details.retina_mode"), l10n.tr("details.virtual_desktop"), l10n.tr("details.dll_overrides")]
        case .snapshots:
            return [l10n.tr("snapshot.card"), l10n.tr("snapshot.take_now"), l10n.tr("snapshot.restore"),
                    l10n.tr("snapshot.restore_new"), l10n.tr("snapshot.keep_current")]
        }
    }

    private var categories: [DetailsCategory] {
        let available = DetailsCategory.allCases.filter { $0 != .snapshots || prefix.supportsSnapshots }
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return available }
        return available.filter { c in
            c.title.localizedCaseInsensitiveContains(needle) || texts(c).contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    var body: some View {
        let categories = categories
        HStack(spacing: 0) {
            List(selection: Binding(get: { category }, set: { if let chosen = $0 { category = chosen } })) {
                ForEach(categories) { item in
                    Label {
                        Text(item.title)
                    } icon: {
                        SettingsIconTile(symbol: item.symbol, color: item.color)
                    }
                    .tag(item)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 210)
            Divider()
            ScrollView {
                Group {
                    if let first = categories.first {
                        content(categories.contains(category) ? category : first)
                    } else {
                        NoSearchResults(search: search)
                    }
                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .onChange(of: categories, initial: true) {
            if !categories.contains(category), let first = categories.first { category = first }
        }
        .confirmationDialog(l10n.tr("details.delete_confirm_title", prefix.name), isPresented: $confirmingDelete) {
            if !prefix.isFEXMetadataPrefix {
                Button(l10n.tr("context.delete_action"), role: .destructive) { Task { await model.delete(prefix) } }
            }
        } message: {
            Text(l10n.tr("details.delete_confirm_msg"))
        }
    }

    @ViewBuilder private func content(_ category: DetailsCategory) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(category.title).font(.title2.weight(.semibold))
            switch category {
            case .general: general
            case .storage:
                if prefix.isFEXMetadataPrefix && model.isRunning(prefix) {
                    Label(l10n.tr("runner.fex.busy"), systemImage: "clock")
                } else {
                    PrefixStorageView(prefix: prefix).id(model.currentSizeTarget(prefix.id))
                }
            case .windows:
                if prefix.isFEXMetadataPrefix && model.isRunning(prefix) {
                    Label(l10n.tr("runner.fex.busy"), systemImage: "clock")
                } else {
                    Group {
                        if let snapshot {
                            reports(snapshot)
                        } else if snapshotUnavailable {
                            Label(l10n.tr("runner.fex.no_registry"), systemImage: "info.circle")
                            Button(l10n.tr("runtime_dl.refresh")) { snapshotRevision += 1 }.fwButton()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .task(id: RegistryRequest(prefix: prefix, revision: snapshotRevision)) {
                        snapshot = nil
                        snapshotUnavailable = false
                        let result = await Task.detached(priority: .utility) {
                            prefix.isFEXMetadataPrefix ? DarwinFEXRegistrySnapshot.read(for: prefix)
                                : PrefixRegistrySnapshot.read(prefix: prefix.directory)
                        }.value
                        guard !Task.isCancelled else { return }
                        snapshot = result
                        snapshotUnavailable = result == nil
                    }
                }
            case .snapshots: SnapshotsCard(prefix: prefix)
            }
        }
        // Refresh open storage and registry views without losing the selected category.
        .id(model.restoreRevisions[prefix.id])
    }

    private struct RegistryRequest: Equatable {
        let prefix: Prefix
        let revision: Int
    }

    @ViewBuilder private var general: some View {
        Card(title: l10n.tr("details.name_card"), symbol: "textformat") {
            HStack {
                TextField(l10n.tr("details.name_card"), text: $name).textFieldStyle(.roundedBorder)
                Button(l10n.tr("app.rename")) { model.rename(prefix, to: name) }
                    .fwButton()
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == prefix.name)
            }
        }
        Card(title: l10n.tr("details.about_card"), symbol: "info.circle") {
            info(l10n.tr("details.created"), prefix.metadata.createdAt.formatted(date: .abbreviated, time: .shortened))
            info(l10n.tr("drive.stored_on_label"), model.placeName(prefix.place))
            info(l10n.tr("details.location"), prefix.directory.path)
            HStack {
                Button(l10n.tr("app.show_in_finder")) { NSWorkspace.shared.activateFileViewerSelecting([prefix.directory]) }
                    .fwButton()
                if prefix.isFEXMetadataPrefix {
                    Button(l10n.tr("context.show_drive_c")) { model.showDriveC(prefix) }
                        .fwButton().disabled(!model.canShowDriveC(prefix))
                }
                MoveMenu(prefix: prefix)
            }
        }
        Card(title: l10n.tr(prefix.isFEXMetadataPrefix ? "details.duplicate_label" : "details.duplicate_delete_card"),
             symbol: "square.on.square") {
            Row(label: l10n.tr("details.duplicate_label"), detail: l10n.tr("details.duplicate_detail")) {
                Button(l10n.tr("app.duplicate")) { Task { await model.duplicate(prefix) } }.fwButton()
                    .disabled(!model.canDuplicate(prefix))
            }
            if !prefix.isFEXMetadataPrefix {
                Divider()
                Row(label: l10n.tr("details.delete_label"), detail: l10n.tr("details.delete_detail")) {
                    Button(l10n.tr("app.delete"), role: .destructive) { confirmingDelete = true }.fwButton()
                }
            }
        }
    }

    private func reports(_ snapshot: PrefixRegistrySnapshot) -> some View {
        Card(title: l10n.tr("details.reports_card"), symbol: "doc.text.magnifyingglass",
             footnote: l10n.tr("details.reports_footnote")) {
            info(l10n.tr("details.win_version"), snapshot.windowsVersion.flatMap { WindowsVersion(rawValue: $0)?.displayName } ?? snapshot.windowsVersion ?? l10n.tr("details.wine_default"))
            info(l10n.tr("details.build"), snapshot.windowsBuild ?? "—")
            info(l10n.tr("details.dpi"), snapshot.dpi.map(String.init) ?? "—")
            // WSD's Retina scale comes from the launch plan, not HKCU\Software\Wine\Mac Driver.
            if !prefix.isFEXMetadataPrefix {
                info(l10n.tr("details.retina_mode"), snapshot.retinaMode.map { $0 ? l10n.tr("app.on") : l10n.tr("app.off") } ?? "—")
            }
            info(l10n.tr("details.virtual_desktop"), snapshot.virtualDesktop ?? l10n.tr("app.off"))
            info(l10n.tr("details.dll_overrides"), snapshot.dllOverrides.isEmpty ? l10n.tr("app.none")
                 : snapshot.dllOverrides.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value.isEmpty ? l10n.tr("details.disabled") : $0.value)" }.joined(separator: "\n"))
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
    }
}
