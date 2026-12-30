import SwiftUI
import FineWineCore

/// The "Game fixes" tag of a prefix whose games have known fixes. FineWine applies them by
/// itself; a click opens a panel that says so, with one switch to turn them off.
struct GameFixesTag: View {
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @State private var showingPanel = false

    var body: some View {
        let on = prefix.metadata.settings.gameFixes
        Button { showingPanel = true } label: {
            Pill(text: l10n.tr(on ? "gamefix.tag_on" : "gamefix.tag_off"),
                 symbol: on ? "checkmark" : "wrench.and.screwdriver")
        }
        .buttonStyle(PillButtonStyle())
        .help(l10n.tr("gamefix.tag_help"))
        .popover(isPresented: $showingPanel, arrowEdge: .bottom) { GameFixesPanel(prefix: prefix) }
    }
}

extension View {
    /// Finds out whether the prefix's games have known fixes, and again when its programs or
    /// its runtime change. The games' files are read off the main thread.
    func findsKnownGameFixes(of prefix: Prefix, runtimeID: String?, found: Binding<Bool>) -> some View {
        let source = [prefix.id.uuidString, runtimeID ?? "", prefix.metadata.steamAppID ?? ""]
            + prefix.metadata.programs.map(\.windowsPath)
        return task(id: source) {
            let service = UncheckedBox(AppModel.shared.service)
            let known = await Task.detached(priority: .utility) { service.value.hasKnownGameFixes(prefix) }.value
            if !Task.isCancelled { found.wrappedValue = known }
        }
    }
}

/// What the tag opens.
struct GameFixesPanel: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(get: { prefix.metadata.settings.gameFixes },
                                 set: { model.setGameFixes($0, in: prefix) })) {
                Text(l10n.tr("gamefix.panel_title")).font(.headline)
                Text(l10n.tr(prefix.metadata.settings.gameFixes ? "gamefix.panel_on" : "gamefix.panel_off"))
            }
            .toggleStyle(.switch)
            .tint(Look.wine)
            if model.isRunning(prefix) {
                Text(l10n.tr("gamefix.next_start")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        // While other settings are being applied, a change here would be lost to them.
        .disabled(model.busy[prefix.id] != nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 380, alignment: .leading)
        // A popover does not take the window's direction over.
        .environment(\.layoutDirection, l10n.layoutDirection)
    }
}
