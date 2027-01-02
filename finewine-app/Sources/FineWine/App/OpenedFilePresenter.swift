import AppKit
import FineWineCore
import UniformTypeIdentifiers

/// Finder and the prefix menus share the same host-file checks. Never query a runner
/// from a SwiftUI body, an open-panel delegate callback, or the main actor.
@MainActor enum OpenedFilePresenter {
    static func choose(_ route: OpenedFileRoute, for url: URL, newPrefixName: String?,
                       runtimes: [WineRuntime], in model: AppModel) -> OpenedFileDestination? {
        func current(_ destination: OpenedFileDestination) -> OpenedFileDestination? {
            switch destination {
            case .new(let runtime, _):
                return model.runtimes.contains(runtime) ? destination : nil
            case .existing(let prefix):
                guard let current = currentPrefix(prefix, in: model),
                      model.runtime(for: current) == runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID) else { return nil }
                return .existing(current)
            }
        }
        let eligible: OpenedFileRoute
        switch route {
        case .unsupported, .unavailable:
            report(url.lastPathComponent, unsupported: route == .unsupported, in: model)
            return nil
        case .run: eligible = route
        case .choose(let choices):
            let available = choices.compactMap(current)
            guard !available.isEmpty else { report(url.lastPathComponent, in: model); return nil }
            eligible = .choose(available)
        }
        guard let destination = eligible.destination(asking: { choices in
            ask(choices, for: url, name: newPrefixName, in: model)
        }) else { return nil }
        // A reload (or the modal event loop) may have changed the selected target.
        if let checked = current(destination) { return checked }
        report(url.lastPathComponent, in: model)
        return nil
    }

    static func currentPrefix(_ prefix: Prefix, in model: AppModel) -> Prefix? {
        guard let current = model.prefix(prefix.id), model.canOpenFile(in: current),
              sameTarget(prefix, current) else { return nil }
        return current
    }

    nonisolated static func sameTarget(_ original: Prefix, _ current: Prefix) -> Bool {
        original.id == current.id && original.directory == current.directory &&
            original.metadata.runtimeID == current.metadata.runtimeID &&
            original.metadata.runnerTarget == current.metadata.runnerTarget
    }

    private static func ask(_ destinations: [OpenedFileDestination], for file: URL, name: String?,
                            in model: AppModel) -> Int? {
        let alert = NSAlert()
        alert.messageText = tr("dialog.run_with_finewine_title", file.lastPathComponent)
        alert.informativeText = tr("dialog.run_with_finewine_msg")
        alert.addButton(withTitle: tr("dialog.run_btn"))
        alert.addButton(withTitle: tr("app.cancel"))
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 400, height: 26), pullsDown: false)
        var hasNew = false
        for (index, destination) in destinations.enumerated() {
            let title: String
            switch destination {
            case .new(let runtime, _):
                guard let name else { return nil }
                hasNew = true
                title = tr("dialog.new_prefix_popup", name) + " — " + runtime.name
            case .existing(let prefix):
                if hasNew { popup.menu?.addItem(.separator()); hasNew = false }
                title = prefix.name + (model.runtime(for: prefix).map { " — " + $0.name } ?? "")
            }
            // Duplicate display names are legal; neither titles nor separator indexes identify a choice.
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.tag = index
            popup.menu?.addItem(item)
        }
        popup.selectItem(at: 0)
        alert.accessoryView = popup
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn, let item = popup.selectedItem,
              !item.isSeparatorItem else { return nil }
        return item.tag
    }

    enum LaunchChoice: Equatable, Sendable {
        case external
        case installed(Program)
    }

    nonisolated static func launchChoice(for url: URL, in prefix: Prefix, runtimes: [WineRuntime]) -> LaunchChoice? {
        guard DarwinFEXDrive.isInState(url) else { return .external }
        guard let path = DarwinFEXDrive.windowsPath(for: url, in: prefix),
              case .fex = OpenedFileSupport.resolve(for: prefix, runtimes: runtimes) else { return nil }
        return .installed(Program(name: url.deletingPathExtension().lastPathComponent, windowsPath: path,
                                  workingDirectory: WindowsPath.directory(path)))
    }

    /// Right-click, the File menu, the empty Programs page and Add New all run the
    /// chosen file in the specified prefix, never in an automatically created fallback.
    static func runFile(in prefix: Prefix, model: AppModel, selectPrefix: Bool = false) {
        Task {
            guard let file = await browse(in: prefix, model: model),
                  let current = currentPrefix(prefix, in: model) else { return }
            if selectPrefix { model.selection = current.id }
            await model.runOpenedFile(file, in: current)
        }
    }

    /// A command may specify a local installer. An installed program may only
    /// store the guest path of a verified executable on its own C: drive.
    static func browseCommand(in prefix: Prefix, model: AppModel, installedOnly: Bool = false,
                              missingDrive: ((Prefix) -> Void)? = nil) async -> String? {
        let revision = model.restoreRevisions[prefix.id, default: 0], runtimes = model.runtimes
        let documents = !installedOnly && prefix.isFEXMetadataPrefix
        guard let file = await browse(in: prefix, model: model, installedOnly: installedOnly,
                                      commandDocuments: documents, missingDrive: missingDrive) else { return nil }
        let path = await Task.detached(priority: .userInitiated) {
            if documents && DarwinFEXDocument.extensions.contains(file.pathExtension.lowercased()) {
                let runtime = runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID)
                return DarwinFEXDocument.commandPath(for: file, in: prefix, hello: runtime?.runnerHello)
            }
            let choice = launchChoice(for: file, in: prefix, runtimes: runtimes)
            return editorPath(for: file, choice: choice, installedOnly: installedOnly)
        }.value
        guard !Task.isCancelled, model.restoreRevisions[prefix.id, default: 0] == revision,
              let current = currentPrefix(prefix, in: model),
              !prefix.isFEXMetadataPrefix || current.metadata.settings.keepsFEXDownloadsPrivate == prefix.metadata.settings.keepsFEXDownloadsPrivate,
              model.runtime(for: current) == runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID),
              let path else {
            report(file.lastPathComponent, unsupported: true, in: model)
            return nil
        }
        return path
    }

    nonisolated static func editorPath(for file: URL, choice: LaunchChoice?, installedOnly: Bool) -> String? {
        switch choice {
        case .installed(let program): return program.windowsPath
        case .external where !installedOnly: return file.path
        default: return nil
        }
    }

    private static func browse(in prefix: Prefix, model: AppModel, installedOnly: Bool = false,
                               commandDocuments: Bool = false, missingDrive: ((Prefix) -> Void)? = nil) async -> URL? {
        let runtimes = model.runtimes
        let (support, drive, documents) = await Task.detached(priority: .userInitiated) {
            let support = OpenedFileSupport.resolve(for: prefix, runtimes: runtimes)
            let drive = support != nil && prefix.isFEXMetadataPrefix ? DarwinFEXDrive.url(for: prefix) : nil
            let documents = commandDocuments && drive != nil && DarwinFEXDocument.supported(
                by: runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID)?.runnerHello)
            return (support, drive, documents)
        }.value
        guard !Task.isCancelled else { return nil }
        guard let support, let current = currentPrefix(prefix, in: model),
              model.runtime(for: current) == runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID) else {
            report(prefix.name, in: model)
            return nil
        }
        // Before first launch Add can still offer diagnostics and manual
        // paths. Editing stays in the editor rather than opening another sheet.
        if installedOnly && drive == nil {
            if let missingDrive { missingDrive(current) }
            else { model.show(FineWineError(tr("error.destination_unavailable")), title: tr("context.show_drive_c")) }
            return nil
        }
        let panel = NSOpenPanel()
        panel.message = installedOnly ? tr("dialog.choose_program_in_prefix") : tr("dialog.choose_executable", prefix.name)
        if case let .fex(msi) = support { panel.message += msi && !installedOnly ? " · AMD64 .exe / .msi" : " · AMD64 .exe" }
        var types = installedOnly ? ["exe"] : support.fileExtensions
        if documents {
            panel.message += "\n" + tr("command.fex_documents")
            types += DarwinFEXDocument.extensions
        }
        panel.allowedContentTypes = types.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        if installedOnly || documents { panel.directoryURL = drive }
        let filter = OpenedFilePanelFilter(support, drive: drive, installedOnly: installedOnly, documents: documents)
        panel.delegate = filter
        defer { panel.delegate = nil }
        guard withExtendedLifetime(filter, { panel.runModal() }) == .OK, let file = panel.url else { return nil }
        guard filter.accepts(file), currentPrefix(prefix, in: model) != nil,
              model.runtime(for: prefix) == runtimes.runtime(forPrefixRuntimeID: prefix.metadata.runtimeID) else {
            report(file.lastPathComponent, unsupported: true, in: model)
            return nil
        }
        return file
    }

    static func report(_ name: String, unsupported: Bool = false, in model: AppModel) {
        model.alert = unsupported
            ? AppAlert(title: tr("dialog.cant_open_title", name), message: tr("dialog.cant_open_msg"))
            : AppAlert(title: tr("dialog.no_runtime_title"), message: tr("dialog.no_runtime_msg", name))
        model.openMainWindow()
    }
}

@MainActor private final class OpenedFilePanelFilter: NSObject, NSOpenSavePanelDelegate {
    let support: OpenedFileSupport
    let drive: URL?
    let installedOnly: Bool

    let documents: Bool

    init(_ support: OpenedFileSupport, drive: URL?, installedOnly: Bool, documents: Bool) {
        self.documents = documents
        self.support = support
        self.drive = drive
        self.installedOnly = installedOnly
    }

    func accepts(_ url: URL) -> Bool {
        // This is a row filter, not authorization. launchChoice does the descriptor
        // and ownership checks again after the modal event loop has returned.
        if let drive, url.path.hasPrefix(drive.path + "/") {
            let ext = url.pathExtension.lowercased()
            return ext == "exe" || (documents && DarwinFEXDocument.extensions.contains(ext))
        }
        return !installedOnly && support.accepts(url)
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return true }
        return accepts(url)
    }
}
