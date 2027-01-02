import SwiftUI
import AppKit
import FineWineCore

/// Sheet allowing the user to move an existing runtime to a different disk or custom folder.
struct MoveRuntimeSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    let runtime: WineRuntime

    @State private var placeChoiceID = ""
    @State private var customFolderURL: URL?
    @State private var progress: CopyProgress?
    @State private var cancelling = false
    @State private var fexChoices: [PlaceChoice] = []
    @State private var errorMessage: String?

    private var isFEX: Bool { runtime.id == RuntimeStore.fexRunnerID }
    private var isMoving: Bool { progress != nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 18) {
                if let error = errorMessage {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        Text(error).font(.caption).foregroundStyle(.red)
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                Card(title: l10n.tr("runtime_move.source_card"), symbol: "cpu") {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(runtime.name).fontWeight(.medium)
                            Text(runtime.root.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                    }
                }

                Card(title: l10n.tr("runtime_move.target_card"), symbol: "externaldrive",
                     footnote: l10n.tr(isFEX ? "runtime_move.fex_detail" : "runtime_move.target_footnote")) {
                    Row(label: l10n.tr("runtime_move.destination_label")) {
                        Picker(l10n.tr("runtime_move.destination_label"), selection: $placeChoiceID) {
                            ForEach(isFEX ? fexChoices : model.placeChoices()) { choice in
                                Label(choice.id.isEmpty ? choice.name : choiceText(choice), systemImage: choice.symbol).tag(choice.id)
                            }
                            if !isFEX {
                                Label(l10n.tr("runtime_regen.custom_folder"), systemImage: "folder").tag("custom")
                            }
                        }
                        .labelsHidden().fixedSize()
                    }

                    if !isFEX && placeChoiceID == "custom" {
                        Divider()
                        Row(label: l10n.tr("runtime_regen.custom_path_label"), detail: customFolderURL?.path ?? l10n.tr("app.none")) {
                            Button(l10n.tr("runtime_regen.choose_folder")) {
                                if let folder = Panels.chooseFolder(message: l10n.tr("runtime_regen.choose_custom_dest")) {
                                    customFolderURL = folder
                                }
                            }
                            .fwButton()
                        }
                    }
                }
                .disabled(isMoving)

                if isMoving {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(l10n.tr("runtime_move.moving_msg"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(20)

            Spacer()
            Divider()
            footer
        }
        .frame(width: 520, height: 420)
        .background { Backdrop() }
        .interactiveDismissDisabled(isMoving)
        .onDisappear { progress?.cancel() }
        .onAppear {
            setupInitialPlace()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox.and.arrow.backward.fill")
                .font(.system(size: 28))
                .foregroundStyle(Look.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr("runtime_move.title", runtime.name))
                    .font(.title3.weight(.semibold))
                if !isFEX {
                    Text(l10n.tr("runtime_move.subtitle"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(16)
    }

    private var footer: some View {
        HStack {
            Button(l10n.tr("app.cancel")) {
                if let progress { cancelling = true; progress.cancel() }
                else { dismiss() }
            }
            .fwButton()
            .disabled(isMoving && (!isFEX || cancelling))
            Spacer()
            Button(l10n.tr("runtime_move.action_button")) { startMoving() }
                .fwProminentButton()
                .disabled(isMoving || resolvePlace() == nil)
        }
        .padding(16)
    }

    private func choiceText(_ choice: PlaceChoice) -> String {
        guard let bytes = choice.freeBytes else { return choice.name }
        let free = l10n.tr("drive.free", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        return "\(choice.name) (\(free))"
    }

    private func setupInitialPlace() {
        if isFEX {
            let places = model.service.runtimes.fexMoveDestinations(for: runtime)
            fexChoices = model.placeChoices().filter { places.contains($0.id.isEmpty ? .thisMac : .drive($0.id)) }
            placeChoiceID = fexChoices.first?.id ?? ""
            if fexChoices.isEmpty { errorMessage = l10n.tr("error.destination_unavailable") }
        } else if runtime.kind == .managed {
            placeChoiceID = ""
        } else if let vol = model.service.prefixes.drives.volumes.volume(containing: runtime.root), let uuid = vol.uuid {
            placeChoiceID = uuid
        } else {
            placeChoiceID = "custom"
            customFolderURL = runtime.root.deletingLastPathComponent()
        }
    }

    private func resolvePlace() -> RuntimePlace? {
        if isFEX && !fexChoices.contains(where: { $0.id == placeChoiceID }) { return nil }
        if placeChoiceID.isEmpty { return .thisMac }
        if placeChoiceID == "custom" {
            guard let url = customFolderURL else { return nil }
            return .customFolder(url)
        }
        return .drive(placeChoiceID)
    }

    private func startMoving() {
        guard !isMoving, let place = resolvePlace() else { return }
        let users = isFEX ? model.prefixesUsing(runtime) : []
        guard users.allSatisfy({ !model.isRunning($0) && model.busy[$0.id] == nil && model.copies[$0.id] == nil }) else {
            errorMessage = l10n.tr("runtime.fex_in_use")
            return
        }
        let status = l10n.tr("runtime_move.moving_msg")
        for prefix in users { model.busy[prefix.id] = status }
        let copy = CopyProgress()
        progress = copy
        cancelling = false
        errorMessage = nil
        let store = model.service.runtimes, volumes = model.service.prefixes.drives.volumes
        let selected = runtime
        Task {
            defer {
                progress = nil
                for prefix in users where model.busy[prefix.id] == status { model.busy[prefix.id] = nil }
            }
            do {
                _ = try await Task.detached(priority: .userInitiated) {
                    try store.move(runtime: selected, to: place, volumes: volumes, progress: copy)
                }.value
                // FEX prefixes keep the same runtime ID. A full reload would
                // also rediscover drives, refresh prefixes and repair shortcuts.
                if selected.id == RuntimeStore.fexRunnerID { model.runtimes = store.list() }
                else { model.reload() }
                dismiss()
            } catch {
                if (error as? FineWineError)?.message == FolderCopy.cancelledMessage { dismiss() }
                else {
                    if isFEX { setupInitialPlace() }
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
