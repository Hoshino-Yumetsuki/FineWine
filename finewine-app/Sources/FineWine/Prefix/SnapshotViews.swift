import SwiftUI
import AppKit
import FineWineCore

/// The places a prefix can be moved to, as menu items: this Mac and every plugged-in drive
/// that can hold prefixes, except where it is now.
struct MoveDestinations: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @State private var places: [PlaceChoice] = []

    var body: some View {
        if !prefix.isFEXMetadataPrefix {
            let here = model.choiceID(prefix.place)
            let choices = places.filter { $0.id != here }
            Group {
                if choices.isEmpty {
                    Text(l10n.tr("move.no_drives"))
                }
                ForEach(choices) { choice in
                    Button {
                        Task { await model.move(prefix, toChoice: choice.id) }
                    } label: {
                        Label(choice.freeBytes.map {
                            l10n.tr("move.destination", choice.name, ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))
                        } ?? choice.name, systemImage: choice.symbol)
                    }
                }
            }
            .onAppear { places = model.placeChoices() }
        }
    }
}

/// "Move to" as a button with a menu, for the Details tab.
struct MoveMenu: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix

    var body: some View {
        Menu {
            MoveDestinations(prefix: prefix)
        } label: {
            Label(l10n.tr("move.menu"), systemImage: "arrow.right.doc.on.clipboard")
        }
        .menuStyle(.button)
        .fwButton()
        .fixedSize()
        .disabled(prefix.isFEXMetadataPrefix || model.isRunning(prefix))
        .help(model.isRunning(prefix) ? l10n.tr("move.help_running") : l10n.tr("move.help"))
    }
}

/// A prefix's snapshots, in its Details tab: take one, put the prefix back to one, or make a
/// new prefix from one.
struct SnapshotsCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @State private var taking: Prefix?

    var body: some View {
        let snapshots = model.snapshots(of: prefix)
        let running = prefix.isFEXMetadataPrefix ? "runner.fex.busy" : "snapshot.take_running"
        Card(title: l10n.tr("snapshot.card"), symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
             footnote: l10n.tr(prefix.isFEXMetadataPrefix ? "snapshot.fex_detail" : "snapshot.card_footnote")) {
            Row(label: l10n.tr("snapshot.take_label"),
                detail: l10n.tr(model.isRunning(prefix) ? running : "snapshot.take_detail")) {
                Button(l10n.tr("snapshot.take")) { taking = prefix }
                    .fwButton()
                    .disabled(!model.canTakeSnapshot(prefix))
            }
            if snapshots.isEmpty {
                Divider()
                Text(l10n.tr("snapshot.none")).foregroundStyle(.secondary).font(.callout)
            }
            ForEach(snapshots, id: \.copyKey) { snapshot in
                Divider()
                SnapshotRow(snapshot: snapshot, prefix: prefix)
            }
        }
        .sheet(item: $taking) { TakeSnapshotSheet(prefix: $0) }
    }
}

/// One snapshot: when, the note, where it is and how big.
struct SnapshotRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let snapshot: PrefixSnapshot
    /// Only a live prefix can be restored in place.
    let prefix: Prefix?
    var offlineDriveName: String? = nil

    private var detail: String {
        var parts: [String] = []
        if prefix == nil { parts.append(snapshot.prefixName) }
        if let offlineDriveName { parts.append(l10n.tr("drive.name_not_connected", offlineDriveName)) }
        if !snapshot.note.isEmpty { parts.append(snapshot.note) }
        parts.append(l10n.tr("drive.stored_on", model.placeName(snapshot.place)))
        parts.append(ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let date = snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)
        let key = snapshot.copyKey
        if snapshot.isFEXMetadataOnly {
            // Old or damaged copies can also outlive the prefix. Don't offer any actions.
            Label(date, systemImage: "exclamationmark.triangle")
            Text(detail + "\n" + l10n.tr("snapshot.fex_incomplete"))
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if let copy = model.copies[key] {
            Row(label: date, detail: model.busy[key]) {
                HStack {
                    ProgressView().controlSize(.small)
                    Button(l10n.tr("app.cancel")) { model.cancelCopy(key) }
                        .fwButton().disabled(copy.isCancelled)
                }
            }
        } else {
            Row(label: date, detail: detail) { actions }
        }
    }

    private func reveal() {
        guard model.snapshots.contains(snapshot) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([snapshot.directory])
    }

    private var actions: some View {
        let available = model.canUseSnapshot(snapshot)
        return HStack(spacing: 6) {
            if let prefix {
                let running = prefix.isFEXMetadataPrefix ? "runner.fex.busy" : "snapshot.take_running"
                Button(l10n.tr("snapshot.restore")) { Task { await model.restore(snapshot, over: prefix) } }
                    .fwButton()
                    .disabled(!available || !model.canTakeSnapshot(prefix))
                    .help(l10n.tr(model.isRunning(prefix) ? running : "snapshot.restore_help"))
            } else {
                Button(l10n.tr("snapshot.restore_new")) { Task { await model.restoreAsNew(snapshot) } }
                    .fwButton().disabled(!available)
                    .help(l10n.tr(snapshot.isFEXSnapshot ? "snapshot.fex_restore_new" : "snapshot.restore_new"))
            }
            if offlineDriveName != nil {
                Button(action: reveal) { Label(l10n.tr("app.show_in_finder"), systemImage: "folder") }
                    .labelStyle(.iconOnly).fwButton().help(l10n.tr("app.show_in_finder"))
            } else {
                Menu {
                    if prefix != nil {
                        Button(l10n.tr("snapshot.restore_new")) { Task { await model.restoreAsNew(snapshot) } }
                            .disabled(!available)
                    }
                    Button(l10n.tr("app.show_in_finder"), action: reveal)
                    Divider()
                    Button(l10n.tr("app.delete"), role: .destructive) { model.deleteSnapshot(snapshot) }
                        .disabled(!available)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fwButton()
                .fixedSize()
            }
        }
    }
}

/// Takes a snapshot: an optional note, and where to keep it.
struct TakeSnapshotSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    let prefix: Prefix
    @State private var note = ""
    @State private var choice = ""
    @State private var choices: [PlaceChoice] = []

    private var detail: String {
        // The guest C: and the metadata directory need not be on the same volume.
        if prefix.isFEXMetadataPrefix { return l10n.tr("snapshot.fex_detail") }
        if choice == model.choiceID(prefix.place) { return l10n.tr("snapshot.same_drive_detail") }
        return l10n.tr("snapshot.other_drive_detail")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l10n.tr("snapshot.sheet_title", prefix.name)).font(.title2.weight(.semibold))
            Card(title: l10n.tr("snapshot.note_label"), symbol: "text.bubble") {
                TextField(l10n.tr("snapshot.note_placeholder"), text: $note).textFieldStyle(.roundedBorder)
            }
            Card(title: l10n.tr("snapshot.where_label"), symbol: "externaldrive") {
                Row(label: l10n.tr("drive.label"), detail: detail) {
                    Picker(l10n.tr("drive.label"), selection: $choice) {
                        ForEach(choices) { place in
                            Label(place.freeBytes.map {
                                l10n.tr("move.destination", place.name, ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))
                            } ?? place.name, systemImage: place.symbol).tag(place.id)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }
                    .fwButton()
                    .keyboardShortcut(.cancelAction)
                Button(l10n.tr("snapshot.take")) {
                    guard model.canTakeSnapshot(prefix) else { return }
                    let note = note, choice = choice
                    dismiss()
                    Task { await model.takeSnapshot(of: prefix, note: note, onChoice: choice) }
                }
                .fwProminentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canTakeSnapshot(prefix) || !choices.contains { $0.id == choice })
            }
        }
        .padding(22)
        .frame(width: 460)
        .background { Backdrop() }
        .onAppear {
            guard model.canTakeSnapshot(prefix) else { dismiss(); return }
            choices = model.placeChoices()
            choice = model.choiceID(prefix.place)
            if !choices.contains(where: { $0.id == choice }) { choice = "" }
        }
    }
}

/// Settings: snapshot storage and recovery when the original prefix is unavailable.
struct SnapshotsSettingsCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared

    var body: some View {
        // These flags are populated when listing snapshots, never by reading their files here.
        let count = model.snapshots.filter { !$0.isFEXMetadataOnly }.count
        Card(title: l10n.tr("snapshot.card"), symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
             footnote: l10n.tr("snapshot.settings_footnote")) {
            Row(label: l10n.tr("snapshot.on_this_mac"), detail: l10n.tr("snapshot.count", count)) {
                Button(l10n.tr("app.show_in_finder")) {
                    if let folder = model.service.prefixes.snapshotsFolder(for: .thisMac) {
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
                .fwButton()
            }
            let recovery = model.snapshotRecovery
            if !recovery.offline.isEmpty {
                Divider()
                Text(l10n.tr("snapshot.offline_title")).font(.headline)
                ForEach(recovery.offline, id: \.snapshot.copyKey) { item in
                    Divider()
                    SnapshotRow(snapshot: item.snapshot, prefix: nil, offlineDriveName: item.driveName)
                }
            }
            if !recovery.orphaned.isEmpty {
                Divider()
                Text(l10n.tr("snapshot.orphans_title")).font(.headline)
                ForEach(recovery.orphaned, id: \.copyKey) { snapshot in
                    Divider()
                    SnapshotRow(snapshot: snapshot, prefix: nil)
                }
            }
        }
    }
}
