import AppKit
import SwiftUI
import FineWineCore

struct WinetricksSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix

    @State private var catalog: WinetricksCatalog?
    @State private var attempt = 0
    @State private var category = WinetricksCatalog.Category.dlls
    @State private var search = ""
    @State private var sort = WinetricksCatalog.Sort.name
    @State private var ascending = true
    @State private var checked: Set<String> = []
    @State private var highlighted: Set<String> = []
    @State private var installing = false
    @State private var log: URL?
    @State private var error: String?
    @State private var finished = false
    @State private var closed = false
    @State private var revision: Int?
    @State private var showingCurrent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Winetricks").font(.headline)
                if let catalog, catalog.offlineSettings {
                    Spacer()
                    if catalog.currentSettings != nil {
                        Toggle(isOn: $showingCurrent) {
                            Label(l10n.tr("details.reports_card"), systemImage: "checkmark.circle.fill")
                        }
                        .toggleStyle(.button).help(l10n.tr("details.reports_footnote"))
                        .disabled(installing)
                    } else {
                        Text(l10n.tr("runner.fex.no_registry")).font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        self.catalog = nil
                        finished = false
                        attempt += 1
                    } label: {
                        Label(l10n.tr("runtime_dl.refresh"), systemImage: "arrow.clockwise")
                    }
                    .disabled(installing || model.isRunning(prefix))
                }
            }
            if let catalog {
                controls.disabled(installing)
                table(catalog).disabled(installing)
                if let log {
                    Text(l10n.tr("runtime_regen.console_output")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    WinetricksOutput(running: installing) { model.service.winetricksLogReader(log, in: prefix) }
                        .id(log).frame(height: 150).border(.separator)
                }
                footer(catalog).padding(.top, 10)
            } else {
                VStack(spacing: 12) {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                        Button(l10n.tr("update.try_again")) { attempt += 1 }.fwButton().keyboardShortcut(.defaultAction)
                    } else {
                        ProgressView(l10n.tr("winetricks.loading"))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                closeButton.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(20)
        .frame(minWidth: 760, idealWidth: 760, minHeight: 520, idealHeight: 600)
        .task(id: attempt) {
            error = nil
            if revision == nil { revision = model.restoreRevisions[prefix.id, default: 0] }
            do {
                let loaded = try await model.service.winetricksCatalog(in: prefix)
                if loaded.offlineSettings {
                    category = .settings
                    updateReport(loaded)
                }
                catalog = loaded
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear { closed = true }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if catalog?.offlineSettings == true {
                Text(l10n.tr("winetricks.fex_detail")).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker(l10n.tr("editor.view_label"), selection: $category) {
                    Text("DLL").tag(WinetricksCatalog.Category.dlls)
                    Text(l10n.tr("winetricks.fonts")).tag(WinetricksCatalog.Category.fonts)
                    Text(l10n.tr("menu.settings")).tag(WinetricksCatalog.Category.settings)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            Spacer(minLength: 0)
            Menu {
                if catalog?.offlineSettings != true {
                    Picker(sortTitle, selection: $sort) {
                        Text(l10n.tr("winetricks.sort_name")).tag(WinetricksCatalog.Sort.name)
                        Text(l10n.tr("winetricks.sort_publisher")).tag(WinetricksCatalog.Sort.publisher)
                        Text(l10n.tr("winetricks.sort_year")).tag(WinetricksCatalog.Sort.year)
                    }.pickerStyle(.inline)
                    Divider()
                }
                Picker(l10n.tr("config.order_label"), selection: $ascending) {
                    Text(l10n.tr("winetricks.ascending")).tag(true)
                    Text(l10n.tr("winetricks.descending")).tag(false)
                }.pickerStyle(.inline)
            } label: {
                Label(sortTitle, systemImage: ascending ? "arrow.up" : "arrow.down").labelStyle(.titleAndIcon)
            }.fixedSize()
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(l10n.tr("shell.search"), text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel(l10n.tr("shell.search_clear"))
                }
            }
            .padding(.horizontal, 8).frame(width: 200, height: 26)
            .background(.background, in: Capsule()).overlay(Capsule().stroke(.separator))
        }
    }

    private var sortTitle: String {
        switch sort {
        case .name: return l10n.tr("winetricks.sort_name")
        case .publisher: return l10n.tr("winetricks.sort_publisher")
        case .year: return l10n.tr("winetricks.sort_year")
        }
    }

    private func table(_ catalog: WinetricksCatalog) -> some View {
        let rows = catalog.rows(in: category, search: search, sort: sort, ascending: ascending).filter {
            !showingCurrent || catalog.currentSettings?.contains($0.id) == true
        }
        let direct3D = rows.filter(\.wineD3D)
        return List(selection: $highlighted) {
            if category == .settings {
                let general = rows.filter { !$0.wineD3D }
                if !general.isEmpty {
                    Section(l10n.tr("winetricks.general")) { entries(general, in: catalog) }
                }
                if !direct3D.isEmpty {
                    Section("WineD3D") { entries(direct3D, in: catalog) }
                }
            } else {
                entries(rows, in: catalog)
            }
        }
        .listStyle(.bordered).alternatingRowBackgrounds()
        .overlay { if rows.isEmpty { NoSearchResults(search: search) } }
        .id(category)
        .onKeyPress(.space) {
            let targets = rows.filter { highlighted.contains($0.id) && catalog.canCheck($0) }
            guard !targets.isEmpty, !installing else { return .ignored }
            let ids = targets.map(\.id)
            if checked.isSuperset(of: ids) { checked.subtract(ids) }
            else { checked = catalog.checking(targets, in: checked) }
            return .handled
        }
    }

    private func entries(_ rows: [WinetricksCatalog.Verb], in catalog: WinetricksCatalog) -> some View {
        ForEach(rows) { verb in
            HStack(alignment: .top, spacing: 12) {
                Toggle(isOn: Binding(get: { checked.contains(verb.id) }, set: { on in
                    if !on { checked.remove(verb.id) }
                    else { checked = catalog.checking([verb], in: checked) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: verb.id).fontWeight(.semibold)
                            if catalog.currentSettings?.contains(verb.id) == true {
                                Label("HKCU", systemImage: "checkmark.circle.fill")
                                    .font(.callout).foregroundStyle(.green).help(l10n.tr("details.reports_footnote"))
                            } else if catalog.installed.contains(verb.id) {
                                Label(l10n.tr("runtime_dl.installed"), systemImage: "checkmark.circle.fill")
                                    .font(.callout).foregroundStyle(.green)
                            } else if verb.manualDownload {
                                Text(l10n.tr("winetricks.manual")).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Text(verbatim: verb.title).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.checkbox).disabled(!catalog.canCheck(verb))
                VStack(alignment: .trailing, spacing: 2) {
                    if !verb.publisher.isEmpty { Text(verbatim: verb.publisher) }
                    if !verb.year.isEmpty { Text(verbatim: verb.year).monospacedDigit() }
                }
                .font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
            .padding(.vertical, 4)
        }
    }

    private func updateReport(_ catalog: WinetricksCatalog) {
        if catalog.currentSettings == nil { showingCurrent = false }
        checked.formIntersection(catalog.verbs.filter(catalog.canCheck).map(\.id))
    }

    private var closeButton: some View {
        Button(l10n.tr(installing ? "app.close" : finished ? "app.done" : "app.cancel")) { dismiss() }
            .fwButton().keyboardShortcut(.cancelAction)
            .help(installing ? l10n.tr("winetricks.background") : "")
    }

    private func footer(_ catalog: WinetricksCatalog) -> some View {
        let conflict = catalog.conflict(for: checked)
        let running = model.isRunning(prefix)
        return HStack(spacing: 8) {
            if installing {
                ProgressView().controlSize(.small)
                Text(l10n.tr(catalog.offlineSettings ? "splash.applying_settings" : "splash.installing")).foregroundStyle(.secondary)
            } else if let message = conflict ?? error ?? (running ? l10n.tr("winetricks.running") : nil) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).lineLimit(2).help(message).textSelection(.enabled)
            } else if !checked.isEmpty {
                let names = checked.sorted().joined(separator: ", ")
                Text(l10n.tr("winetricks.selected", checked.count, names))
                    .lineLimit(1).foregroundStyle(.secondary).help(names)
            } else if finished {
                Label(l10n.tr(catalog.offlineSettings ? "config.settings_applied" : "winetricks.success"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if let log, FileManager.default.fileExists(atPath: log.path) {
                Button(l10n.tr("winetricks.log")) {
                    guard let handle = model.service.winetricksLogReader(log, in: prefix) else {
                        error = l10n.tr("winetricks.unavailable")
                        return
                    }
                    try? handle.close()
                    NSWorkspace.shared.open(log)
                }.buttonStyle(.link).fixedSize()
            }
            Spacer(minLength: 4)
            closeButton
            Button(l10n.tr(catalog.offlineSettings ? "app.apply" : "winetricks.install")) { install(catalog) }
                .fwProminentButton().keyboardShortcut(.defaultAction)
                .disabled(checked.isEmpty || conflict != nil || installing || running || model.busy[prefix.id] != nil)
        }
        .onChange(of: checked) { error = nil }
    }

    private func install(_ catalog: WinetricksCatalog) {
        guard !installing else { return }
        guard !catalog.offlineSettings || revision == model.restoreRevisions[prefix.id, default: 0] else {
            error = l10n.tr("winetricks.unavailable")
            return
        }
        let file = model.service.logFile(for: prefix, name: "Winetricks \(UUID().uuidString.prefix(8))")
        log = file
        finished = false
        installing = true
        error = nil
        Task {
            do {
                try await model.installWinetricks(checked, in: prefix, log: file)
                checked.removeAll()
                finished = true
            } catch {
                self.error = error.localizedDescription
            }
            if closed {
                model.alert = AppAlert(title: "Winetricks — \(prefix.name)", message: error ?? l10n.tr(catalog.offlineSettings ? "config.settings_applied" : "winetricks.success"))
            } else {
                let updated = await catalog.refreshed(in: prefix)
                if updated.offlineSettings { updateReport(updated) }
                self.catalog = updated
            }
            installing = false
        }
    }
}

private struct WinetricksOutput: NSViewRepresentable {
    let running: Bool
    let openLog: () -> FileHandle?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.textContainerInset = NSSize(width: 5, height: 5)
            context.coordinator.follow(openLog, in: view)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.running = running
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.task?.cancel()
    }

    @MainActor final class Coordinator {
        var running = true
        var task: Task<Void, Never>?

        func follow(_ openLog: @escaping () -> FileHandle?, in view: NSTextView) {
            task = Task {
                var handle: FileHandle?
                defer { try? handle?.close() }
                var pending = Data()
                while !Task.isCancelled {
                    // The sheet appears before the runner creates the file. After exit, drain
                    // everything written since the last refresh before stopping the reader.
                    if handle == nil { handle = openLog() }
                    let chunk = try? handle?.read(upToCount: 64 * 1024)
                    if let chunk { pending.append(chunk) }
                    let done = !running && chunk == nil
                    // Hold an incomplete line between reads, including a split UTF-8 character.
                    if let end = done ? pending.endIndex : pending.lastIndex(where: { $0 == 10 || $0 == 13 }).map({ $0 + 1 }), end > pending.startIndex {
                        append(String(decoding: pending[..<end], as: UTF8.self), to: view)
                        pending.removeSubrange(..<end)
                    }
                    if done { break }
                    if chunk != nil { await Task.yield() }
                    else { try? await Task.sleep(for: .milliseconds(200)) }
                }
            }
        }

        private func append(_ text: String, to view: NSTextView) {
            guard let storage = view.textStorage else { return }
            let follow = view.visibleRect.maxY >= view.bounds.maxY - 2
            storage.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                .foregroundColor: NSColor.textColor
            ]))
            // Bound the on-screen buffer. Show Log always opens the entire file.
            if storage.length > 600_000 {
                let range = (storage.string as NSString).lineRange(for: NSRange(location: 0, length: storage.length - 500_000))
                storage.deleteCharacters(in: range)
            }
            if follow { view.scrollRangeToVisible(NSRange(location: storage.length, length: 0)) }
        }
    }
}
