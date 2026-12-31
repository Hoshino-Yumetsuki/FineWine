import SwiftUI
import FineWineCore

/// A profile about to be used, or a shared one about to be added.
struct ProfilePreview: Identifiable {
    let id = UUID()
    var profile: SettingsProfile
    /// It comes from a `.finewine` file and is not one of the user's profiles yet.
    var isShared: Bool
    /// The prefix it was chosen for; nil to ask.
    var prefixID: UUID?
}

/// A profile that was put to use for a prefix. Each time is another one, also for the same two.
struct ProfileUse: Equatable {
    let id = UUID()
    var prefixID: UUID
    var profile: SettingsProfile
}

/// Says what a profile changes before it changes anything. A shared one can also just be added.
struct ProfilePreviewSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    let preview: ProfilePreview
    @State private var prefixID: UUID?

    init(preview: ProfilePreview) {
        self.preview = preview
        _prefixID = State(initialValue: preview.prefixID)
    }

    private var prefix: Prefix? { prefixID.flatMap { model.prefix($0) } }

    var body: some View {
        let profile = preview.profile, prefix = prefix
        let changes = SettingsChanges.summary(from: prefix?.metadata.settings ?? PrefixSettings(),
                                              edited: prefix.flatMap { model.drafts[$0.id] }, to: profile.settings)
        let problem = profile.settings.validationProblems().first
            ?? (prefix.map { model.isRunning($0) } == true ? l10n.tr("profile.preview_running") : nil)
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(prefix.map { l10n.tr("profile.preview_use_title", profile.name, $0.name) }
                     ?? l10n.tr("profile.preview_add_title", profile.name))
                    .font(.title3.weight(.semibold))
                if preview.isShared { Text(l10n.tr("profile.preview_shared")).foregroundStyle(.secondary) }
            }
            if preview.prefixID == nil {
                Picker(l10n.tr("profile.preview_for"), selection: $prefixID) {
                    Text(l10n.tr("profile.preview_only_add")).tag(UUID?.none)
                    Divider()
                    ForEach(model.prefixes.filter { !model.isOnRunner($0) }) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                .fixedSize()
            }
            if changes.isEmpty {
                Text(l10n.tr("profile.preview_no_changes"))
            } else {
                Text(l10n.tr(prefix == nil ? "profile.preview_sets" : "profile.preview_changes"))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(changes.enumerated()), id: \.offset) { _, line in
                            Label { Text(line).textSelection(.enabled) } icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(l10n.tr(prefix == nil ? "profile.preview_nothing_yet" : "profile.preview_go_back"))
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.cancel"), role: .cancel) { dismiss() }
                    .fwButton()
                    .keyboardShortcut(.cancelAction)
                Button(l10n.tr(prefix == nil ? "profile.preview_add" : "profile.preview_use")) {
                    dismiss()
                    model.accept(preview, for: prefix)
                }
                .fwProminentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil || prefix.map { model.busy[$0.id] != nil } == true)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
