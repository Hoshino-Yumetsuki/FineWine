import SwiftUI
import FineWineCore

/// These budgets apply even if neither shader preparation nor sharing is enabled.
struct ShaderCacheDefaultsCard: View {
    @ObservedObject private var l10n = LanguageManager.shared
    @AppStorage(ShaderPreparation.cacheLimitsKey) private var storedLimits = Data()
    @State private var draft = ShaderPreparation.cacheLimits

    var body: some View {
        let saved = ShaderPreparation.cacheLimits(from: storedLimits)
        Card(title: l10n.tr("shadercache.defaults"), symbol: "internaldrive", footnote: l10n.tr("shadercache.limits")) {
            Text(l10n.tr("shadercache.defaults_desc")).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ShaderCacheLimitRow(label: l10n.tr("shadercache.archive_limit"), limit: $draft.archive)
            ShaderCacheLimitRow(label: l10n.tr("shadercache.mesa_limit"), limit: $draft.mesa)
            if !draft.isValid {
                Text(l10n.tr("validation.shader_cache_limit", String(ShaderCacheLimit.maximumGiB)))
                    .font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.revert")) { draft = saved }.fwButton()
                Button(l10n.tr("app.apply")) { ShaderPreparation.cacheLimits = draft }
                    .fwProminentButton().disabled(!draft.isValid)
            }
            .disabled(draft == saved)
        }
        .onChange(of: saved) { previous, current in
            if draft == previous { draft = current }
        }
    }
}

/// The prefix row shows the effective value beside Default. Unchecking it brings
/// back the last manual choice; a global row only has the manual controls.
struct ShaderCacheLimitRow: View {
    let label: String
    @Binding var limit: ShaderCacheLimit
    var supportsLimits = true
    var useDefault: Binding<Bool>?
    var defaultLimit: ShaderCacheLimit?

    var body: some View {
        Row(label: label) {
            HStack(spacing: 6) {
                if let useDefault, let defaultLimit {
                    Toggle(tr("app.default"), isOn: Binding(get: { useDefault.wrappedValue }, set: { enabled in
                        if enabled && limit.gib == nil { limit = defaultLimit }
                        useDefault.wrappedValue = enabled
                    }))
                    .toggleStyle(.checkbox)
                    if useDefault.wrappedValue {
                        Text(supportsLimits && defaultLimit.unlimited ? tr("shadercache.unlimited") : "\(defaultLimit.input) GiB")
                            .foregroundStyle(.secondary)
                    }
                }
                if useDefault?.wrappedValue != true {
                    TextField(label, text: Binding(get: { limit.input }, set: {
                        limit.input = $0
                        limit.unlimited = false
                    }))
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 80)
                    .disabled(supportsLimits && limit.unlimited)
                    Text("GiB").foregroundStyle(.secondary)
                    if supportsLimits {
                        Menu {
                            ForEach([1, 2, 4, 8, 16, 32, 64, 128, 256], id: \.self) { size in
                                Button("\(size) GiB") { limit = ShaderCacheLimit(gib: size) }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle")
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(tr("shadercache.presets")).help(tr("shadercache.presets"))
                        Toggle(tr("shadercache.unlimited"), isOn: $limit.unlimited)
                            .toggleStyle(.checkbox).disabled(limit.gib == nil && !limit.unlimited)
                    }
                }
            }
        }
    }
}
