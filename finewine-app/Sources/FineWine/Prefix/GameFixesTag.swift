import SwiftUI
import FineWineCore

/// The same pill opens Wine's editor or a read-only view of FEX's saved settings.
struct GameFixesTag: View {
    enum Content {
        case wine([KnownGameFix])
        case fex(FEXGameFixList, configure: () -> Void)
    }

    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    let content: Content
    @State private var showingPanel = false

    var body: some View {
        let on = prefix.metadata.settings.gameFixes
        Button { showingPanel = true } label: {
            Pill(text: l10n.tr(on ? "gamefix.tag_on" : "gamefix.tag_off"),
                 symbol: on ? "checkmark" : "wrench.and.screwdriver")
        }
        .buttonStyle(PillButtonStyle())
        .help(l10n.tr(prefix.isFEXMetadataPrefix ? "gamefix.choose_label" : "gamefix.tag_help"))
        .popover(isPresented: $showingPanel, arrowEdge: .bottom) {
            switch content {
            case .wine(let known):
                GameFixesPanel(prefix: prefix, known: known) { showingPanel = false }
            case .fex(let list, let configure):
                FEXGameFixesPanel(list: list, on: on) {
                    showingPanel = false
                    configure()
                }
            }
        }
    }
}

/// A stopped runner may release its drive without changing any program paths. A
/// reinstall can also replace its receipt while keeping the same runtime ID.
struct FEXGameFixRequest: Equatable {
    let prefix: Prefix
    let runtime: WineRuntime?
    let busy: Bool
    let running: Bool
    // A quick restart can change the launchers without an observable stopped state.
    let launches: Set<Int32>
    let runtimeRevision: Int

    var canLoad: Bool {
        !busy && FEXProgramDraft.supports(prefix.metadata) && runtime?.id == RuntimeStore.fexRunnerID && runtime?.isRunner == true
    }
}

/// Core owns game identification and sources. Only the choices exposed by the
/// negotiated FEX settings picker count as changes, even for imported profiles.
struct FEXGameFixList {
    let known: [KnownGameFix]
    let changed: [GameFixKind]
    private let changes: GameFixChanges

    init?(known: [KnownGameFix], changes: GameFixChanges, runner: RunnerSettings) {
        let kinds = runner.fexGameFixKinds
        self.known = known.filter { kinds.contains($0.kind) }
        self.changes = changes
        changed = kinds.filter { changes.replaces($0) || changes.off.contains($0) }
        if self.known.isEmpty && changed.isEmpty { return nil }
    }

    func usesKnown(_ fix: KnownGameFix, enabled: Bool) -> Bool {
        enabled && !changed.contains(fix.kind)
    }

    func changeSummary(_ kind: GameFixKind) -> String {
        if kind == .processorLimit, let limit = changes.processorLimit {
            return tr("profile.change_other_value", kind.summary(String(limit)))
        }
        return changes.added.contains(kind) ? tr("profile.change_on", FEXLaunchControls.title(kind)) : kind.offSummary
    }
}

private struct FEXGameFixesPanel: View {
    @ObservedObject private var l10n = LanguageManager.shared
    let list: FEXGameFixList
    let on: Bool
    let configure: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l10n.tr(list.known.isEmpty ? "gamefix.choose_label" : "gamefix.panel_title")).font(.headline)
            if !on { Text(l10n.tr("gamefix.panel_off")).foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(list.known) { fix in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fix.summary).strikethrough(!list.usesKnown(fix, enabled: on))
                            Text(l10n.tr("gamefix.source", fix.source)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if !list.known.isEmpty && !list.changed.isEmpty { Divider() }
                    ForEach(list.changed, id: \.self) { kind in
                        Text(list.changeSummary(kind)).strikethrough(!on)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            Button(l10n.tr("detail.tab_config"), action: configure).fwButton()
        }
        .padding(16)
        .frame(width: 400, alignment: .leading)
        .environment(\.layoutDirection, l10n.layoutDirection)
    }
}

/// Opens the same panel from Configuration, for a game with no tag: with Advanced open.
struct GameFixesButton: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @State private var known: [KnownGameFix] = []
    @State private var showingPanel = false

    var body: some View {
        Button(l10n.tr("gamefix.choose")) { showingPanel = true }
            .fwButton()
            .popover(isPresented: $showingPanel, arrowEdge: .bottom) {
                GameFixesPanel(prefix: prefix, known: known, startsAdvanced: true) { showingPanel = false }
            }
            .findsKnownGameFixes(of: prefix, runtimeID: model.runtime(for: prefix)?.id, found: $known)
    }
}

extension View {
    /// Finds the known fixes of the prefix's games, and again when its programs or its runtime
    /// change. The games' files are read off the main thread.
    func findsKnownGameFixes(of prefix: Prefix, runtimeID: String?, found: Binding<[KnownGameFix]>) -> some View {
        let source = [prefix.id.uuidString, runtimeID ?? "", prefix.metadata.steamAppID ?? ""]
            + prefix.metadata.programs.map(\.windowsPath)
        return task(id: source) {
            let service = UncheckedBox(AppModel.shared.service)
            let known = await Task.detached(priority: .utility) { service.value.knownGameFixes(prefix) }.value
            if !Task.isCancelled { found.wrappedValue = known }
        }
    }
}

/// What the tag opens: one switch, and under Advanced each fix, fixes to add, and profiles.
/// Every change is stored at once.
struct GameFixesPanel: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    let known: [KnownGameFix]
    @State private var advanced: Bool
    let close: () -> Void

    init(prefix: Prefix, known: [KnownGameFix], startsAdvanced: Bool = false, close: @escaping () -> Void) {
        self.prefix = prefix
        self.known = known
        self.close = close
        _advanced = State(initialValue: startsAdvanced)
    }

    private var on: Bool { prefix.metadata.settings.gameFixes }
    private var changes: GameFixChanges { prefix.metadata.settings.gameFixChanges }

    private func change(_ edit: (inout GameFixChanges) -> Void) {
        var changed = changes
        edit(&changed)
        model.setGameFixes(on, changes: changed, in: prefix)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if known.isEmpty && changes.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.tr("gamefix.none_title")).font(.headline)
                    Text(l10n.tr("gamefix.none_detail")).font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Toggle(isOn: Binding(get: { on }, set: { model.setGameFixes($0, in: prefix) })) {
                    Text(l10n.tr(known.isEmpty ? "gamefix.added_title" : "gamefix.panel_title")).font(.headline)
                    Text(l10n.tr(!on ? "gamefix.panel_off" : changes.isEmpty ? "gamefix.panel_on" : "gamefix.panel_changed"))
                }
                .toggleStyle(.switch)
                .tint(Look.wine)
            }
            if model.isRunning(prefix) {
                Text(l10n.tr("gamefix.next_start")).font(.footnote).foregroundStyle(.secondary)
            }
            Divider()
            DisclosureGroup(isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 10) {
                    Group {
                        ForEach(known) { knownRow($0) }
                        ForEach(addedKinds, id: \.self) { kind in
                            addedRow(kind.summary("")) { change { $0.added.remove(kind) } }
                        }
                        if let limit = changes.processorLimit {
                            addedRow(GameFixKind.processorLimit.summary(String(limit))) { change { $0.processorLimit = nil } }
                        }
                        // Turned off, by a profile, but not a fix of these games: it would count for the next one.
                        ForEach(offElsewhere, id: \.self) { kind in
                            addedRow(kind.offSummary, detail: nil) { change { $0.off.remove(kind) } }
                        }
                    }
                    .disabled(!on)
                    HStack(spacing: 8) {
                        addMenu.disabled(!on)
                        profileMenu
                    }
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text(l10n.tr("gamefix.advanced"))
            }
        }
        // While other settings are being applied, a change here would be lost to them.
        .disabled(model.busy[prefix.id] != nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 400, alignment: .leading)
        // A popover does not take the window's direction over.
        .environment(\.layoutDirection, l10n.layoutDirection)
    }

    private var addedKinds: [GameFixKind] { GameFixKind.switches.filter(changes.added.contains) }

    private var offElsewhere: [GameFixKind] {
        GameFixKind.allCases.filter { kind in changes.off.contains(kind) && !known.contains { $0.kind == kind } }
    }

    private func knownRow(_ fix: KnownGameFix) -> some View {
        Toggle(isOn: Binding(get: { !changes.off.contains(fix.kind) && !changes.replaces(fix.kind) }, set: { wanted in
            change {
                if wanted { $0.off.remove(fix.kind) } else { $0.off.insert(fix.kind) }
            }
        })) {
            Text(fix.summary)
            Text(l10n.tr("gamefix.source", fix.source))
        }
        .toggleStyle(.checkbox)
        .disabled(changes.replaces(fix.kind))
    }

    private func addedRow(_ text: String, detail: String? = "gamefix.added_by_you", remove: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if let detail { Text(l10n.tr(detail)).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer()
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help(l10n.tr("app.remove"))
                .accessibilityLabel(l10n.tr("app.remove"))
        }
    }

    private var addMenu: some View {
        // A known fix is already here, with its own checkbox.
        let offered = GameFixKind.switches.filter { kind in
            !changes.added.contains(kind) && !known.contains { $0.kind == kind }
        }
        return Menu(l10n.tr("gamefix.add")) {
            ForEach(offered, id: \.self) { kind in
                Button(kind.summary("")) { change { $0.added.insert(kind) } }
            }
            Menu(l10n.tr("gamefix.title_processors")) {
                ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { limit in
                    Button("\(limit)") { change { $0.processorLimit = limit } }
                }
            }
        }
        .fixedSize()
        .disabled(model.runtime(for: prefix)?.supports(.compatSwitches) != true)
    }

    private var profileMenu: some View {
        Menu(l10n.tr("profile.label")) {
            Button(l10n.tr("profile.save_from_prefix")) {
                close()
                model.saveProfile(prefix.metadata.settings, suggestedName: prefix.name, markingPrefix: prefix)
            }
            if !model.profiles.isEmpty {
                Menu(l10n.tr("gamefix.use_profile")) {
                    ForEach(model.profiles) { profile in
                        Button(profile.name) {
                            close()
                            model.profilePreviews.append(ProfilePreview(profile: profile, isShared: false, prefixID: prefix.id))
                        }
                    }
                }
            }
            Divider()
            Button(l10n.tr("profile.manage")) {
                close()
                model.showsProfileManager = true
            }
        }
        .fixedSize()
    }
}
