import FineWineCore
import SwiftUI

/// Runner features describe the whole prefix, not capabilities of the ARM Wine driver.
enum RunnerSettings: Equatable, Sendable {
    enum DisplayFeature: String, CaseIterable, Sendable {
        case d3d12 = "fex.d3d12.v1"
        case metalHUD = "fex.metal-hud.v1"
        case roundedWindows = "fex.rounded-windows.v1"
        case locale = "fex.locale.v1"
    }

    case standard, unconfirmedFEX, fex, fexDisplay(Set<DisplayFeature>)

    var displayFeatures: Set<DisplayFeature>? {
        guard case let .fexDisplay(features) = self else { return nil }
        return features
    }

    var usesFEX: Bool { self == .fex || displayFeatures != nil }
    var showsWineSettings: Bool { self == .standard }
    var showsLanguage: Bool { showsWineSettings || displayFeatures?.contains(.locale) == true }
    var showsMetalHUD: Bool { showsWineSettings || displayFeatures?.contains(.metalHUD) == true }
    var showsRoundedWindows: Bool { showsWineSettings || displayFeatures?.contains(.roundedWindows) == true }

    /// The FEX payload supplies DXMT, not a choice of Wine's vkd3d backends.
    var fexD3D12StatusKey: String? {
        guard let displayFeatures else { return nil }
        return displayFeatures.contains(.d3d12) ? "runner.fex.d3d12_dxmt" : "runner.fex.d3d12_unreported"
    }

    func allowsRenderSize(for settings: PrefixSettings, supportsUpscaling: Bool) -> Bool {
        displayFeatures != nil || (showsWineSettings && supportsUpscaling && !settings.metalFXUpscaling)
    }

    func renderScale(for settings: PrefixSettings) -> Int? {
        switch self {
        case .standard: return settings.effectiveRenderScale
        case .fexDisplay: return settings.renderScaleForBackend(automaticUpscaling: false)
        case .unconfirmedFEX, .fex: return nil
        }
    }
}

extension WineRuntime {
    fileprivate static let darwinFEXID = "fex-darwin-x64"
    fileprivate var isFEXCandidate: Bool { isRunner && id == Self.darwinFEXID }

    var runnerSettings: RunnerSettings {
        guard isFEXCandidate else { return .standard }
        guard manifest.runnerProtocol == RuntimeManifest.runnerProtocolVersion, let hello = runnerHello,
              hello.protocol == manifest.runnerProtocol, hello.runner == id,
              hello.has("fex.darwin.v1") else { return .unconfirmedFEX }
        guard hello.has("fex.display.v1") else { return .fex }
        return .fexDisplay(Set(RunnerSettings.DisplayFeature.allCases.filter { hello.has($0.rawValue) }))
    }

    var isFEXDarwinRunner: Bool { runnerSettings.usesFEX }
}

/// Only use a hello for the runtime that supplied it, even if the picker changes mid-query.
struct RunnerPresentation: DynamicProperty {
    @State private var confirmed: (runtime: WineRuntime, settings: RunnerSettings)?

    /// A missing FEX runner must not silently select bundled Wine in the settings picker.
    static func configurationRuntimeID(_ id: String?, in runtimes: [WineRuntime]) -> String? {
        if id == WineRuntime.darwinFEXID { return id }
        return runtimes.runtime(forPrefixRuntimeID: id)?.id ?? id
    }

    func settings(for runtime: WineRuntime?, selectedID: String? = nil) -> RunnerSettings {
        guard let runtime else { return selectedID == WineRuntime.darwinFEXID ? .unconfirmedFEX : .standard }
        guard runtime.isFEXCandidate else { return .standard }
        guard let confirmed, confirmed.runtime == runtime else { return .unconfirmedFEX }
        return confirmed.settings
    }

    func usesFEX(_ runtime: WineRuntime?) -> Bool { settings(for: runtime).usesFEX }

    @MainActor func load(_ runtime: WineRuntime?) async {
        guard let runtime, runtime.isFEXCandidate else { confirmed = nil; return }
        // A cold lookup in the shared hello cache can start a process.
        let settings = await Task.detached(priority: .userInitiated) { runtime.runnerSettings }.value
        if !Task.isCancelled { confirmed = (runtime, settings) }
    }
}

/// Picks the execution target for this prefix from `runner targets`.
struct RunnerTargetPicker: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let runtime: WineRuntime
    let fex: Bool
    @Binding var selection: String?
    @State private var targets: [RunnerTarget]?
    @State private var error: String?

    var body: some View {
        let label = fex ? l10n.tr("runner.fex.target_label") : l10n.tr("runner.target_label")
        let help = fex ? l10n.tr("runner.fex.target_help") : l10n.tr("runner.target_help")
        let errorTitle = fex ? l10n.tr("runner.fex.targets_err") : l10n.tr("runner.targets_err")
        Row(label: label, detail: error.map { errorTitle + ": " + $0 } ?? help) {
            if let targets {
                Picker(label, selection: $selection) {
                    if selection == nil { Text(l10n.tr("runner.target_none")).tag(String?.none) }
                    ForEach(targets) { target in
                        Text(target.isAvailable ? target.name : l10n.tr("runner.target_unavailable", target.name, target.note ?? target.state))
                            .tag(Optional(target.id))
                    }
                    // A target the runner no longer lists stays shown, so the choice isn't lost silently.
                    if let selection, !targets.contains(where: { $0.id == selection }) {
                        Text(selection).tag(Optional(selection))
                    }
                }
                .labelsHidden()
                .fixedSize()
            } else {
                ProgressView().controlSize(.small)
                    .help(fex ? l10n.tr("runner.fex.target_loading") : l10n.tr("runner.target_loading", runtime.name))
            }
        }
        .task(id: runtime.id) {
            targets = nil
            switch await model.runnerTargets(for: runtime) {
            case .success(let list):
                targets = list
                error = nil
                // The only usable target is taken for a prefix that has none yet.
                let usable = list.filter(\.isAvailable)
                if selection == nil, usable.count == 1 { selection = usable[0].id }
            case .failure(let failure):
                targets = []
                error = failure.localizedDescription
            }
        }
    }
}

/// Lists the programs offered by the runner and adds the ones chosen.
struct RunnerProgramsSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    let prefixID: UUID
    var presentation = RunnerPresentation()
    @State private var programs: [RunnerProgram]?
    @State private var chosen: Set<String> = []
    @State private var error: String?
    @State private var target: String?

    private var prefix: Prefix? { model.prefix(prefixID) }

    var body: some View {
        let runtime = model.runtimes.first { $0.id == prefix?.metadata.runtimeID && $0.isRunner }
        let fex = presentation.usesFEX(runtime)
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.tr("runner.programs_title", prefix?.name ?? "")).font(.title2.weight(.semibold))
            if let prefix, let runtime {
                RunnerTargetPicker(runtime: runtime, fex: fex, selection: Binding(get: { target ?? prefix.metadata.runnerTarget }, set: { new in
                    target = new
                    if new != prefix.metadata.runnerTarget { model.setRunnerTarget(new, for: prefix) }
                }))
            }
            Group {
                if let error {
                    let title = fex ? l10n.tr("runner.fex.programs_err") : l10n.tr("runner.programs_err")
                    Label(title + ": " + error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let programs {
                    if programs.isEmpty {
                        Text(fex ? l10n.tr("detail.no_programs_title") : l10n.tr("runner.programs_none"))
                            .foregroundStyle(.secondary)
                    } else {
                        List(programs) { program in
                            Toggle(isOn: Binding(get: { chosen.contains(program.key) },
                                                 set: { if $0 { chosen.insert(program.key) } else { chosen.remove(program.key) } })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(program.name)
                                    Text(program.path.isEmpty ? l10n.tr("runner.programs_store") : program.path)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                            }
                        }
                        .frame(minHeight: 260)
                    }
                } else if prefix?.metadata.runnerTarget != nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(fex ? l10n.tr("runner.fex.programs_loading") : l10n.tr("runner.programs_loading"))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }
                    .fwButton()
                    .keyboardShortcut(.cancelAction)
                Button(l10n.tr("runner.programs_add")) {
                    if let prefix, let programs { model.addRunnerPrograms(programs.filter { chosen.contains($0.key) }, to: prefix) }
                    dismiss()
                }
                .fwProminentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 520)
        .task(id: runtime) { await presentation.load(runtime) }
        .task(id: prefix?.metadata.runnerTarget) {
            guard let prefix, prefix.metadata.runnerTarget != nil else { return }
            programs = nil
            error = nil
            switch await model.runnerPrograms(in: prefix) {
            case .success(let list):
                programs = list
                let known = Set(prefix.metadata.programs.compactMap(\.runnerKey))
                chosen = Set(list.map(\.key)).subtracting(known).intersection(chosen)
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}
