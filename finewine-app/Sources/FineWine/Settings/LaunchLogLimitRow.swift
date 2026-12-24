import SwiftUI
import FineWineCore

struct LaunchLogLimitRow: View {
    @ObservedObject private var l10n = LanguageManager.shared
    @AppStorage(LaunchLogLimit.sizeKey) private var size = LaunchLogLimit.defaultMiB
    @AppStorage(LaunchLogLimit.unlimitedKey) private var unlimited = false

    var body: some View {
        Row(label: l10n.tr("settings.log_limit_label"), detail: l10n.tr("settings.log_limit_desc")) {
            HStack(spacing: 6) {
                TextField(l10n.tr("settings.log_limit_label"), value: Binding(get: { size }, set: {
                    size = min(max($0, LaunchLogLimit.allowedMiB.lowerBound), LaunchLogLimit.allowedMiB.upperBound)
                }), format: .number.grouping(.never))
                .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 80)
                .disabled(unlimited)
                Text("MiB").foregroundStyle(.secondary)
                Toggle(l10n.tr("shadercache.unlimited"), isOn: $unlimited).toggleStyle(.checkbox)
            }
        }
    }
}
