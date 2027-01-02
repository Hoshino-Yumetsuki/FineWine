import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FineWineCore

/// Picks a CrossOver bottle and makes a FineWine prefix from a copy of it.
struct ImportBottleSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var bottles: [CrossOverBottle] = []
    @State private var selected: String?
    @State private var name = ""
    @State private var placeChoice = ""
    @State private var places: [PlaceChoice] = []
    @State private var sizes: [String: Int64] = [:]
    /// The key the import runs under, while it runs (its progress is `model.busy[key]`).
    @State private var importing: UUID?

    private var bottle: CrossOverBottle? { bottles.first { $0.id == selected } }
    @State private var runtimeID: String?
    @State private var programs: [FEXBottleProgram] = []
    @State private var candidates: [FEXBottleProgram]?
    @State private var dataFolders: [FEXBottleDataFolder] = []
    @State private var inspecting = false
    private var presentation = RunnerPresentation()
    private var runtimes: [WineRuntime] {
        model.usableRuntimes.filter { !$0.isRunner || $0.id == RuntimeStore.fexRunnerID }
    }
    // Do not fall back to a full Wine import if a chosen runner disappears mid-sheet.
    private var runtime: WineRuntime? {
        guard let chosen = runtimes.first(where: { $0.id == runtimeID }) else { return nil }
        if useFEX && !presentation.settings(for: chosen, selectedID: runtimeID).showsRegistry { return nil }
        return chosen
    }
    private var useFEX: Bool { runtimeID == RuntimeStore.fexRunnerID }
    private var busy: Bool { importing != nil || inspecting }
    private var discoveryBottle: CrossOverBottle? {
        guard useFEX, let bottle, bottle.is64Bit, runtime?.isRunner == true else { return nil }
        return bottle
    }

    var body: some View {
        let donor = discoveryBottle
        VStack(alignment: .leading, spacing: 16) {
            Text(l10n.tr("bottle.sheet_title")).font(.title2.weight(.semibold))
            RuntimePicker(label: l10n.tr("sheet.runtime_label"), choices: runtimes, selection: $runtimeID)
                .disabled(busy)
                .onChange(of: runtimeID) {
                    clearSelection()
                    if !useFEX { measure(bottles) }
                }
            Text(l10n.tr(useFEX ? "bottle.fex_desc" : "bottle.sheet_desc"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Card(title: l10n.tr("bottle.card_title"), symbol: "shippingbox") {
                if bottles.isEmpty {
                    Label(l10n.tr("bottle.none_found"), systemImage: "info.circle").foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(bottles) { bottle in row(bottle) }
                    }
                }
                .frame(maxHeight: useFEX ? 110 : 180)
                Button(l10n.tr("bottle.choose_other")) { chooseOther() }
                    .fwButton().controlSize(.small)
                if useFEX {
                    Divider()
                    HStack {
                        Button(l10n.tr("bottle.fex_add_programs")) { chooseItems(data: false) }
                            .fwButton().disabled(bottle?.is64Bit != true)
                        Button(l10n.tr("bottle.fex_add_data")) { chooseItems(data: true) }
                            .fwButton().disabled(programs.isEmpty)
                        if inspecting || (donor != nil && candidates == nil) { ProgressView().controlSize(.small) }
                    }
                    .controlSize(.small)
                    review(offers: donor == nil ? [] : candidates ?? [])
                }
            }
            .disabled(busy)

            Card(title: l10n.tr("sheet.name_title"), symbol: "textformat") {
                TextField(l10n.tr("sheet.name_placeholder"), text: $name)
                    .textFieldStyle(.roundedBorder)
                Divider()
                Row(label: l10n.tr("drive.label")) {
                    if useFEX {
                        Text(l10n.tr("drive.this_mac"))
                    } else {
                        Picker(l10n.tr("drive.label"), selection: $placeChoice) {
                            ForEach(places) { Label($0.name, systemImage: $0.symbol).tag($0.id) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
            }
            .disabled(busy)

            HStack {
                if let importing {
                    ProgressView().controlSize(.small)
                    Text(model.busy[importing] ?? "").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(l10n.tr("app.cancel")) {
                    if let importing { model.cancelCopy(importing) } else { dismiss() }
                }
                .fwButton()
                .keyboardShortcut(.cancelAction)
                Button(l10n.tr("bottle.import")) { start() }
                    .fwProminentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(bottle?.is64Bit != true || runtime == nil || busy || (useFEX && programs.isEmpty)
                              || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 500)
        .background { Backdrop() }
        .interactiveDismissDisabled(importing != nil)
        .task(id: runtimeID) { await presentation.observe(runtimeID, in: model) }
        .task(id: donor) { await discoverPrograms(in: donor) }
        .onAppear {
            runtimeID = runtimes.first?.id
            places = model.placeChoices()
            placeChoice = model.choiceID(model.preferredPlace)
            if !places.contains(where: { $0.id == placeChoice }) { placeChoice = "" }
            bottles = CrossOverBottle.list()
            select(bottles.first { $0.is64Bit })
            measure(bottles)
        }
    }

    private func row(_ bottle: CrossOverBottle) -> some View {
        Button {
            select(bottle)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected == bottle.id ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected == bottle.id ? Look.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(bottle.name).lineLimit(1)
                    Text(bottle.is64Bit ? bottle.directory.deletingLastPathComponent().path : l10n.tr("bottle.note_32bit"))
                        .font(.caption).foregroundStyle(bottle.is64Bit ? Color.secondary : Color.orange)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !useFEX, let size = sizes[bottle.id] {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!bottle.is64Bit || importing != nil)
    }

    private func select(_ bottle: CrossOverBottle?) {
        guard let bottle else { return }
        // The name follows the bottle until the user has typed one of their own.
        if name.isEmpty || name == self.bottle?.name { name = bottle.name }
        if selected != bottle.id { clearSelection() }
        selected = bottle.id
    }

    private func chooseOther() {
        guard let folder = Panels.chooseFolder(message: l10n.tr("bottle.choose_msg")) else { return }
        if let bottle = CrossOverBottle.read(folder) {
            if !bottles.contains(where: { $0.id == bottle.id }) { bottles.append(bottle) }
            select(bottle)
            measure([bottle])
        } else {
            // a folder of bottles works too
            let found = CrossOverBottle.list(in: [folder]).filter { new in !bottles.contains { $0.id == new.id } }
            guard !found.isEmpty else {
                model.alert = AppAlert(title: l10n.tr("bottle.err_title"), message: l10n.tr("bottle.not_a_bottle", folder.lastPathComponent))
                return
            }
            bottles += found
            select(found.first { $0.is64Bit })
            measure(found)
        }
    }

    private func measure(_ bottles: [CrossOverBottle]) {
        guard !useFEX else { return }
        for bottle in bottles where sizes[bottle.id] == nil {
            Task.detached(priority: .utility) {
                let bytes = FolderCopy.measure(bottle.driveC).allocated
                await MainActor.run { sizes[bottle.id] = bytes }
            }
        }
    }

    private func clearSelection() {
        programs.removeAll()
        dataFolders.removeAll()
        candidates = nil
    }

    private func discoverPrograms(in donor: CrossOverBottle?) async {
        guard !Task.isCancelled, let bottle = donor else { return }
        candidates = nil
        let scan = Task.detached(priority: .utility) { DarwinFEXPrograms.scan(in: bottle) }
        let found = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
        guard !Task.isCancelled, discoveryBottle == bottle else { return }
        // Never replace a manual choice (including its verified identity) with a scan result.
        candidates = found
    }

    private func removeProgram(_ program: FEXBottleProgram) {
        programs.removeAll { $0 == program }
        if programs.isEmpty { dataFolders.removeAll() }
    }

    @ViewBuilder private func review(offers: [FEXBottleProgram]) -> some View {
        let manual = programs.filter { !offers.contains($0) }
        if !programs.isEmpty || !offers.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(manual, id: \.windowsPath) { program in
                        selectionRow(program.executable.lastPathComponent, folder: program.folder) { removeProgram(program) }
                    }
                    ForEach(dataFolders, id: \.folder) { data in
                        selectionRow(l10n.tr("bottle.fex_data"), folder: data.folder) {
                            dataFolders.removeAll { $0 == data }
                        }
                    }
                    ForEach(offers, id: \.windowsPath) { app in
                        if !manual.contains(where: { $0.hasSameDestination(as: app) }) { candidateRow(app) }
                    }
                }
            }
            .frame(maxHeight: 125)
        }
    }

    private func candidateRow(_ app: FEXBottleProgram) -> some View {
        let full = programs.count + dataFolders.count >= FEXBottleProgram.selectionLimit
        return Toggle(isOn: Binding(get: { programs.contains(app) }, set: { selected in
            if !selected { removeProgram(app); return }
            guard discoveryBottle == app.bottle, !busy, !programs.contains(where: { $0.hasSameDestination(as: app) }),
                  programs.count + dataFolders.count < FEXBottleProgram.selectionLimit else { return }
            programs.append(app)
        })) {
            selectionLabel(app.windowsPath, folder: app.folder)
        }
        .toggleStyle(.checkbox)
        .disabled(full && !programs.contains(app))
    }

    private func selectionLabel(_ title: String, folder: URL) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(l10n.tr("bottle.fex_folder") + ": " + folder.path)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func selectionRow(_ title: String, folder: URL, remove: @escaping () -> Void) -> some View {
        HStack {
            selectionLabel(title, folder: folder)
            Spacer()
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.plain).accessibilityLabel(l10n.tr("app.remove"))
        }
    }

    private func chooseItems(data: Bool) {
        guard !busy, let bottle, bottle.is64Bit, useFEX else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = bottle.driveC
        panel.message = l10n.tr(data ? "bottle.fex_data_msg" : "bottle.fex_desc")
        if !data { panel.allowedContentTypes = [UTType(filenameExtension: "exe")].compactMap { $0 } }
        panel.canChooseFiles = !data
        panel.canChooseDirectories = data
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        let files = panel.urls, previous = programs, previousData = dataFolders
        inspecting = true
        Task {
            defer { inspecting = false }
            let checked = await Task.detached(priority: .userInitiated) { () -> ([FEXBottleProgram], [FEXBottleDataFolder])? in
                var apps = previous, folders = previousData
                for file in files {
                    if data {
                        guard let folder = FEXBottleDataFolder(bottle: bottle, folder: file) else { return nil }
                        if !folders.contains(where: { $0.folder == file }) { folders.append(folder) }
                    } else {
                        guard let program = FEXBottleProgram(bottle: bottle, executable: file) else { return nil }
                        if !apps.contains(where: { $0.hasSameDestination(as: program) }) { apps.append(program) }
                    }
                    if apps.count + folders.count > FEXBottleProgram.selectionLimit { return nil }
                }
                return (apps, folders)
            }.value
            guard useFEX, self.bottle == bottle else { return }
            guard let checked else {
                model.alert = AppAlert(title: l10n.tr("bottle.err_title"),
                                       message: l10n.tr(data ? "bottle.fex_data_msg" : "bottle.fex_invalid"))
                return
            }
            (programs, dataFolders) = checked
        }
    }

    private func start() {
        guard !busy, let bottle, bottle.is64Bit, let runtime else { return }
        let key = UUID(), title = name
        let work: @MainActor () async -> Bool
        if useFEX {
            let apps = programs, folders = dataFolders
            guard !apps.isEmpty, apps.allSatisfy({ $0.bottle == bottle }),
                  folders.allSatisfy({ $0.bottle == bottle }), runtime.isRunner else { return }
            work = {
                let made = await model.copyWork(on: key, title: title, tr("bottle.stage_measuring"),
                                                failure: tr("bottle.err_title")) { service, progress, stage in
                    try service.importFEXBottlePrograms(apps, dataFolders: folders, name: title, runtime: runtime,
                                                        progress: progress, stage: stage)
                }
                model.reload()
                if let made { model.selection = made.id }
                return made != nil
            }
        } else {
            guard !runtime.isRunner, let place = model.resolve(placeChoice) else { return }
            work = { await model.importBottle(bottle, name: title, runtime: runtime, place: place, key: key) }
        }
        importing = key
        Task {
            let done = await work()
            importing = nil
            if done { dismiss() }
        }
    }
}
